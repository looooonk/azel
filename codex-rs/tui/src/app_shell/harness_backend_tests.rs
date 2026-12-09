use super::*;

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
        AppShellBackend::resume_thread_in_background(backend, unreachable!(), unreachable!())
    });
    let turn = future_size(|| {
        let backend: &HarnessBackend = unreachable!();
        AppShellBackend::turn_start_in_background(backend, unreachable!())
    });
    assert!(resume <= 256, "a routed resume future takes {resume} bytes");
    assert!(turn <= 256, "a routed turn future takes {turn} bytes");
}
