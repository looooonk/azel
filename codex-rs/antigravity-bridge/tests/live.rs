//! Live checks against the installed `agy` and the user's own Antigravity
//! sign-in and quota. Ignored by default; run them with
//! `just test -p azel-antigravity-bridge --run-ignored only`. The turn uses
//! Gemini 4 Hydrogen at the Medium thinking level and a one-word reply.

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

/// Checks the limits `agy usage` reported: the Gemini models first, then
/// every other group, each with its five-hour and weekly windows.
fn check(limits: &[RateLimitSnapshot]) {
    let main = limits.first().expect("agy usage reports a group");
    assert_eq!(main.limit_id.as_deref(), Some(ANTIGRAVITY_LIMIT_ID));
    assert_eq!(main.limit_name.as_deref(), Some("Gemini"));
    assert!(
        limits
            .iter()
            .any(|limit| limit.limit_name.as_deref() == Some("Claude and GPT")),
        "{limits:?}"
    );
    for limit in limits {
        let windows = [limit.primary.as_ref(), limit.secondary.as_ref()];
        assert_eq!(
            windows.map(|window| window.and_then(|window| window.window_duration_mins)),
            [Some(FIVE_HOURS_MINS), Some(WEEK_MINS)],
            "{limit:?}"
        );
        assert!(
            windows
                .into_iter()
                .flatten()
                .all(|window| (0..=100).contains(&window.used_percent))
        );
    }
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
async fn reports_each_group_of_limits_and_reads_them_again_after_a_turn() {
    let home = tempfile::tempdir().unwrap();
    let project = tempfile::tempdir().unwrap();
    let (host, mut events) = AntigravityHost::new(home.path());

    // The first call starts a read in the background and answers at once.
    assert_eq!(host.rate_limits(), None);
    until(&mut events, |notification| {
        matches!(notification, ServerNotification::AccountRateLimitsUpdated(_))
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

    host.delete(&id).await.unwrap();
    host.shutdown().await;
}
