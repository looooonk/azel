//! Local token totals for the Statistics page. Cache only response identifiers, dates, models and
//! counts, so reopening the page does not decompress years of unchanged conversation histories.

pub(crate) mod limit_history;
mod records;

use anyhow::Context;
use anyhow::Result;
use azel_claude_bridge::ClaudeHome;
use chrono::DateTime;
use chrono::Local;
use records::Response;
use serde::Deserialize;
use serde::Serialize;
use serde_json::Value;
use serde_json::json;
use std::collections::BTreeMap;
use std::collections::HashMap;
use std::fs;
use std::fs::File;
use std::io::BufReader;
use std::io::BufWriter;
use std::io::Read;
use std::io::Write;
use std::path::Path;
use std::path::PathBuf;
use std::time::SystemTime;
use tempfile::NamedTempFile;
use walkdir::WalkDir;

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "lowercase")]
pub(crate) enum Source {
    Codex,
    Claude,
    Antigravity,
}

impl Source {
    fn roots(self) -> Result<Vec<PathBuf>> {
        Ok(match self {
            Self::Codex => {
                let home = codex_utils_home_dir::find_codex_home()?.to_path_buf();
                vec![home.join("sessions"), home.join("archived_sessions")]
            }
            Self::Claude => vec![
                ClaudeHome::locate()
                    .context("Could not locate Claude Code history")?
                    .root()
                    .join("projects"),
            ],
            Self::Antigravity => {
                let cli = azel_antigravity_bridge::data_home()
                    .context("Could not locate Antigravity history")?;
                vec![
                    cli.join("brain"),
                    cli.with_file_name("antigravity").join("brain"),
                ]
            }
        })
    }

    // Only traverse conversation folders. In particular, project tool outputs and Antigravity's
    // working files are not histories and can contain large unrelated directory trees.
    fn descend(self, entry: &walkdir::DirEntry) -> bool {
        if !entry.file_type().is_dir() {
            return true;
        }
        match self {
            Self::Codex => true,
            Self::Claude => match entry.depth() {
                0 | 1 => true,
                2 => entry
                    .file_name()
                    .to_str()
                    .is_some_and(|id| uuid::Uuid::try_parse(id).is_ok()),
                3 => entry.file_name() == "subagents",
                _ => false,
            },
            Self::Antigravity => match entry.depth() {
                0 | 1 => true,
                2 => entry.file_name() == ".system_generated",
                3 => entry.file_name() == "logs",
                _ => false,
            },
        }
    }

    fn accepts(self, path: &Path) -> bool {
        let name = path
            .file_name()
            .and_then(|v| v.to_str())
            .unwrap_or_default();
        match self {
            Self::Codex => {
                name.starts_with("rollout-")
                    && (name.ends_with(".jsonl") || name.ends_with(".jsonl.zst"))
            }
            Self::Claude => {
                path.extension().is_some_and(|ext| ext == "jsonl")
                    && (path
                        .file_stem()
                        .and_then(|s| s.to_str())
                        .is_some_and(|id| uuid::Uuid::try_parse(id).is_ok())
                        || name.starts_with("agent-"))
            }
            Self::Antigravity => path.ends_with(".system_generated/logs/transcript_full.jsonl"),
        }
    }

    fn cache_name(self) -> &'static str {
        match self {
            Self::Codex => "codex",
            Self::Claude => "claude",
            Self::Antigravity => "antigravity",
        }
    }
}

#[derive(Serialize, Deserialize)]
struct FileUsage {
    modified: SystemTime,
    size: u64,
    responses: Vec<Response>,
}

type Cache = HashMap<PathBuf, FileUsage>;

fn decompressed(path: &Path, file: File) -> Result<Box<dyn Read>> {
    Ok(if path.extension().is_some_and(|ext| ext == "zst") {
        Box::new(zstd::stream::read::Decoder::new(file)?)
    } else {
        Box::new(file)
    })
}

fn read_file(path: &Path, source: Source) -> Result<FileUsage> {
    let file = File::open(path)?;
    let metadata = file.metadata()?;
    let input = decompressed(path, file)?;
    // Antigravity's canonical transcript is <conversation>/.system_generated/logs/transcript_full.jsonl.
    let session = path
        .ancestors()
        .nth(3)
        .and_then(Path::file_name)
        .and_then(|s| s.to_str())
        .unwrap_or_default();
    Ok(FileUsage {
        modified: metadata.modified()?,
        size: metadata.len(),
        responses: records::responses(BufReader::new(input), source, session)?,
    })
}

fn save_cache(path: &Path, cache: &Cache) -> Result<()> {
    let parent = path.parent().context("Missing cache directory")?;
    fs::create_dir_all(parent)?;
    let mut temp = NamedTempFile::new_in(parent)?;
    let mut writer = BufWriter::new(&mut temp);
    serde_json::to_writer(&mut writer, cache)?;
    writer.flush()?;
    drop(writer);
    temp.persist(path)?;
    Ok(())
}

pub(crate) fn read(source: Source) -> Result<Value> {
    let cache = azel_projects::azel_home()?
        .join("desktop/statistics")
        .join(format!("{}-v1.json", source.cache_name()));
    scan(source, source.roots()?, &cache)
}

fn scan(source: Source, roots: Vec<PathBuf>, cache_path: &Path) -> Result<Value> {
    let mut previous: Cache = File::open(cache_path)
        .ok()
        .and_then(|f| serde_json::from_reader(BufReader::new(f)).ok())
        .unwrap_or_default();
    let mut cache = Cache::new();
    let mut skipped = 0;
    let mut changed = false;
    for root in roots {
        if !root.try_exists()? {
            continue;
        }
        for entry in WalkDir::new(&root)
            .into_iter()
            .filter_entry(|entry| source.descend(entry))
        {
            let Ok(entry) = entry else {
                skipped += 1;
                continue;
            };
            let path = entry.path();
            if !entry.file_type().is_file() || !source.accepts(path) {
                continue;
            }
            let cached = previous.remove(path).filter(|old| {
                entry
                    .metadata()
                    .is_ok_and(|m| m.len() == old.size && m.modified().ok() == Some(old.modified))
            });
            let usage = if let Some(cached) = cached {
                cached
            } else {
                changed = true;
                let Ok(usage) = read_file(path, source) else {
                    skipped += 1;
                    continue;
                };
                usage
            };
            cache.insert(path.to_owned(), usage);
        }
    }
    if changed || !previous.is_empty() {
        // A read-only cache directory must not prevent showing the history we just read.
        let _ = save_cache(cache_path, &cache);
    }
    let mut unique: HashMap<&str, &Response> = HashMap::new();
    for response in cache.values().flat_map(|f| &f.responses) {
        // Claude can record several content blocks for one message with increasingly complete usage.
        let current = unique.entry(&response.id).or_insert(response);
        if response.tokens > current.tokens
            || (response.tokens == current.tokens && response.time < current.time)
        {
            *current = response;
        }
    }
    let mut totals = BTreeMap::new();
    for response in unique.into_values() {
        let Some(time) = DateTime::from_timestamp(response.time, 0) else {
            continue;
        };
        let day = time.with_timezone(&Local).date_naive();
        *totals.entry((day, &response.model)).or_insert(0_u64) += response.tokens;
    }
    let rows: Vec<_> = totals.into_iter().map(|((day, model), tokens)| json!({"day": day.to_string(), "model": model, "tokens": tokens})).collect();
    Ok(json!({"rows": rows, "skippedFiles": skipped}))
}

#[cfg(test)]
mod statistics_tests;
