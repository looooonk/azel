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

const GROUPS: [&str; 2] = ["antigravity", "antigravity-claude-and-gpt"];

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

fn ids(limits: &[RateLimitSnapshot]) -> Vec<&str> {
    limits
        .iter()
        .filter_map(|limit| limit.limit_id.as_deref())
        .collect()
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

/// Receives events until every group's limits were announced, returning those announcements.
async fn announcements(events: &mut mpsc::UnboundedReceiver<HostEvent>) -> Vec<RateLimitSnapshot> {
    let last = GROUPS[GROUPS.len() - 1];
    events_until(events, |event| {
        announced(event).is_some_and(|limits| limits.limit_id.as_deref() == Some(last))
    })
    .await
    .iter()
    .filter_map(announced)
    .cloned()
    .collect()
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
    let limits = announcements(&mut events).await;
    assert_eq!(ids(&limits), GROUPS);
    assert_eq!(host.rate_limits(), Some(limits));
    settled(&host).await;
    assert_eq!(agent.lock().unwrap().quota_reads, 1);
}

#[tokio::test]
async fn a_failed_read_keeps_the_last_limits_without_asking_again_at_once() {
    let (host, mut events, agent) = host_with_quota(Some(USAGE));
    host.rate_limits();
    let limits = announcements(&mut events).await;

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

    assert_eq!(ids(&announcements(&mut events).await), GROUPS);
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
    announcements(&mut events).await;
    announcements(&mut events).await;
    settled(&host).await;
    assert_eq!(agent.lock().unwrap().quota_reads, 2);
    assert!(!lock(&host.inner.quota).read_again);
}
