use super::*;
use crate::legacy_core::config::ConfigBuilder;
use codex_config::LoaderOverrides;
use codex_config::types::OtelExporterKind;
use color_eyre::Result;
use pretty_assertions::assert_eq;

const LAUNCH_SIZE: Size = Size::new(80, 24);

fn observer(size: Size) -> TerminalSizeObserver {
    TerminalSizeObserver::new(vec![("backend", "in_process")], size)
}

/// Loads a configuration that exports metrics, then pauses the clock for the test to drive.
async fn metrics_config() -> Result<Config> {
    let home = tempfile::tempdir()?;
    let mut config = ConfigBuilder::default()
        .codex_home(home.path().to_path_buf())
        .fallback_cwd(Some(home.path().to_path_buf()))
        .loader_overrides(LoaderOverrides::without_managed_config_for_tests())
        .build()
        .await?;
    config.otel.metrics_exporter = OtelExporterKind::Statsig;
    config.analytics_enabled = None;
    tokio::time::pause();
    Ok(config)
}

#[tokio::test]
async fn a_resize_settles_once_the_size_holds_still() -> Result<()> {
    let config = metrics_config().await?;
    let thread_id = ThreadId::new();
    let mut sizes = observer(LAUNCH_SIZE);
    let not_read = || -> io::Result<Size> {
        unreachable!("the size is read only after the settle delay");
    };

    sizes.observe(&config, Size::new(100, 30), thread_id, None);
    sizes.settle(&config, not_read)?;
    assert!(sizes.is_settling());

    // The size changed again after the last pass of the event loop.
    tokio::time::advance(TERMINAL_RESIZE_SETTLE_DELAY).await;
    let settled = Size::new(130, 50);
    sizes.settle(&config, || Ok(settled))?;
    sizes.observe(&config, settled, thread_id, None);
    sizes.settle(&config, not_read)?;
    assert!(sizes.is_settling());

    tokio::time::advance(TERMINAL_RESIZE_SETTLE_DELAY).await;
    sizes.settle(&config, || Ok(settled))?;
    assert_eq!(sizes, observer(settled));
    Ok(())
}

#[tokio::test]
async fn turning_metrics_off_drops_a_pending_resize() -> Result<()> {
    let mut config = metrics_config().await?;
    let thread_id = ThreadId::new();
    let resized = Size::new(130, 50);
    let mut sizes = observer(LAUNCH_SIZE);
    sizes.observe(&config, resized, thread_id, None);
    assert!(sizes.is_settling());

    config.otel.metrics_exporter = OtelExporterKind::None;
    sizes.observe(&config, resized, thread_id, Some("turn"));
    assert_eq!(sizes, observer(resized));
    Ok(())
}
