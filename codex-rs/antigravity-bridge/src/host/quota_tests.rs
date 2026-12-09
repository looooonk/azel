use super::super::test_support::Agent;
use super::super::test_support::PROJECT;
use super::super::test_support::events_until;
use super::super::test_support::fake_host;
use super::*;
use crate::AntigravitySettings;
use crate::HostEvent;
use crate::store::Store;
use codex_app_server_protocol::UserInput;
use codex_utils_absolute_path::AbsolutePathBuf;
use pretty_assertions::assert_eq;
use std::sync::Arc;
use std::sync::Mutex;
use tokio::sync::mpsc;

const USAGE: &str = r#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[
    {"name":"Gemini Models","buckets":[{"id":"gemini-5h","window":"5h","remaining_fraction":0.9}]},
    {"name":"Claude and GPT models","buckets":[{"id":"3p-5h","window":"5h","remaining_fraction":1}]}]}}}"#;

fn host_with_quota(
    quota: Option<&str>,
) -> (
    AntigravityHost,
    mpsc::UnboundedReceiver<HostEvent>,
    Arc<Mutex<Agent>>,
) {
    let agent = Arc::new(Mutex::new(Agent::default()));
    agent.lock().unwrap().quota = quota.map(str::to_string);
    let (host, events) = fake_host(Store::in_memory(), agent.clone());
    (host, events, agent)
}

fn announced(event: &HostEvent) -> Option<&RateLimitSnapshot> {
    match event {
        HostEvent::Notification(notification) => match &**notification {
            ServerNotification::AccountRateLimitsUpdated(updated) => Some(&updated.rate_limits),
            _ => None,
        },
        HostEvent::Request(_) => None,
    }
}

/// Receives events until the limits were announced, returning them.
async fn announcement(events: &mut mpsc::UnboundedReceiver<HostEvent>) -> RateLimitSnapshot {
    events_until(events, |event| announced(event).is_some())
        .await
        .iter()
        .find_map(announced)
        .cloned()
        .unwrap()
}

/// Waits for the read under way to end.
async fn settled(host: &AntigravityHost) {
    tokio::time::timeout(Duration::from_secs(5), async {
        while lock(&host.inner.quota).reading {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("the quota read did not end");
}

#[tokio::test]
async fn the_first_call_reads_in_the_background_and_later_calls_reuse_it() {
    let (host, mut events, agent) = host_with_quota(Some(USAGE));

    assert_eq!(host.rate_limits(), None);
    let limits = announcement(&mut events).await;
    assert_eq!(
        limits.limit_id.as_deref(),
        Some(crate::ANTIGRAVITY_LIMIT_ID)
    );
    assert_eq!(
        limits.primary.as_ref().map(|window| window.used_percent),
        Some(10),
        "only the Gemini models' limits are reported"
    );
    assert_eq!(host.rate_limits(), Some(limits));
    settled(&host).await;
    assert_eq!(agent.lock().unwrap().quota_reads, 1);
}

#[tokio::test]
async fn a_failed_read_keeps_the_last_limits_without_asking_again_at_once() {
    let (host, mut events, agent) = host_with_quota(Some(USAGE));
    host.rate_limits();
    let limits = announcement(&mut events).await;

    agent.lock().unwrap().quota = None;
    host.refresh_rate_limits();
    settled(&host).await;
    assert_eq!(host.rate_limits(), Some(limits));
    settled(&host).await;
    assert_eq!(agent.lock().unwrap().quota_reads, 2);
}

#[tokio::test]
async fn a_finished_prompt_reads_the_quota_again() {
    let (host, mut events, agent) = host_with_quota(Some(USAGE));
    let cwd = AbsolutePathBuf::from_absolute_path(PROJECT).unwrap();
    let id = host
        .start_thread(cwd, Vec::new(), AntigravitySettings::default())
        .await
        .unwrap()
        .thread
        .id;
    let input = vec![UserInput::Text {
        text: "hello".to_string(),
        text_elements: Vec::new(),
    }];
    host.start_turn(
        &id,
        input,
        "client-hello".to_string(),
        AntigravitySettings::default(),
    )
    .await
    .unwrap();

    announcement(&mut events).await;
    settled(&host).await;
    assert_eq!(agent.lock().unwrap().quota_reads, 1);
}

#[tokio::test]
async fn a_request_during_a_read_reads_again_once_it_ends() {
    let (host, mut events, agent) = host_with_quota(Some(USAGE));
    lock(&host.inner.quota).reading = true;
    host.refresh_rate_limits();
    assert!(lock(&host.inner.quota).read_again);
    assert_eq!(agent.lock().unwrap().quota_reads, 0);

    host.read_rate_limits().await;
    announcement(&mut events).await;
    announcement(&mut events).await;
    settled(&host).await;
    assert_eq!(agent.lock().unwrap().quota_reads, 2);
    assert!(!lock(&host.inner.quota).read_again);
}
