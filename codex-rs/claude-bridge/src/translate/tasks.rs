//! Work Claude Code keeps running in the background: shell commands started
//! with `run_in_background`, `Monitor` watches, and background subagents.
//!
//! A tool call that hands its work to the background stays a running item in
//! the transcript until Claude Code reports the task finished, so a session
//! that is waiting on a signal shows what it is waiting for.

use super::Translator;
use crate::items::Progress;
use crate::items::ToolCall;
use crate::items::ToolOutcome;
use crate::items::tool_item;
use codex_app_server_protocol::ServerNotification;
use serde_json::Value;
use std::io::Read;

/// The most output Azel reads back from a finished background task.
const MAX_TASK_OUTPUT_BYTES: u64 = 64 * 1024;

/// Finished tasks kept for `/ps`. A long session can finish thousands.
const MAX_FINISHED_TASKS: usize = 32;

/// What a background task runs.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TaskKind {
    Shell,
    Monitor,
    Agent,
    Other,
}

/// Where a background task stands.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TaskStatus {
    Running,
    Completed,
    Failed,
    Stopped,
}

/// A background task, as `/ps` shows it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackgroundTask {
    pub task_id: String,
    pub kind: TaskKind,
    pub description: String,
    pub status: TaskStatus,
    /// Whether Claude Code moved the task to the background.
    pub backgrounded: bool,
    pub started_at_ms: i64,
    pub ended_at_ms: Option<i64>,
    /// The tool call that started the task, if any.
    pub tool_use_id: Option<String>,
}

/// A tool call whose work continues in the background.
pub(super) struct Waiting {
    turn_id: String,
    call: ToolCall,
}

impl Translator {
    /// Applies a `task_*` or `background_tasks_changed` system message.
    pub(super) fn task_event(&mut self, subtype: &str, raw: &Value) -> Vec<ServerNotification> {
        let task_id = raw
            .get("task_id")
            .and_then(Value::as_str)
            .unwrap_or_default();
        match subtype {
            "task_started" => {
                let kind = match raw.get("task_type").and_then(Value::as_str) {
                    Some("local_bash") => TaskKind::Shell,
                    Some("local_agent" | "remote_agent") => TaskKind::Agent,
                    Some(_) | None => TaskKind::Other,
                };
                let tool_use_id = raw
                    .get("tool_use_id")
                    .and_then(Value::as_str)
                    .map(str::to_string);
                let monitor = tool_use_id
                    .as_ref()
                    .and_then(|id| self.turn.as_ref().and_then(|turn| turn.tools.get(id)))
                    .is_some_and(|call| call.name == "Monitor");
                self.tasks.retain(|task| task.task_id != task_id);
                self.tasks_revision += 1;
                self.tasks.push(BackgroundTask {
                    task_id: task_id.to_string(),
                    kind: if monitor { TaskKind::Monitor } else { kind },
                    description: string(raw, "description"),
                    status: TaskStatus::Running,
                    backgrounded: raw.get("is_backgrounded").and_then(Value::as_bool) == Some(true),
                    started_at_ms: super::now_ms(),
                    ended_at_ms: None,
                    tool_use_id,
                });
                Vec::new()
            }
            "task_updated" => {
                let patch = raw.get("patch");
                if let Some(status) = patch
                    .and_then(|patch| patch.get("status"))
                    .and_then(Value::as_str)
                {
                    self.set_task_status(task_id, task_status(status));
                }
                Vec::new()
            }
            "background_tasks_changed" => {
                let listed: Vec<&str> = raw
                    .get("tasks")
                    .and_then(Value::as_array)
                    .into_iter()
                    .flatten()
                    .filter_map(|task| task.get("task_id").and_then(Value::as_str))
                    .collect();
                for task in &mut self.tasks {
                    if listed.contains(&task.task_id.as_str()) && !task.backgrounded {
                        task.backgrounded = true;
                        self.tasks_revision += 1;
                    }
                }
                Vec::new()
            }
            "task_notification" => {
                let status = task_status(
                    raw.get("status")
                        .and_then(Value::as_str)
                        .unwrap_or("completed"),
                );
                self.set_task_status(task_id, status);
                let mut events = self.task_notification(raw);
                let tool_use_id = raw.get("tool_use_id").and_then(Value::as_str);
                if let Some(waiting) = tool_use_id.and_then(|id| self.waiting.remove(id)) {
                    let output = raw
                        .get("output_file")
                        .and_then(Value::as_str)
                        .and_then(read_output)
                        .or_else(|| {
                            raw.get("summary")
                                .and_then(Value::as_str)
                                .map(str::to_string)
                        })
                        .unwrap_or_default();
                    let content = Value::String(output);
                    let outcome = ToolOutcome {
                        content: &content,
                        is_error: status != TaskStatus::Completed,
                        structured: None,
                    };
                    let item = tool_item(&waiting.call, &self.cwd, Progress::Finished(outcome));
                    events.extend(self.item_completed_in(&waiting.turn_id, item));
                }
                events
            }
            _ => Vec::new(),
        }
    }

    /// Keeps a tool item running when its call left work in the background.
    /// Returns whether the item's completion was deferred.
    pub(super) fn defer_to_background(
        &mut self,
        call: &ToolCall,
        structured: Option<&Value>,
    ) -> bool {
        let backgrounded = structured.is_some_and(|result| {
            result.get("backgroundTaskId").is_some()
                || (call.name == "Monitor" && result.get("taskId").is_some())
        });
        if backgrounded {
            self.waiting.insert(
                call.id.clone(),
                Waiting {
                    turn_id: self.turn_id(),
                    call: call.clone(),
                },
            );
        }
        backgrounded
    }

    /// Background tasks, running ones first, newest first within each group.
    pub(crate) fn background_tasks(&self) -> Vec<BackgroundTask> {
        let mut tasks = self.tasks.clone();
        tasks.sort_by_key(|task| {
            (
                task.status != TaskStatus::Running,
                std::cmp::Reverse(task.started_at_ms),
            )
        });
        tasks
    }

    /// A number that changes whenever the background tasks do, so a caller
    /// that polls can skip reading them while nothing happened.
    pub(crate) fn background_tasks_revision(&self) -> u64 {
        self.tasks_revision
    }

    fn set_task_status(&mut self, task_id: &str, status: TaskStatus) {
        let Some(task) = self.tasks.iter_mut().find(|task| task.task_id == task_id) else {
            return;
        };
        if task.status == status {
            return;
        }
        task.status = status;
        self.tasks_revision += 1;
        if status == TaskStatus::Running {
            return;
        }
        task.ended_at_ms.get_or_insert_with(super::now_ms);
        // Tasks finish one at a time, so at most one is ever over the limit.
        let finished = |task: &&BackgroundTask| task.status != TaskStatus::Running;
        if self.tasks.iter().filter(finished).count() <= MAX_FINISHED_TASKS {
            return;
        }
        let oldest = self
            .tasks
            .iter()
            .enumerate()
            .filter(|(_, task)| finished(task))
            .min_by_key(|(_, task)| task.ended_at_ms)
            .map(|(index, _)| index);
        if let Some(index) = oldest {
            self.tasks.remove(index);
        }
    }
}

fn task_status(status: &str) -> TaskStatus {
    match status {
        "completed" => TaskStatus::Completed,
        "failed" | "error" => TaskStatus::Failed,
        "killed" | "stopped" | "cancelled" => TaskStatus::Stopped,
        _ => TaskStatus::Running,
    }
}

fn string(value: &Value, key: &str) -> String {
    value
        .get(key)
        .and_then(Value::as_str)
        .unwrap_or_default()
        .to_string()
}

/// Reads the end of a finished task's output file, which Claude Code writes
/// under its own temporary directory.
fn read_output(path: &str) -> Option<String> {
    let mut file = std::fs::File::open(path).ok()?;
    let length = file.metadata().ok()?.len();
    if length > MAX_TASK_OUTPUT_BYTES {
        use std::io::Seek;
        file.seek(std::io::SeekFrom::Start(length - MAX_TASK_OUTPUT_BYTES))
            .ok()?;
    }
    let mut bytes = Vec::new();
    file.take(MAX_TASK_OUTPUT_BYTES)
        .read_to_end(&mut bytes)
        .ok()?;
    Some(String::from_utf8_lossy(&bytes).into_owned())
}
