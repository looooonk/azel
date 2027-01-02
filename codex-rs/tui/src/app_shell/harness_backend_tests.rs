use super::*;
use crate::app_shell::backend::SessionBackend;
use crate::app_shell::backend::TurnBackend;

/// The size of the future a call returns, read from its type without running it.
fn future_size<F>(_call: impl FnOnce() -> F) -> usize {
    std::mem::size_of::<F>()
}

/// Unoptimized builds copy a backend action's future onto the main thread's
/// stack through every wrapper, so a routed future that held each harness's
/// future inline overflowed it when a session was opened.
#[test]
#[allow(unreachable_code, clippy::diverging_sub_expression)]
fn routed_futures_hold_only_the_chosen_harness_future() {
    let resume = future_size(|| {
        let backend: &HarnessBackend = unreachable!();
        SessionBackend::resume_thread_in_background(backend, unreachable!(), unreachable!())
    });
    let turn = future_size(|| {
        let backend: &HarnessBackend = unreachable!();
        TurnBackend::turn_start_in_background(backend, unreachable!())
    });
    let queue = future_size(|| {
        let backend: &HarnessBackend = unreachable!();
        TurnBackend::thread_queue_mutate_in_background(backend, unreachable!(), unreachable!())
    });
    let workspace = future_size(|| {
        let backend: &HarnessBackend = unreachable!();
        AppShellBackend::workspace_request_in_background(backend, unreachable!(), unreachable!())
    });
    let trace = future_size(|| {
        let backend: &HarnessBackend = unreachable!();
        SessionBackend::agent_trace_in_background(backend, unreachable!(), unreachable!())
    });
    let answer = future_size(|| {
        let backend: &HarnessBackend = unreachable!();
        AppShellBackend::resolve_server_request_in_background(
            backend,
            unreachable!(),
            unreachable!(),
        )
    });
    for (call, size) in [
        ("resume", resume),
        ("turn", turn),
        ("queue", queue),
        ("workspace", workspace),
        ("trace", trace),
        ("answer", answer),
    ] {
        assert!(size <= 256, "a routed {call} future takes {size} bytes");
    }
}
