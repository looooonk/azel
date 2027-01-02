//! Live checks against the installed `agy` and the user's own Antigravity
//! sign-in and quota. Ignored by default; run them with
//! `just test -p azel-antigravity-bridge --run-ignored only`. The turn uses
//! Gemini 4 Hydrogen at the Medium thinking level and a one-word reply.
//!
//! Another model is requested only after the turn, so a regression that let
//! it through would spend no quota on it.

#![allow(clippy::expect_used, clippy::unwrap_used)]

use azel_antigravity_bridge::ANTIGRAVITY_LIMIT_ID;
use azel_antigravity_bridge::AntigravityHost;
use azel_antigravity_bridge::AntigravitySettings;
use azel_antigravity_bridge::HostEvent;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use pretty_assertions::assert_eq;
use std::time::Duration;
use tokio::sync::mpsc;

const FIVE_HOURS_MINS: i64 = 5 * 60;
const WEEK_MINS: i64 = 7 * 24 * 60;

fn settings() -> AntigravitySettings {
    AntigravitySettings {
        model: Some("gemini-4-hydrogen".to_string()),
        thought_level: Some("medium".to_string()),
        mode: None,
    }
}

/// Checks the limits `agy usage` reported: the Gemini models' five-hour and
/// weekly windows, and nothing for the other models.
fn check(limits: &RateLimitSnapshot) {
    assert_eq!(limits.limit_id.as_deref(), Some(ANTIGRAVITY_LIMIT_ID));
    assert_eq!(limits.limit_name.as_deref(), Some("Antigravity"));
    let windows = [limits.primary.as_ref(), limits.secondary.as_ref()];
    assert_eq!(
        windows.map(|window| window.and_then(|window| window.window_duration_mins)),
        [Some(FIVE_HOURS_MINS), Some(WEEK_MINS)],
        "{limits:?}"
    );
    assert!(
        windows
            .into_iter()
            .flatten()
            .all(|window| (0..=100).contains(&window.used_percent))
    );
}

/// Receives events until `done` has seen what it needs.
async fn until(
    events: &mut mpsc::UnboundedReceiver<HostEvent>,
    mut done: impl FnMut(&ServerNotification) -> bool,
) {
    tokio::time::timeout(Duration::from_secs(150), async {
        loop {
            let event = events.recv().await.expect("the host stopped");
            if let HostEvent::Notification(notification) = event
                && done(&notification)
            {
                return;
            }
        }
    })
    .await
    .expect("timed out waiting for Antigravity");
}

#[tokio::test]
#[ignore = "runs the installed agy with the user's sign-in and quota"]
async fn runs_only_gemini_models_and_reports_their_limits_before_and_after_a_turn() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let (host, mut events) = AntigravityHost::new(home.path());

    // The first call starts a read in the background and answers at once.
    assert_eq!(host.rate_limits(), None);
    until(&mut events, |notification| {
        matches!(
            notification,
            ServerNotification::AccountRateLimitsUpdated(_)
        )
    })
    .await;
    let limits = tokio::time::timeout(Duration::from_secs(30), async {
        loop {
            if let Some(limits) = host.rate_limits() {
                return limits;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await
    .expect("the read never finished");
    check(&limits);

    let cwd = AbsolutePathBuf::from_absolute_path(project.path()).unwrap();
    let id = host
        .start_thread(cwd, Vec::new(), settings())
        .await
        .unwrap()
        .thread
        .id;
    let input = vec![UserInput::Text {
        text: "Without using tools, reply with exactly: ok".to_string(),
        text_elements: Vec::new(),
    }];
    host.start_turn(&id, input, "live-quota".to_string(), settings())
        .await
        .unwrap();
    // The turn's end starts another read, which may land before or after
    // the turn's own completion.
    let (mut completed, mut reread) = (false, false);
    until(&mut events, |notification| {
        match notification {
            ServerNotification::TurnCompleted(_) => completed = true,
            ServerNotification::AccountRateLimitsUpdated(updated) => {
                reread |= updated.rate_limits.limit_id.as_deref() == Some(ANTIGRAVITY_LIMIT_ID);
            }
            _ => {}
        }
        completed && reread
    })
    .await;
    check(&host.rate_limits().expect("the limits were read"));

    // Azel offers only the Gemini models, orchestrators included, and keeps a
    // conversation on one when asked for another.
    let catalog = host
        .cached_catalog()
        .expect("starting a conversation reads the catalog");
    let models: Vec<&str> = catalog
        .models
        .iter()
        .map(|model| model.id.as_str())
        .collect();
    assert!(
        models.iter().all(|model| model.starts_with("gemini")),
        "{models:?}"
    );
    assert!(
        models.iter().any(|model| model.contains("orchestrator")),
        "{models:?}"
    );
    let other_model = AntigravitySettings {
        model: Some("claude-sonnet-5-5".to_string()),
        ..AntigravitySettings::default()
    };
    let kept = host.update_settings(&id, other_model).await.unwrap();
    assert_eq!(kept.model.as_deref(), Some("gemini-4-hydrogen"));

    host.delete(&id).await.unwrap();
    host.shutdown().await;
}

/// Switching back to a previous launch policy must reload the latest saved history.
#[tokio::test]
#[ignore = "runs three command turns with the installed agy and the user's quota"]
async fn full_access_can_be_revoked_and_restored_without_losing_a_turn() {
    use codex_app_server_protocol::ServerRequest;

    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let cwd = AbsolutePathBuf::from_absolute_path(project.path()).unwrap();
    let (host, mut events) = AntigravityHost::new(home.path());
    let full = AntigravitySettings::FULL_ACCESS;
    let choices = |mode: &str| AntigravitySettings {
        mode: Some(mode.to_string()),
        ..settings()
    };
    let id = host
        .start_thread(cwd.clone(), Vec::new(), choices(full))
        .await
        .unwrap()
        .thread
        .id;
    let mut outcomes = Vec::new();
    for (mode, file) in [
        (full, "first.txt"),
        ("default", "second.txt"),
        (full, "third.txt"),
    ] {
        // agy can allow workspace edits even in its default mode. Use the
        // same approval-requiring shell operation on both sides of the switch.
        let input = UserInput::Text {
            text: format!(
                "Use the shell tool only to run the command 'printf cobalt > {file}' in this directory. \
                 Do not use any other tool. If permission is declined, stop immediately. Reply briefly."
            ),
            text_elements: Vec::new(),
        };
        host.start_turn(&id, vec![input], file.to_string(), choices(mode))
            .await
            .unwrap();
        let mut prompted = false;
        tokio::time::timeout(Duration::from_secs(150), async {
            loop {
                match events.recv().await.unwrap() {
                    HostEvent::Request(request) => {
                        let request_id = match *request {
                            ServerRequest::FileChangeRequestApproval { request_id, .. }
                            | ServerRequest::CommandExecutionRequestApproval {
                                request_id, ..
                            } => request_id,
                            other => panic!("unexpected request: {other:?}"),
                        };
                        host.reject(&request_id).await.unwrap();
                        prompted = true;
                    }
                    HostEvent::Notification(n)
                        if matches!(*n, ServerNotification::TurnCompleted(_)) =>
                    {
                        break;
                    }
                    HostEvent::Notification(_) => {}
                }
            }
        })
        .await
        .unwrap();
        outcomes.push((prompted, project.path().join(file).is_file()));
    }
    assert!(host.release(&id).await);
    let reopened = host.resume_thread(&id, cwd).await.unwrap();
    let restored = host.thread_settings(&id).unwrap();
    host.delete(&id).await.unwrap();
    host.shutdown().await;
    assert_eq!(outcomes, [(false, true), (true, false), (false, true)]);
    assert_eq!(restored.mode.as_deref(), Some(full));
    assert_eq!(reopened.turns.len(), 3);
}
