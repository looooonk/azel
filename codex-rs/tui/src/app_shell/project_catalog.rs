use super::backend::app_shell_request_id;
use super::project_hub::Chat;
use super::project_hub::Group;
use super::project_hub::PAGE_SIZE;
use super::project_library::Library;
use codex_app_server_client::AppServerRequestHandle;
use codex_app_server_protocol::ClientRequest;
use codex_app_server_protocol::Thread;
use codex_app_server_protocol::ThreadListParams;
use codex_app_server_protocol::ThreadListResponse;
use color_eyre::Result;
use color_eyre::eyre::ensure;
use std::cmp::Reverse;
use std::collections::HashMap;
use std::collections::HashSet;

pub(super) struct ClaudeChats {
    pub(super) host: azel_claude_bridge::ClaudeHost,
    pub(super) fallback_cwd: codex_utils_absolute_path::AbsolutePathBuf,
}

pub(super) struct AntigravityChats {
    pub(super) host: azel_antigravity_bridge::AntigravityHost,
    pub(super) fallback_cwd: codex_utils_absolute_path::AbsolutePathBuf,
}

/// The bridged harnesses whose chats projects can hold, where available.
#[derive(Default)]
pub(super) struct BridgedChats {
    pub(super) claude: Option<ClaudeChats>,
    pub(super) antigravity: Option<AntigravityChats>,
}

/// Follow server cursors with the same account/visibility filters on every page.
pub(super) async fn codex_threads(
    handle: &AppServerRequestHandle,
    params: ThreadListParams,
) -> Result<Vec<Thread>> {
    fetch_codex_threads(handle, params, usize::MAX).await
}

async fn fetch_codex_threads(
    handle: &AppServerRequestHandle,
    mut params: ThreadListParams,
    needed: usize,
) -> Result<Vec<Thread>> {
    let mut result = Vec::new();
    let mut cursors = HashSet::new();
    let needed = params
        .included_thread_ids
        .as_ref()
        .map_or(needed, |ids| needed.min(ids.len()));
    loop {
        let page: ThreadListResponse = handle
            .request_typed(ClientRequest::ThreadList {
                request_id: app_shell_request_id("project-chats"),
                params: params.clone(),
            })
            .await?;
        // Older daemons may ignore includedThreadIds. Filter before counting
        // retrieved rows so their unrelated threads cannot displace members.
        result.extend(page.data.into_iter().filter(|thread| {
            params
                .included_thread_ids
                .as_ref()
                .is_none_or(|ids| ids.contains(&thread.id))
        }));
        if result.len() >= needed {
            result.truncate(needed);
            break;
        }
        let Some(next) = page.next_cursor else { break };
        ensure!(cursors.insert(next.clone()), "repeated session cursor");
        params.cursor = Some(next);
    }
    Ok(result)
}

pub(super) async fn load(
    lib: Library,
    handle: Option<AppServerRequestHandle>,
    mut params: ThreadListParams,
    mut pages: HashMap<String, Vec<Option<String>>>,
    bridged: BridgedChats,
    expanded: HashSet<String>,
    cached: Vec<Group>,
) -> Result<Vec<Group>> {
    let mut cached: HashMap<_, _> = cached
        .into_iter()
        .map(|g| (g.project.id.0.clone(), g))
        .collect();
    let projects = lib
        .db
        .projects()
        .await
        .map_err(|e| color_eyre::eyre::eyre!("{e:#}"))?;
    params.search_term = None;
    params.archived = Some(false);
    params.project_id = None;
    params.use_state_db_only = true;
    params.limit = Some(100);
    let mut claude_sessions = HashMap::new();
    let mut claude_error = None;
    let BridgedChats {
        mut claude,
        mut antigravity,
    } = bridged;
    let mut antigravity_sessions = HashMap::new();
    let mut antigravity_error = None;
    let mut groups = Vec::new();
    for project in projects {
        let mut stack = pages.remove(&project.id.0).unwrap_or_else(|| vec![None]);
        let mut threads = Vec::new();
        let mut unavailable = Vec::new();
        // Membership is cheap local data. Only expanded projects need harness listings.
        let ids = lib
            .db
            .members(&project.id, &lib.claude)
            .await
            .map_err(|e| color_eyre::eyre::eyre!("{e:#}"))?;
        let antigravity_ids = lib
            .db
            .members(&project.id, &lib.antigravity)
            .await
            .map_err(|e| color_eyre::eyre::eyre!("{e:#}"))?;
        let codex_ids = match &lib.codex {
            Some(source) => lib
                .db
                .members(&project.id, source)
                .await
                .map_err(|e| color_eyre::eyre::eyre!("{e:#}"))?,
            None => Vec::new(),
        };
        let members = [
            (crate::harness::Harness::ClaudeCode, &ids),
            (crate::harness::Harness::Antigravity, &antigravity_ids),
            (crate::harness::Harness::Codex, &codex_ids),
        ]
        .into_iter()
        .flat_map(|(harness, ids)| {
            ids.iter().filter_map(move |s| {
                let id = codex_protocol::ThreadId::from_string(s).ok()?;
                Some(super::project_hub::ProjectChat { id, harness })
            })
        })
        .collect();
        let is_expanded = expanded.contains(&project.id.0);
        if let Some(mut group) = cached.remove(&project.id.0)
            && group.expanded == is_expanded
            && group.members == members
            && group.pages == stack
            && group.unavailable.is_empty()
        {
            group.project = project;
            groups.push(group);
            continue;
        }
        let limit = PAGE_SIZE as usize;
        let needed = stack.len().max(1) * limit + 1;
        if is_expanded {
            if !ids.is_empty()
                && let Some(claude) = claude.take()
            {
                match claude
                    .host
                    .list_threads(false, None, claude.fallback_cwd)
                    .await
                {
                    Ok(rows) => claude_sessions.extend(rows.into_iter().map(|t| (t.id.clone(), t))),
                    Err(err) => claude_error = Some(format!("Claude sessions unavailable · {err}")),
                }
            }
            if !ids.is_empty()
                && let Some(error) = &claude_error
            {
                unavailable.push(error.clone());
            }
            threads.extend(ids.iter().filter_map(|id| claude_sessions.get(id).cloned()));
            if !antigravity_ids.is_empty()
                && let Some(antigravity) = antigravity.take()
            {
                // Antigravity lists every conversation at once, so one listing serves all projects.
                match antigravity
                    .host
                    .list_threads(
                        &azel_antigravity_bridge::ListFilter::default(),
                        &antigravity.fallback_cwd,
                    )
                    .await
                {
                    Ok(rows) => {
                        antigravity_sessions.extend(rows.into_iter().map(|t| (t.id.clone(), t)))
                    }
                    Err(err) => {
                        antigravity_error =
                            Some(format!("Antigravity conversations unavailable · {err}"))
                    }
                }
            }
            if !antigravity_ids.is_empty()
                && let Some(error) = &antigravity_error
            {
                unavailable.push(error.clone());
            }
            threads.extend(
                antigravity_ids
                    .iter()
                    .filter_map(|id| antigravity_sessions.get(id).cloned()),
            );
            if let Some(handle) = &handle {
                for ids in codex_ids.chunks(100) {
                    params.included_thread_ids = Some(ids.to_vec());
                    params.sort_key = Some(codex_app_server_protocol::ThreadSortKey::RecencyAt);
                    params.sort_direction = Some(codex_app_server_protocol::SortDirection::Desc);
                    params.limit = Some(needed.min(100) as u32);
                    match fetch_codex_threads(handle, params.clone(), needed).await {
                        // Older daemons can ignore an unknown include filter. Only local members are eligible.
                        Ok(batch) => {
                            threads.extend(batch.into_iter().filter(|t| ids.contains(&t.id)))
                        }
                        Err(err) => {
                            unavailable.push(format!("Codex sessions unavailable · {err}"));
                            break;
                        }
                    }
                }
            }
        }
        let (chats, next) = page_of(threads, &mut stack);
        groups.push(Group {
            expanded: is_expanded,
            members,
            project,
            chats: chats.into_iter().filter_map(Chat::from_thread).collect(),
            next,
            pages: stack,
            unavailable,
        });
    }
    Ok(groups)
}

/// The page of `threads` that `stack` has reached, newest first, and the
/// cursor of the page after it. `stack` drops pages that no longer exist.
///
/// Chats whose times fall in the same second keep the order they arrived in.
/// Codex orders them by milliseconds, and each later page asks it for a longer
/// list, so any other tie-break would reshuffle the pages already shown.
fn page_of(
    mut threads: Vec<Thread>,
    stack: &mut Vec<Option<String>>,
) -> (Vec<Thread>, Option<String>) {
    let limit = PAGE_SIZE as usize;
    threads.sort_by_key(|thread| Reverse(thread.recency_at.unwrap_or(thread.created_at)));
    stack.truncate(threads.len().div_ceil(limit).max(1));
    let start = stack.len().saturating_sub(1) * limit;
    let next = (threads.len() > start + limit).then(|| (start + limit).to_string());
    (threads.into_iter().skip(start).take(limit).collect(), next)
}

#[cfg(test)]
#[path = "project_catalog_tests.rs"]
mod tests;
