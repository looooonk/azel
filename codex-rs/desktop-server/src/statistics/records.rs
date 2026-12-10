//! Reduce provider transcript lines to one observation per model response.
//! Repeated stream chunks, copied history and quota-only events contribute no extra tokens.

use chrono::DateTime;
use memchr::memmem;
use serde::Deserialize;
use serde::Serialize;
use serde_json::Value;
use std::collections::HashMap;
use std::collections::HashSet;
use std::io;
use std::io::BufRead;

use super::Source;

#[derive(Serialize, Deserialize)]
pub(super) struct Response {
    pub id: String,
    pub time: i64,
    pub model: String,
    pub tokens: u64,
}

#[derive(Default)]
struct CodexContext {
    model: Option<String>,
    current: HashSet<u64>,
    legacy: HashMap<u64, Response>,
}

fn observation(id: &str, timestamp: &Value, model: Option<&str>, tokens: u64) -> Option<Response> {
    if tokens == 0 || id.is_empty() {
        return None;
    }
    let time = DateTime::parse_from_rfc3339(timestamp.as_str()?)
        .ok()?
        .timestamp();
    Some(Response {
        id: id.to_owned(),
        time,
        model: model.unwrap_or("Unknown model").to_owned(),
        tokens,
    })
}

fn count(value: &Value, key: &str) -> u64 {
    value[key].as_u64().unwrap_or_default()
}

impl CodexContext {
    fn visit(&mut self, row: &Value) -> Option<Response> {
        let payload = &row["payload"];
        let time = &row["timestamp"];
        match row["type"].as_str()? {
            "turn_context" => self.model = payload["model"].as_str().map(str::to_owned),
            "token_usage_record" => {
                let response = observation(
                    payload["response_id"].as_str()?,
                    time,
                    self.model.as_deref(),
                    count(&payload["usage"], "total_tokens"),
                )?;
                if let Some(total) = payload["thread_token_usage"]["total_tokens"].as_u64() {
                    self.current.insert(total);
                }
                return Some(response);
            }
            "event_msg" if payload["type"] == "token_count" => {
                let info = &payload["info"];
                let total = info["total_token_usage"]["total_tokens"].as_u64()?;
                if !self.current.contains(&total) && !self.legacy.contains_key(&total) {
                    let stamp = time.as_str()?;
                    let id = format!("legacy/{stamp}/{total}");
                    if let Some(response) = observation(
                        &id,
                        time,
                        self.model.as_deref(),
                        count(&info["last_token_usage"], "total_tokens"),
                    ) {
                        self.legacy.insert(total, response);
                    }
                }
            }
            _ => {}
        }
        None
    }
}

fn claude(row: &Value) -> Option<Response> {
    if row["type"] != "assistant" {
        return None;
    }
    let message = &row["message"];
    let usage = &message["usage"];
    let tokens = count(usage, "input_tokens")
        + count(usage, "cache_creation_input_tokens")
        + count(usage, "cache_read_input_tokens")
        + count(usage, "output_tokens");
    observation(
        message["id"].as_str()?,
        &row["timestamp"],
        message["model"].as_str(),
        tokens,
    )
}

fn antigravity(row: &Value, session: &str) -> Option<Response> {
    if row["source"] != "MODEL" {
        return None;
    }
    let id = format!("{session}/{}", row["step_index"].as_u64()?);
    let tokens =
        count(row, "input_tokens") + count(row, "cache_read_tokens") + count(row, "output_tokens");
    observation(&id, &row["created_at"], row["model"].as_str(), tokens)
}

pub(super) fn responses(
    mut reader: impl BufRead,
    source: Source,
    session: &str,
) -> io::Result<Vec<Response>> {
    let mut result = Vec::new();
    let mut context = CodexContext::default();
    let mut line = Vec::new();
    let markers: &[&[u8]] = match source {
        Source::Codex => &[
            br#""turn_context""#,
            br#""token_usage_record""#,
            br#""token_count""#,
        ],
        Source::Claude => &[br#""usage""#],
        Source::Antigravity => &[br#""output_tokens""#],
    };
    loop {
        line.clear();
        if reader.read_until(b'\n', &mut line)? == 0 {
            break;
        }
        // Tool output and images dominate these files. Only decode lines that can carry metrics.
        if !markers
            .iter()
            .any(|marker| memmem::find(&line, marker).is_some())
        {
            continue;
        }
        let Ok(row) = serde_json::from_slice::<Value>(&line) else {
            continue;
        };
        let response = match source {
            Source::Codex => context.visit(&row),
            Source::Claude => claude(&row),
            Source::Antigravity => antigravity(&row, session),
        };
        result.extend(response);
    }
    result.extend(
        context
            .legacy
            .into_iter()
            .filter(|(total, _)| !context.current.contains(total))
            .map(|(_, response)| response),
    );
    Ok(result)
}
