//! How much of each Codex limit was used over time. Codex saves its limits with every token count,
//! so the Usage page can chart weeks from before Azel recorded them, or when it wasn't running.

use super::Source;
use super::decompressed;
use anyhow::Result;
use chrono::DateTime;
use memchr::memmem;
use serde::Deserialize;
use serde::Serialize;
use serde_json::Value;
use serde_json::json;
use std::collections::BTreeMap;
use std::fs::File;
use std::io::BufRead;
use std::io::BufReader;
use std::path::Path;
use std::path::PathBuf;
use std::time::Duration;
use std::time::UNIX_EPOCH;
use walkdir::WalkDir;

/// Codex rounds a window's reset time to slightly different seconds in each response.
const RESET_TOLERANCE: i64 = 5 * 60;

/// One limit window in a saved token count.
#[derive(Deserialize)]
struct Window {
    used_percent: f64,
    window_minutes: i64,
    resets_at: Option<i64>,
}

/// What a limit showed at one moment, in Unix seconds.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
struct Reading {
    time: i64,
    used_percent: f64,
    resets_at: Option<i64>,
}

impl Reading {
    fn shares_window(&self, other: &Self) -> bool {
        match (self.resets_at, other.resets_at) {
            (Some(a), Some(b)) => (a - b).abs() <= RESET_TOLERANCE,
            (a, b) => a == b,
        }
    }
}

type Readings = BTreeMap<i64, Vec<Reading>>;

/// The readings since a Unix time, grouped by the length of their window in minutes.
pub(crate) fn read(since: i64) -> Result<Value> {
    scan(Source::Codex.roots()?, since)
}

fn scan(roots: Vec<PathBuf>, since: i64) -> Result<Value> {
    let oldest = UNIX_EPOCH + Duration::from_secs(since.max(0).unsigned_abs());
    let mut readings = Readings::new();
    for root in roots {
        if !root.try_exists()? {
            continue;
        }
        for entry in WalkDir::new(&root).into_iter().flatten() {
            let path = entry.path();
            let changed = entry
                .metadata()
                .is_ok_and(|m| m.modified().is_ok_and(|time| time >= oldest));
            if entry.file_type().is_file() && Source::Codex.accepts(path) && changed {
                // One unreadable session only leaves a gap.
                let _ = collect(path, since, &mut readings);
            }
        }
    }
    let windows: Vec<_> = readings
        .into_iter()
        .map(|(minutes, readings)| json!({"windowDurationMins": minutes, "readings": condense(readings)}))
        .collect();
    Ok(json!({"windows": windows}))
}

fn collect(path: &Path, since: i64, readings: &mut Readings) -> Result<()> {
    let mut reader = BufReader::new(decompressed(path, File::open(path)?)?);
    let mut line = Vec::new();
    loop {
        line.clear();
        if reader.read_until(b'\n', &mut line)? == 0 {
            return Ok(());
        }
        // Skip tool output and images, which dominate these files, without decoding them.
        if memmem::find(&line, br#""rate_limits":{"#).is_none() {
            continue;
        }
        let Ok(row) = serde_json::from_slice::<Value>(&line) else {
            continue;
        };
        let limits = &row["payload"]["rate_limits"];
        // Older sessions don't name the limit. Named ones can belong to a single model.
        if limits["limit_id"].as_str().is_some_and(|id| id != "codex") {
            continue;
        }
        let Some(time) = row["timestamp"]
            .as_str()
            .and_then(|time| DateTime::parse_from_rfc3339(time).ok())
            .map(|time| time.timestamp())
            .filter(|time| *time >= since)
        else {
            continue;
        };
        for slot in ["primary", "secondary"] {
            if let Ok(window) = Window::deserialize(&limits[slot]) {
                readings
                    .entry(window.window_minutes)
                    .or_default()
                    .push(Reading {
                        time,
                        used_percent: window.used_percent,
                        resets_at: window.resets_at,
                    });
            }
        }
    }
}

/// Keeps the first and last reading at each percentage.
fn condense(mut readings: Vec<Reading>) -> Vec<Reading> {
    readings.sort_by_key(|reading| reading.time);
    let mut runs: Vec<(Reading, i64)> = Vec::new();
    for reading in readings {
        match runs.last_mut() {
            // Usage only falls when a window resets. Sessions running at once can report slightly old limits.
            Some((first, end))
                if first.shares_window(&reading) && reading.used_percent <= first.used_percent =>
            {
                *end = reading.time;
            }
            _ => {
                let time = reading.time;
                runs.push((reading, time));
            }
        }
    }
    runs.into_iter()
        .flat_map(|(first, end)| {
            let last = (end > first.time).then(|| Reading {
                time: end,
                ..first.clone()
            });
            std::iter::once(first).chain(last)
        })
        .collect()
}

#[cfg(test)]
#[path = "limit_history_tests.rs"]
mod tests;
