//! Building the shell state for a newly opened session.

use super::ResumeCwdRuntime;
use super::ShellClientConfig;
use super::ShellState;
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
use super::transcript_render::TranscriptRenderCache;
use super::voice;
use crate::session_state::ThreadSessionState;
use crate::token_usage::TokenUsage;
use codex_protocol::openai_models::ModelPreset;
use std::cell::Cell;
use std::cell::RefCell;
use std::collections::HashMap;
use std::collections::HashSet;
use std::collections::VecDeque;

impl ShellState {
    pub(super) fn new(
        session: ThreadSessionState,
        fallback_model: String,
        available_models: Vec<ModelPreset>,
        client_config: ShellClientConfig,
        resume_cwd_runtime: ResumeCwdRuntime,
    ) -> Self {
        let ShellClientConfig {
            codex_home,
            config_path: client_config_path,
            app_theme,
            tui_theme,
            animations,
            shimmer_enabled,
            show_tooltips,
        } = client_config;
        let model = if session.model.is_empty() {
            fallback_model
        } else {
            session.model.clone()
        };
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
            automatic_title: super::automatic_title::AutomaticTitle::new(session.new_for_title),
            ephemeral: session.ephemeral,
            can_accept_direct_input: session.can_accept_direct_input,
            daybreak_enabled: session.daybreak_enabled,
            model_provider_id: session.model_provider_id,
            bridged: session.bridged,
            harness_switch: Default::default(),
            harness_commands: Vec::new(),
            claude_tasks: Vec::new(),
            next_model_provider: None,
            next_provider_model: None,
            voice: voice::VoiceState::default(),
            worktree_loader: None,
            pending_worktree: None,
            thread_id: session.thread_id,
            session_unavailable_reason: None,
            thread_name: session.thread_name,
            model,
            available_models,
            permission_modes: permission_modes::PermissionMode::ALL.to_vec(),
            service_tier_features: codex_features::Features::with_defaults(),
            cwd: session.cwd.to_string(),
            approval_policy: session.approval_policy,
            approvals_reviewer: session.approvals_reviewer,
            permission_profile: session.permission_profile,
            active_permission_profile: session.active_permission_profile,
            runtime_workspace_roots: session.runtime_workspace_roots,
            reasoning_effort: session.reasoning_effort,
            service_tier: session.service_tier,
            collaboration_mode: session.collaboration_mode,
            personality: session.personality,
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
            tui_theme,
            app_theme,
            animations,
            shimmer_enabled,
            show_tooltips,
            command_palette: None,
            selector: None,
            pending_account_auth: None,
            codex_home,
            client_config_path,
            resume_cwd_runtime,
            dashboard_route: DashboardRoute::default(),
            dashboard_visible: false,
            dashboard_resize: dashboard_resize::DashboardResizeState::default(),
            dashboard_scroll: Cell::new(0),
            pointer_position: None,
            agents_focused: false,
            composer_layout: Default::default(),
            composer: ComposerState::default(),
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
            streaming_assistant: String::new(),
            streaming_assistant_item_id: None,
            streaming_assistant_revision: next_transcript_render_revision(),
            plan_explanation: None,
            plan_steps: Vec::new(),
            active_goal: None,
            tool_activity: VecDeque::new(),
            agent_activity: AgentActivityState::for_root(session.thread_id.to_string()),
            agent_log: None,
            agent_panel: None,
            tool_output: None,
            tool_review: None,
            preview: None,
            diff_store: DiffStore::with_display_root(session.cwd.as_path()),
            diff_view: None,
            agent_history_task: None,
            active_agent_thread_ids: HashSet::new(),
            deferred_unsubscribe_thread_ids: Vec::new(),
            subscription_cleanup_task: None,
            backend_actions: backend_actions::BackendActions::default(),
            queue_state: DurableQueueState::default(),
            subagent_activity: VecDeque::new(),
            latest_diff: None,
            workspace_git_status: None,
            workspace_status_refresh_due: false,
            rate_limits: Vec::new(),
            status: "ready".to_string(),
            chrome_animation_frame: 0,
            start_logo_frame: 0,
            token_usage: TokenUsage::default(),
            context_token_usage: TokenUsage::default(),
            model_context_window: None,
            thread_usage: None,
        };
        shell.settings.titles_disabled = shell.title_preference().exists();
        shell.settings.set_harness(shell.harness());
        shell
    }
}
