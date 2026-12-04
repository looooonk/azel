//! One background scan per host. Dashboard callers can draw the ready rows
//! while the scan continues. Explicit lookups wait on the same worker.

use super::ClaudeHost;
use crate::live::lock;
use azel_claude_code::ClaudeHome;
use azel_claude_code::SessionScan;
use azel_claude_code::StoredSession;
use azel_claude_code::TranscriptFile;
use std::collections::HashMap;
use std::collections::HashSet;
use std::io;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::time::Duration;
use tokio::sync::watch;

type ScanResult = Option<Result<(), Arc<io::Error>>>;

#[derive(Default)]
pub(super) struct SummaryIndex {
    entries: Mutex<HashMap<PathBuf, (TranscriptFile, SessionScan)>>,
    running: Mutex<Option<watch::Receiver<ScanResult>>>,
    revision: AtomicU64,
}

impl SummaryIndex {
    pub(super) fn revision(&self) -> u64 {
        self.revision.load(Ordering::Acquire)
    }

    pub(super) async fn sessions(
        &self,
        host: &ClaudeHost,
        complete: bool,
    ) -> io::Result<Vec<StoredSession>> {
        let Some(home) = &host.inner.home else {
            return Ok(Vec::new());
        };
        let mut scan = self.start_or_join(host, home);
        let wait = async {
            let result = scan
                .wait_for(Option::is_some)
                .await
                .map_err(io::Error::other)?;
            match result.as_ref() {
                Some(Err(error)) => Err(io::Error::new(error.kind(), error.clone())),
                _ => Ok(()),
            }
        };
        if complete {
            wait.await?;
        } else if let Ok(result) = tokio::time::timeout(Duration::from_millis(125), wait).await {
            result?;
        }
        Ok(lock(&self.entries)
            .values()
            .map(|(_, scan)| scan.session().clone())
            .collect())
    }

    fn start_or_join(&self, host: &ClaudeHost, home: &ClaudeHome) -> watch::Receiver<ScanResult> {
        let mut running = lock(&self.running);
        if let Some(scan) = running.as_ref()
            && scan.has_changed().is_ok()
            && scan.borrow().is_none()
        {
            return scan.clone();
        }
        let (done, scan) = watch::channel(None);
        *running = Some(scan.clone());
        let home = home.clone();
        let host = host.clone();
        tokio::task::spawn_blocking(move || {
            let result = host.inner.summaries.refresh(&home);
            done.send_replace(Some(result.map_err(Arc::new)));
        });
        scan
    }

    fn refresh(&self, home: &ClaudeHome) -> io::Result<()> {
        let mut files = home.transcripts()?;
        files.sort_unstable_by_key(|file| std::cmp::Reverse(file.modified));
        let mut seen = HashSet::with_capacity(files.len());
        for file in files {
            seen.insert(file.path.clone());
            let mut scan = match lock(&self.entries).get(&file.path) {
                Some((known, _)) if known == &file => continue,
                Some((_, scan)) => scan.clone(),
                None => SessionScan::new(file.path.clone()),
            };
            // Never hold the entries lock across transcript I/O. Readers can
            // take a snapshot between files, including while a huge file parses.
            match scan.refresh() {
                Ok(_) => {
                    lock(&self.entries).insert(file.path.clone(), (file, scan));
                    self.revision.fetch_add(1, Ordering::Release);
                }
                Err(error) => {
                    tracing::debug!(
                        "skipping unreadable Claude transcript {}: {error}",
                        file.path.display()
                    );
                    if lock(&self.entries).remove(&file.path).is_some() {
                        self.revision.fetch_add(1, Ordering::Release);
                    }
                }
            }
        }
        let mut entries = lock(&self.entries);
        let previous = entries.len();
        entries.retain(|path, _| seen.contains(path));
        if entries.len() != previous {
            self.revision.fetch_add(1, Ordering::Release);
        }
        Ok(())
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::host::test_support::FakeClaude;

    #[tokio::test]
    async fn completed_scans_advance_the_revision_only_when_files_change() {
        let fixture = FakeClaude::new();
        let host = &fixture.host;
        let list = || host.list_threads_complete(false, None, fixture.cwd());
        assert!(list().await.unwrap().is_empty());
        fixture.store_session("first");
        assert_eq!(list().await.unwrap().len(), 1);
        let first = host.stored_sessions_revision();
        assert!(first > 0);
        assert_eq!(list().await.unwrap().len(), 1);
        assert_eq!(first, host.stored_sessions_revision());
        std::fs::rename(fixture.transcript("first"), fixture.transcript("renamed")).unwrap();
        let rows = list().await.unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].id, "renamed");
        assert!(first < host.stored_sessions_revision());
        std::fs::remove_file(fixture.transcript("renamed")).unwrap();
        assert!(list().await.unwrap().is_empty());
    }

    #[tokio::test]
    async fn a_slow_scan_allows_partial_lists_and_an_explicit_lookup_waits() {
        let fixture = FakeClaude::new();
        let host = &fixture.host;
        let index = &host.inner.summaries;
        let (done, running) = watch::channel(None);
        *lock(&index.running) = Some(running);
        fixture.store_session("earlier");
        index.refresh(host.inner.home.as_ref().unwrap()).unwrap();
        assert_eq!(
            host.list_threads(false, None, fixture.cwd())
                .await
                .unwrap()
                .len(),
            1
        );
        let complete = host.list_threads_complete(false, None, fixture.cwd());
        tokio::pin!(complete);
        tokio::select! {
            biased;
            result = &mut complete => panic!("returned before indexing finished: {result:?}"),
            () = tokio::task::yield_now() => {}
        }
        fixture.store_session("later");
        index.refresh(host.inner.home.as_ref().unwrap()).unwrap();
        done.send_replace(Some(Ok(())));
        assert_eq!(complete.await.unwrap().len(), 2);
    }
}
