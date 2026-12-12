//! A fully populated shell for snapshot tests.

use super::DiffSummary;
use super::ResumeCwdRuntime;
use super::ShellState;
use super::ToolActivity;
use super::ToolBlockStatus;
use super::agent_activity::AgentActivityState;
use super::automatic_recap;
use super::backend_actions;
use super::composer::ComposerState;
use super::dashboard_resize;
use super::diagnostic_commands;
use super::diff_view::DiffStore;
use super::goal_rate_limit_recovery::GoalRateLimitRecoveryState;
use super::integrations::McpInventorySummary;
use super::integrations::PluginInventorySummary;
use super::keybindings;
use super::navigation::DashboardRoute;
use super::next_transcript_render_revision;
use super::permission_modes;
use super::pets;
use super::queued_messages::DurableQueueState;
use super::recap;
use super::rewind;
use super::safety_buffering::SafetyBufferingState;
use super::selection_controller::TextSelectionState;
use super::session_hydration::SessionHydrationState;
use super::sessions::SessionListState;
use super::settings::SettingsState;
use super::slash_command_popup::SlashCommandPopupState;
use super::status_surfaces;
use super::tool_groups;
use super::transcript_render::TranscriptRenderCache;
use super::voice;
use crate::app_theme::TuiAppTheme;
use crate::token_usage::TokenUsage;
use codex_app_server_protocol::TurnPlanStep;
use codex_protocol::ThreadId;
use codex_utils_absolute_path::AbsolutePathBuf;
use std::cell::Cell;
use std::cell::RefCell;
use std::collections::HashMap;
use std::collections::HashSet;
use std::collections::VecDeque;

impl ShellState {
    #[cfg(test)]
    pub(super) fn snapshot_fixture() -> Self {
        let thread_id = ThreadId::from_string("01900000-0000-7000-8000-000000000001")
            .expect("valid snapshot thread id");
        let mut shell = Self {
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
            thread_name: Some("stage-one".to_string()),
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
                composer.set_text("Summarize the new shell architecture");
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
            active_turn_id: None,
            turn_started_at: None,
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
            streaming_assistant: "The new shell owns the fullscreen surface.".to_string(),
            streaming_assistant_item_id: None,
            streaming_assistant_revision: next_transcript_render_revision(),
            plan_explanation: Some("Build the standalone shell in slices.".to_string()),
            plan_steps: vec![
                TurnPlanStep {
                    step: "Shell frame".to_string(),
                    status: codex_app_server_protocol::TurnPlanStepStatus::Completed,
                },
                TurnPlanStep {
                    step: "Transcript model".to_string(),
                    status: codex_app_server_protocol::TurnPlanStepStatus::InProgress,
                },
                TurnPlanStep {
                    step: "Approvals".to_string(),
                    status: codex_app_server_protocol::TurnPlanStepStatus::Pending,
                },
            ],
            active_goal: None,
            tool_activity: VecDeque::from([ToolActivity {
                id: "tool-1".to_string(),
                title: "exec just test -p codex-tui".to_string(),
                status: "completed".to_string(),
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
                files: 3,
                additions: 128,
                removals: 24,
            }),
            workspace_git_status: None,
            workspace_status_refresh_due: false,
            rate_limits: Vec::new(),
            status: "thinking".to_string(),
            chrome_animation_frame: 0,
            start_logo_frame: 0,
            token_usage: TokenUsage {
                input_tokens: 1200,
                cached_input_tokens: 300,
                output_tokens: 240,
                reasoning_output_tokens: 80,
                total_tokens: 1440,
            },
            context_token_usage: TokenUsage {
                input_tokens: 1200,
                cached_input_tokens: 300,
                output_tokens: 240,
                reasoning_output_tokens: 80,
                total_tokens: 1440,
            },
            model_context_window: Some(200000),
            thread_usage: None,
        };
        shell.push_user("Create a divergent standalone TUI.");
        shell.push_assistant("Started a fullscreen app shell backed by app-server turns.");
        shell.push_tool_with_status_for_item(
            "tool-1",
            "exec just test -p codex-tui",
            ToolBlockStatus::Success,
            Some(tool_groups::ToolAction::Command),
        );
        shell.push_diff("3 files +128 -24");
        shell
    }
}
