use super::*;
use crate::app_shell::workspace_requests::AccountCommand;
use azel_antigravity_bridge::ANTIGRAVITY_PROVIDER_ID;
use azel_antigravity_bridge::ANTIGRAVITY_REQUEST_PREFIX;
use azel_antigravity_bridge::AntigravityHost;
use azel_claude_bridge::CLAUDE_PROVIDER_ID;
use azel_claude_bridge::CLAUDE_REQUEST_PREFIX;
use azel_claude_bridge::ClaudeHost;
use codex_utils_absolute_path::AbsolutePathBuf;
use pretty_assertions::assert_eq;

/// Both bridged halves of the router over empty stores.
///
/// Tests use UUIDv7 thread IDs only. Neither half looks those up in the
/// session stores of the machine the tests run on.
struct Sides {
    claude: ClaudeSide,
    antigravity: AntigravitySide,
    _home: tempfile::TempDir,
}

impl Sides {
    fn new() -> Self {
        let home = tempfile::tempdir().expect("temporary folder");
        let cwd = AbsolutePathBuf::try_from(home.path().to_path_buf()).expect("absolute path");
        let (claude, _) = ClaudeHost::new(home.path());
        let (antigravity, _) = AntigravityHost::new(home.path());
        Self {
            claude: ClaudeSide::new(claude, cwd.clone()),
            antigravity: AntigravitySide::new(antigravity, cwd),
            _home: home,
        }
    }

    fn owners(&self) -> ThreadOwners<'_> {
        ThreadOwners {
            claude: &self.claude,
            antigravity: &self.antigravity,
        }
    }
}

#[test]
fn a_uuidv7_thread_is_codexs_until_a_bridged_harness_claims_it() {
    let sides = Sides::new();
    let [claude, antigravity, both, unclaimed] = std::array::from_fn(|_| ThreadId::new());
    let harnesses = || [claude, antigravity, both, unclaimed].map(|id| sides.owners().of(id));
    assert_eq!(harnesses(), [Harness::Codex; 4]);

    sides.claude.remember(&claude.to_string());
    sides.antigravity.remember(&antigravity.to_string());
    sides.antigravity.remember(&both.to_string());
    sides.claude.remember(&both.to_string());
    assert_eq!(
        harnesses(),
        [
            Harness::ClaudeCode,
            Harness::Antigravity,
            Harness::ClaudeCode,
            Harness::Codex,
        ]
    );
}

#[test]
fn a_thread_named_in_a_request_routes_by_its_parsed_id() {
    let sides = Sides::new();
    let id = ThreadId::new();
    sides.claude.remember(&id.to_string());
    sides.claude.remember("not-a-thread-id");
    assert_eq!(
        [
            id.to_string().as_str(),
            id.to_string().to_uppercase().as_str(),
            "not-a-thread-id",
            "",
        ]
        .map(|id| sides.owners().of_id(id)),
        [
            Harness::ClaudeCode,
            Harness::ClaudeCode,
            Harness::Codex,
            Harness::Codex,
        ]
    );
}

#[test]
fn grouped_threads_keep_the_order_they_came_in() {
    let sides = Sides::new();
    let ids: [ThreadId; 6] = std::array::from_fn(|_| ThreadId::new());
    for id in [ids[4], ids[1]] {
        sides.claude.remember(&id.to_string());
    }
    for id in [ids[5], ids[2]] {
        sides.antigravity.remember(&id.to_string());
    }
    assert_eq!(
        sides.owners().group(ids.to_vec()),
        ThreadsByHarness {
            codex: vec![ids[0], ids[3]],
            claude: vec![ids[1], ids[4]],
            antigravity: vec![ids[2], ids[5]],
        }
    );
    assert_eq!(
        sides.owners().group(Vec::new()),
        ThreadsByHarness::default()
    );
}

#[test]
fn a_server_request_is_answered_by_the_harness_whose_prefix_starts_its_id() {
    let requests = [
        RequestId::String(format!("{CLAUDE_REQUEST_PREFIX}1")),
        RequestId::String(format!("{ANTIGRAVITY_REQUEST_PREFIX}1")),
        RequestId::String(format!("codex-{CLAUDE_REQUEST_PREFIX}1")),
        RequestId::String(String::new()),
        RequestId::Integer(1),
    ];
    assert_eq!(
        requests.each_ref().map(request_harness),
        [
            Harness::ClaudeCode,
            Harness::Antigravity,
            Harness::Codex,
            Harness::Codex,
            Harness::Codex,
        ]
    );
}

/// Where a request goes from a Codex, a Claude Code, and an Antigravity thread.
fn destinations(request: &WorkspaceRequest) -> [Harness; 3] {
    Harness::ALL.map(|owner| workspace_harness(request, owner))
}

#[test]
fn thread_actions_follow_the_owner_and_other_workspace_requests_stay_with_codex() {
    for request in [
        WorkspaceRequest::Archive,
        WorkspaceRequest::Rename("name".to_string()),
        WorkspaceRequest::Background,
        WorkspaceRequest::Clean,
    ] {
        assert_eq!(destinations(&request), Harness::ALL, "{request:?}");
    }
    let skills = WorkspaceRequest::Skills("/work".into());
    assert_eq!(destinations(&skills), [Harness::Codex; 3]);
}

#[test]
fn claude_reports_go_to_claude_code_except_from_an_antigravity_thread() {
    for request in [WorkspaceRequest::ClaudeMcp, WorkspaceRequest::ClaudePlugins] {
        assert_eq!(
            destinations(&request),
            [
                Harness::ClaudeCode,
                Harness::ClaudeCode,
                Harness::Antigravity,
            ],
            "{request:?}"
        );
    }
}

#[test]
fn an_account_refresh_goes_to_the_provider_it_names_whoever_owns_the_thread() {
    let account = |command: AccountCommand, provider: &str| WorkspaceRequest::Account {
        command,
        provider: provider.to_string(),
    };
    assert_eq!(
        [
            account(AccountCommand::Refresh, "openai"),
            account(AccountCommand::Refresh, CLAUDE_PROVIDER_ID),
            account(AccountCommand::Refresh, ANTIGRAVITY_PROVIDER_ID),
            account(AccountCommand::List, CLAUDE_PROVIDER_ID),
        ]
        .each_ref()
        .map(destinations),
        [
            [Harness::Codex; 3],
            [Harness::ClaudeCode; 3],
            [Harness::Antigravity; 3],
            [Harness::Codex; 3],
        ]
    );
}
