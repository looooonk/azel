//! Renders the shell for benchmarks without a live app-server.

use super::render::ShellView;
use super::*;
use itertools::Itertools;
use ratatui::buffer::Buffer;
use ratatui::layout::Rect;

const BENCH_AREA: Rect = Rect::new(
    /*x*/ 0, /*y*/ 0, /*width*/ 120, /*height*/ 40,
);
const LONG_HISTORY_TURNS: usize = MAX_TRANSCRIPT_LINES / 2;
const APPROX_OUTPUT_TOKENS_PER_TURN: usize = 260;
const APPROX_STREAMING_OUTPUT_TOKENS: usize = 50_000;
const BENCH_TOOL_ITEM_ID: &str = "tool-output-bench";

/// Reusable app-shell state for render benchmarks.
pub struct RenderFixture {
    shell: ShellState,
    next_tool_output_line: usize,
}

impl RenderFixture {
    pub fn render(&self) -> String {
        render_to_string(&self.shell)
    }

    pub fn scroll_and_render(&mut self) -> String {
        self.toggle_scroll();
        self.render()
    }

    pub fn append_tool_output_and_render(&mut self) -> String {
        self.append_tool_output();
        self.render()
    }

    pub fn append_tool_output_scroll_and_render(&mut self) -> String {
        self.append_tool_output();
        self.toggle_scroll();
        self.render()
    }

    fn toggle_scroll(&mut self) {
        if self.shell.transcript_scroll == 0 {
            self.shell.scroll_transcript_up(TRANSCRIPT_PAGE_SCROLL_STEP);
        } else {
            self.shell
                .scroll_transcript_down(TRANSCRIPT_PAGE_SCROLL_STEP);
        }
    }

    fn append_tool_output(&mut self) {
        let line = self.next_tool_output_line;
        self.next_tool_output_line = self.next_tool_output_line.saturating_add(1);
        self.shell.push_output_delta_with_status_for_item(
            BENCH_TOOL_ITEM_ID,
            format!(
                "cargo build output line {line}: compiling a representative workspace dependency\n"
            ),
            ToolBlockStatus::Running,
        );
    }
}

pub fn long_history_fixture() -> RenderFixture {
    let mut shell = bench_fixture();
    shell.transcript.clear();
    shell.streaming_assistant.clear();

    let assistant_output = std::iter::repeat_n("response", APPROX_OUTPUT_TOKENS_PER_TURN).join(" ");
    for index in 0..LONG_HISTORY_TURNS {
        shell.push_user(format!(
            "long history user turn {index}: continue the benchmark conversation"
        ));
        shell.push_assistant(format!("turn {index}: {assistant_output}"));
    }

    RenderFixture {
        shell,
        next_tool_output_line: 0,
    }
}

pub fn folded_tool_history_fixture(calls_per_turn: usize) -> RenderFixture {
    let mut shell = bench_fixture();
    shell.clear_visible_transcript();
    for turn in 0..64 {
        shell.push_user(format!("Inspect workspace {turn}"));
        for call in 0..calls_per_turn {
            let id = format!("{turn}-{call}");
            shell.push_tool_with_status_for_item(
                &id,
                "exec pwd",
                ToolBlockStatus::Success,
                Some(tool_groups::ToolAction::Command),
            );
            shell.push_output_with_status_for_item(&id, "/workspace", ToolBlockStatus::Success);
        }
        shell.push_assistant("Done.");
    }
    RenderFixture {
        shell,
        next_tool_output_line: 0,
    }
}

pub fn long_streaming_turn_fixture() -> RenderFixture {
    let mut shell = bench_fixture();
    shell.transcript.clear();
    shell.streaming_assistant =
        std::iter::repeat_n("streaming", APPROX_STREAMING_OUTPUT_TOKENS).join(" ");

    RenderFixture {
        shell,
        next_tool_output_line: 0,
    }
}

pub fn active_tool_output_fixture() -> RenderFixture {
    let mut fixture = long_history_fixture();
    fixture.shell.push_tool_with_status_for_item(
        BENCH_TOOL_ITEM_ID,
        "exec cargo build --workspace",
        ToolBlockStatus::Running,
        Some(tool_groups::ToolAction::Command),
    );
    let initial_output = (0..TRANSCRIPT_OUTPUT_HIGH_WATER_LINES)
        .map(|line| {
            format!(
                "cargo build output line {line}: compiling a representative workspace dependency"
            )
        })
        .join("\n");
    fixture.shell.push_output_with_status_for_item(
        BENCH_TOOL_ITEM_ID,
        initial_output,
        ToolBlockStatus::Running,
    );
    fixture.next_tool_output_line = TRANSCRIPT_OUTPUT_HIGH_WATER_LINES;
    fixture
}

fn bench_fixture() -> ShellState {
    let thread_id = ThreadId::new();
    let mut shell = ShellState {
        graphics: Default::default(),
        pets: pets::PetState::default(),
        status_surfaces: status_surfaces::StatusSurfaces::default(),
        warnings: diagnostic_commands::WarningHistory::default(),
        background_sessions: HashMap::new(),
        warm_session: None,
        model_catalog_changed: false,
        unread_completion: false,
        waiting_for_writer: false,
        side_parent: None,
        recap: recap::RecapState::default(),
        automatic_recap: automatic_recap::AutomaticRecap::default(),
        automatic_title: Default::default(),
        ephemeral: false,
        can_accept_direct_input: true,
        daybreak_enabled: false,
        model_provider_id: "openai".to_string(),
        bridged: None,
        harness_switch: Default::default(),
        harness_commands: Vec::new(),
        claude_tasks: Vec::new(),
        next_model_provider: None,
        next_provider_model: None,
        voice: voice::VoiceState::default(),
        worktree_loader: None,
        pending_worktree: None,
        thread_id,
        session_unavailable_reason: None,
        thread_name: Some("bench".to_string()),
        model: "gpt-5-codex".to_string(),
        available_models: Vec::new(),
        permission_modes: permission_modes::PermissionMode::ALL.to_vec(),
        service_tier_features: codex_features::Features::with_defaults(),
        cwd: "/workspace/azel".to_string(),
        approval_policy: codex_app_server_protocol::AskForApproval::OnRequest,
        approvals_reviewer: codex_protocol::config_types::ApprovalsReviewer::User,
        permission_profile: codex_protocol::models::PermissionProfile::workspace_write(),
        active_permission_profile: None,
        runtime_workspace_roots: Vec::new(),
        reasoning_effort: None,
        service_tier: None,
        collaboration_mode: None,
        personality: None,
        input_hint: None,
        transcript: VecDeque::new(),
        transcript_scroll: 0,
        transcript_scroll_max: Cell::new(0),
        transcript_effective_scroll: Cell::new(None),
        transcript_viewport_anchor: RefCell::new(None),
        transcript_selection: None,
        transcript_selection_needs_reveal: Cell::new(false),
        text_selection: TextSelectionState::default(),
        transcript_render_cache: RefCell::new(TranscriptRenderCache::default()),
        terminal_clear_requested: Cell::new(false),
        projects: Default::default(),
        session_list: SessionListState::default(),
        settings: SettingsState::default(),
        mcp_inventory: McpInventorySummary::default(),
        mcp_catalog: None,
        plugin_inventory: PluginInventorySummary::default(),
        plugin_catalog: None,
        tui_theme: None,
        app_theme: TuiAppTheme::TokyoNight,
        animations: true,
        shimmer_enabled: true,
        show_tooltips: true,
        command_palette: None,
        selector: None,
        pending_account_auth: None,
        codex_home: std::path::PathBuf::from("/tmp/codex-home"),
        client_config_path: AbsolutePathBuf::resolve_path_against_base(
            "codex-home/config.toml",
            std::env::temp_dir(),
        ),
        resume_cwd_runtime: ResumeCwdRuntime {
            launch_cwd: std::path::PathBuf::from("/workspace/azel"),
            explicit_cwd: None,
            uses_remote_workspace_or_environment: false,
            daemon_update_available: false,
        },
        dashboard_route: DashboardRoute::Sessions,
        dashboard_visible: true,
        dashboard_resize: dashboard_resize::DashboardResizeState::default(),
        dashboard_scroll: Cell::new(0),
        pointer_position: None,
        agents_focused: false,
        composer_layout: Default::default(),
        composer: {
            let mut composer = ComposerState::default();
            composer.set_text("Benchmark the app shell render path");
            composer
        },
        slash_command_popup: SlashCommandPopupState::default(),
        rewind: rewind::RewindState::default(),
        workspace_command_runner: None,
        pending_shell_command: None,
        session_hydration: SessionHydrationState::default(),
        goal_rate_limit_recovery: GoalRateLimitRecoveryState::default(),
        exit_confirmation_pending: false,
        keybindings: keybindings::ShellKeymap::default(),
        transcript_find: None,
        pending_update_action: None,
        recent_guardian_denials: Default::default(),
        ide: Default::default(),
        clipboard_lease: None,
        last_finished_turn: None,
        active_turn_id: Some("turn-bench-1234567890".to_string()),
        turn_started_at: Some(std::time::Instant::now()),
        compaction_item_id: None,
        output_rate: Default::default(),
        turn_outputs: HashMap::new(),
        pending_approval: None,
        pending_session_delete: None,
        pending_elicitation: None,
        queued_interactive_requests: VecDeque::new(),
        pending_external_agent_import: None,
        pending_mcp_management: None,
        pending_plugin_management: None,
        pending_prompt_submission: None,
        pending_user_input: None,
        pending_vim_input: None,
        safety_buffering: SafetyBufferingState::default(),
        streaming_assistant: String::new(),
        streaming_assistant_item_id: None,
        streaming_assistant_revision: next_transcript_render_revision(),
        plan_explanation: Some("Keep render performance bounded.".to_string()),
        plan_steps: vec![
            TurnPlanStep {
                step: "Large transcript".to_string(),
                status: codex_app_server_protocol::TurnPlanStepStatus::InProgress,
            },
            TurnPlanStep {
                step: "Long streaming turn".to_string(),
                status: codex_app_server_protocol::TurnPlanStepStatus::Pending,
            },
        ],
        active_goal: None,
        tool_activity: VecDeque::from([ToolActivity {
            id: "tool-bench".to_string(),
            title: "render benchmark".to_string(),
            status: "running".to_string(),
        }]),
        agent_activity: AgentActivityState::for_root(thread_id.to_string()),
        agent_log: None,
        agent_panel: None,
        tool_output: None,
        tool_review: None,
        preview: None,
        diff_store: DiffStore::with_display_root(std::path::Path::new("/workspace/azel")),
        diff_view: None,
        agent_history_task: None,
        active_agent_thread_ids: HashSet::new(),
        deferred_unsubscribe_thread_ids: Vec::new(),
        subscription_cleanup_task: None,
        backend_actions: backend_actions::BackendActions::default(),
        queue_state: DurableQueueState::default(),
        subagent_activity: VecDeque::new(),
        latest_diff: Some(DiffSummary {
            files: 4,
            additions: 320,
            removals: 12,
        }),
        workspace_git_status: None,
        workspace_status_refresh_due: false,
        rate_limits: Vec::new(),
        status: "benchmarking".to_string(),
        chrome_animation_frame: 0,
        start_logo_frame: 0,
        token_usage: TokenUsage {
            input_tokens: 120_000,
            cached_input_tokens: 30_000,
            output_tokens: 35_000,
            reasoning_output_tokens: 8_000,
            total_tokens: 155_000,
        },
        context_token_usage: TokenUsage {
            input_tokens: 120_000,
            cached_input_tokens: 30_000,
            output_tokens: 35_000,
            reasoning_output_tokens: 8_000,
            total_tokens: 155_000,
        },
        model_context_window: Some(200_000),
        thread_usage: None,
    };
    shell.push_system("Azel app shell benchmark");
    shell
}

fn render_to_string(shell: &ShellState) -> String {
    let mut buf = Buffer::empty(BENCH_AREA);
    ShellView { shell }.render(BENCH_AREA, &mut buf);
    buffer_contents(&buf, BENCH_AREA)
}

fn buffer_contents(buf: &Buffer, area: Rect) -> String {
    let mut rows = Vec::new();
    for y in area.y..area.bottom() {
        let mut row = String::new();
        for x in area.x..area.right() {
            if let Some(cell) = buf.cell((x, y)) {
                row.push_str(cell.symbol());
            }
        }
        rows.push(row.trim_end().to_string());
    }
    rows.join("\n")
}
