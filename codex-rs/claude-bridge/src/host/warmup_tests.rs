// The stand-in `claude` is a shell script.
#![cfg(unix)]

use super::super::test_support::Fake;
use super::super::test_support::FakeClaude;
use super::*;
use crate::ThreadSettings;
use pretty_assertions::assert_eq;

fn quick(timing: Timing) -> Fake {
    Fake {
        timing: Timing {
            retry_delay: Duration::ZERO,
            ..timing
        },
        ..Fake::default()
    }
}

#[tokio::test]
async fn claude_code_installed_while_azel_runs_becomes_available() {
    let claude = FakeClaude::with(Fake {
        installed: false,
        ..Fake::default()
    });
    assert!(matches!(
        claude.host.binary().await,
        Err(BridgeError::Unavailable(_))
    ));

    claude.install();
    let version = claude.host.binary().await.expect("found").version().clone();
    assert_eq!(version, azel_claude_code::supported_versions().tested);
}

#[tokio::test]
async fn a_release_that_dropped_a_flag_is_refused_by_name() {
    let claude = FakeClaude::with(Fake {
        missing_flag: Some("--fork-session"),
        ..Fake::default()
    });
    let refused = claude.host.binary().await.expect_err("refused");
    assert_eq!(
        refused.to_string(),
        format!(
            "Claude Code is not available: Claude Code {} no longer offers --fork-session, which \
             Azel relies on",
            azel_claude_code::supported_versions().tested
        )
    );
}

#[tokio::test]
async fn an_untested_release_warns_once_when_a_session_opens() {
    let mut claude = FakeClaude::with(Fake {
        version: "99.0.0".to_string(),
        ..Fake::default()
    });
    // Warming up for a window that may only ever use Codex says nothing.
    claude.host.warm_up(&claude.cwd()).await.expect("warm up");
    claude.events_until("rate limits Fable").await;
    assert_eq!(claude.pending_events(), Vec::<String>::new());

    for _ in 0..2 {
        claude
            .host
            .start_thread(claude.cwd(), ThreadSettings::default())
            .await
            .expect("start");
    }
    let warnings: Vec<String> = claude
        .pending_events()
        .into_iter()
        .filter(|event| event.starts_with("warning"))
        .collect();
    assert_eq!(
        warnings,
        vec![format!(
            "warning Claude Code 99.0.0 is newer than {}, the newest release Azel has been \
             tested with. Claude Code sessions may not work as expected.",
            azel_claude_code::supported_versions().tested
        )]
    );
    claude.host.shutdown().await;
}

#[tokio::test]
async fn catalog_discovery_can_skip_subscription_queries() {
    let claude = FakeClaude::with(quick(Timing {
        spare_grace: Duration::from_millis(30),
        ..Timing::default()
    }));
    let catalog = claude
        .host
        .model_catalog(&claude.cwd())
        .await
        .expect("catalog");
    claude
        .until("the catalog process exited", |claude| claude.exits() == 1)
        .await;
    assert_eq!(
        (
            catalog.models.len(),
            claude.input().iter().any(|line| line.contains("get_usage"))
        ),
        (1, false)
    );
}

#[tokio::test]
async fn a_warmed_up_process_is_stopped_when_no_session_adopts_it() {
    let mut claude = FakeClaude::with(quick(Timing {
        spare_grace: Duration::from_millis(100),
        ..Timing::default()
    }));
    let catalog = claude.host.warm_up(&claude.cwd()).await.expect("warm up");
    assert_eq!(catalog.models.len(), 1);
    claude.events_until("rate limits Fable").await;

    claude
        .until("the spare has exited", |claude| claude.exits() == 1)
        .await;
    // The catalog and limits stay available with no process running, and
    // asking for them starts none while the limits are recent.
    let limits = claude.host.rate_limits().await.expect("limits");
    let used = |snapshot: &RateLimitSnapshot| {
        (
            snapshot.limit_id.clone(),
            [&snapshot.primary, &snapshot.secondary]
                .map(|window| window.as_ref().map(|window| window.used_percent)),
        )
    };
    assert_eq!(
        (
            claude.host.cached_catalog(),
            limits.snapshots().map(used).collect::<Vec<_>>(),
            claude.launches().len(),
        ),
        (
            Some(catalog),
            vec![
                (Some(CLAUDE_LIMIT_ID.to_string()), [Some(25), None]),
                (Some("claude-code-fable".to_string()), [None, Some(40)]),
            ],
            1
        )
    );
}

#[tokio::test]
async fn a_session_started_right_after_warming_up_adopts_the_process() {
    let claude = FakeClaude::new();
    claude.host.warm_up(&claude.cwd()).await.expect("warm up");
    let opened = claude
        .host
        .start_thread(claude.cwd(), ThreadSettings::default())
        .await
        .expect("start");

    let launches = claude.launches();
    assert_eq!(
        (
            launches.len(),
            launches[0].contains(&format!("--session-id {}", opened.thread.id))
        ),
        (1, true)
    );
    claude.host.shutdown().await;
    assert_eq!(claude.exits(), 1);
}

#[tokio::test]
async fn callers_that_arrive_while_claude_code_starts_share_one_process() {
    let claude = FakeClaude::with(Fake {
        start_delay: "0.3",
        ..Fake::default()
    });
    let cwd = claude.cwd();
    let (first, second, opened) = tokio::join!(
        claude.host.warm_up(&cwd),
        claude.host.warm_up(&cwd),
        claude
            .host
            .start_thread(cwd.clone(), ThreadSettings::default()),
    );
    let opened = opened.expect("start");

    let launches = claude.launches();
    assert_eq!(
        (
            first.expect("warm up") == second.expect("warm up"),
            launches.len(),
            launches[0].contains(&format!("--session-id {}", opened.thread.id))
        ),
        (true, 1, true)
    );
    claude.host.shutdown().await;
}

#[tokio::test]
async fn shutting_down_stops_a_process_that_is_still_starting() {
    let claude = FakeClaude::with(Fake {
        start_delay: "0.3",
        ..Fake::default()
    });
    let cwd = claude.cwd();
    let (warmed, ()) = tokio::join!(claude.host.warm_up(&cwd), claude.host.shutdown());
    warmed.expect("warm up");
    assert_eq!((claude.launches().len(), claude.exits()), (1, 1));
}

#[tokio::test]
async fn old_limits_are_refreshed_by_a_process_that_does_not_stay() {
    let mut claude = FakeClaude::with(quick(Timing {
        spare_grace: Duration::ZERO,
        rate_limits_max_age: Duration::ZERO,
        ..Timing::default()
    }));
    claude.host.warm_up(&claude.cwd()).await.expect("warm up");
    claude.events_until("rate limits Fable").await;
    claude
        .until("the spare has exited", |claude| claude.exits() == 1)
        .await;

    // The answer does not wait for the process that refreshes it.
    assert!(claude.host.rate_limits().await.is_some());
    claude.events_until("rate limits Fable").await;
    claude
        .until("the probe has exited", |claude| claude.exits() == 2)
        .await;
    let launches = claude.launches();
    assert_eq!(
        (
            launches.len(),
            launches[1].contains("--no-session-persistence")
        ),
        (2, true)
    );
}
