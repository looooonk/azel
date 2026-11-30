//! The agent communications view for Claude Code sessions, built from the
//! session and its subagent threads instead of rollout files.

use super::Body;
use super::Lane;
use super::Records;
use super::Trace;
use codex_app_server_protocol::Thread;
use std::sync::Arc;

/// Builds the trace of a Claude Code session and its subagents.
pub(in crate::app_shell) fn trace(root: &Thread, subagents: &[Thread]) -> Trace {
    let lanes = std::iter::once(root)
        .chain(subagents)
        .map(|thread| {
            let mut records = Records::projected(thread);
            // A subagent's start item marks the same handoff as its spawn
            // call, which carries the task text; keep only the readable one.
            let readable: Vec<String> = records
                .sent
                .iter()
                .filter(|send| matches!(send.body.as_ref(), Body::Text(_)))
                .map(|send| send.to.clone())
                .collect();
            records.sent.retain(|send| {
                matches!(send.body.as_ref(), Body::Text(_)) || !readable.contains(&send.to)
            });
            let (path, name) = if thread.id == root.id {
                ("/root".to_string(), "root".to_string())
            } else {
                (
                    thread.preview.clone(),
                    thread
                        .agent_nickname
                        .clone()
                        .unwrap_or_else(|| thread.id.clone()),
                )
            };
            Lane::new(thread, path, name, Arc::new(records))
        })
        .collect();
    Trace::assemble(lanes, &root.id, /*partial*/ false)
}
