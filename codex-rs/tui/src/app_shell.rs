//! First-stage standalone TUI shell for the Azel fork.
//!
//! This intentionally avoids the inherited chat widget and owns a small app-like
//! fullscreen surface that talks to Codex through the app-server harness.

use crate::app_server_session::AgentHistoryTask;
use crate::app_theme::TuiAppTheme;
use crate::clipboard_copy::ClipboardLease;
use crate::legacy_core::config::Config;
#[cfg(test)]
use crate::resume_picker::SessionSelection;
use crate::token_usage::TokenUsage;
#[cfg(test)]
use crate::tui;
use crate::workspace_command::WorkspaceCommandRunner;
use codex_app_server_protocol::FileUpdateChange;
use codex_app_server_protocol::ListMcpServerStatusResponse;
use codex_app_server_protocol::PatchChangeKind;
use codex_app_server_protocol::PluginListResponse;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::ThreadGoal;
use codex_app_server_protocol::ThreadItem;
use codex_app_server_protocol::ThreadUsage;
use codex_app_server_protocol::Turn;
use codex_app_server_protocol::TurnPlanStep;
use codex_app_server_protocol::UserInput;
use codex_protocol::ThreadId;
use codex_protocol::openai_models::ModelPreset;
use codex_utils_absolute_path::AbsolutePathBuf;
use color_eyre::Result;
use color_eyre::eyre::WrapErr;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;
use std::cell::Cell;
use std::cell::RefCell;
use std::collections::HashMap;
use std::collections::HashSet;
use std::collections::VecDeque;
use std::sync::atomic::AtomicU64;
use std::sync::atomic::Ordering;
use std::time::Duration;
use tokio::task::JoinHandle;

mod account_auth;
mod account_limits;
mod agents_overview;
pub(crate) use agents_overview::run_agents_overview;
mod agent_activity;
mod agent_activity_controller;
mod agent_activity_render;
mod agent_history;
mod agent_log;
mod agent_log_format;
mod agent_log_view;
mod agent_panel;
mod agent_text;
mod agent_trace;
mod approval;
mod approval_popup;
mod backend;
mod backend_actions;
mod backend_background;
mod backend_cleanup;
mod command_display;
mod command_palette;
mod command_palette_view;
mod composer;
mod composer_layout;
mod composer_navigation;
mod composer_render;
mod composer_toolbar;
mod daemon;
mod dashboard;
mod dashboard_rate_limits;
mod dashboard_resize;
mod dashboard_view;
mod dashboard_workspace;
mod daybreak;
mod design;
mod diff_horizontal_scroll;
mod diff_metadata_view;
mod diff_model;
mod diff_path;
mod diff_session;
mod diff_style;
mod diff_view;
mod diff_view_controller;
mod diff_view_view;
mod elicitation;
mod events;
mod extension_commands;
mod external_agent_import;
mod goal_commands;
mod goal_rate_limit_recovery;
mod guardian_activity;
mod guardian_denials;
mod harness_backend;
mod harness_picker;
mod hook_activity;
mod ide;
mod input_request_layout;
mod input_request_view;
mod input_router;
mod keybindings;
mod question_input;
mod question_popup;
mod request_popup;
mod review_popup;
mod transcript_find;
mod turn_activity;
pub(crate) use keybindings::validate_keymap;
mod attachments;
mod automatic_recap;
mod automatic_title;
mod bedrock;
mod diagnostic_commands;
mod file_mentions;
mod inline_visualizations;
mod integrations;
mod interactive_requests;
mod local_app_theme;
mod login_method_availability;
mod managed_worktree;
mod mcp_management;
mod media_attachment;
mod modal_view;
mod navigation;
mod open_sessions;
mod output_rate;
mod paste;
mod permission_modes;
mod pets;
mod plugin_management;
mod pointer;
mod preview;
mod project_buttons;
mod project_catalog;
mod project_controller;
mod project_editor;
mod project_hub;
mod project_import;
mod project_library;
mod project_settings;
mod queued_message_popup_view;
mod queued_messages;
mod recap;
mod render;
mod rewind;
mod runtime;
mod safety_buffering;
mod scrollback_view;
mod selection_controller;
mod selector;
mod selector_controller;
mod session_delete;
mod session_events;
mod session_hydration;
mod session_lifecycle;
mod session_list_controller;
mod session_switch;
mod sessions;
mod settings;
mod shell_command;
mod shell_layout;
mod side;
mod slash_command_popup;
mod slash_command_popup_view;
mod slash_commands;
mod source_preview;
mod start_logo;
mod startup;
mod startup_layout;
mod startup_login;
mod startup_model_migration;
mod status_surface_items;
mod status_surface_metadata;
mod status_surface_values;
mod status_surfaces;
mod terminal_output;
mod text_selection;
mod thread_revert;
mod thread_usage;
mod timeline;
mod tool_groups;
mod tool_output;
mod tool_output_view;
mod tool_payload;
mod transcript_copy;
mod transcript_export;
mod transcript_output;
mod transcript_render;
mod transcript_retention;
mod transcript_selection;
mod transcript_view;
mod turn_summary;
mod turn_timer;
mod user_input;
mod vim_input;
mod voice;
mod voice_session;
mod voice_settings;
mod workspace;
mod workspace_commands;
mod workspace_requests;
use account_auth::AccountAuthState;
use agent_activity::AgentActivityState;
use agent_log::AgentLogState;
use approval::ApprovalAction;
use approval::ApprovalSelectionDirection;
use approval::PendingApproval;
use backend::AppShellBackend;
use backend_actions::ActionGroup;
use backend_actions::BackendActionResult;
use command_palette::CommandPaletteAction;
use command_palette::CommandPaletteState;
use composer::ComposerState;
use diff_view::DiffStore;
use diff_view::DiffViewState;
use elicitation::ElicitationChoice;
use elicitation::PendingElicitation;
use elicitation::elicitation_action_from_key;
use external_agent_import::ExternalAgentImportState;
use goal_rate_limit_recovery::GoalRateLimitRecoveryState;
use integrations::McpInventorySummary;
use integrations::PluginInventorySummary;
use interactive_requests::InteractiveRequestRemoval;
use interactive_requests::PendingInteractiveRequest;
use mcp_management::McpManagementState;
use navigation::DashboardRoute;
use plugin_management::PluginManagementState;
use queued_messages::DurableQueueState;
pub(crate) use runtime::run;
#[cfg(test)]
use runtime::start_selected_session;
use safety_buffering::SafetyBufferingState;
use selection_controller::TextSelectionState;
use selector::SelectorState;
use selector::SelectorValue;
use session_delete::PendingSessionDelete;
use session_hydration::SessionHydrationState;
use sessions::SessionListState;
#[cfg(test)]
use settings::SettingsAction;
use settings::SettingsState;
use shell_command::PendingShellCommand;
use shell_command::ShellCommand;
use slash_command_popup::SlashCommandPopupKeyResult;
use slash_command_popup::SlashCommandPopupState;
use slash_commands::LocalSlashCommand;
pub(crate) use startup::StartupOnboardingOutcome;
pub(crate) use startup::run_startup_onboarding;
pub(crate) use startup_login::LoginOnboardingOutcome;
pub(crate) use startup_login::run_login_onboarding;
use tool_output::ToolOutputBuffer;
use tool_output::ToolOutputState;
use transcript_output::TRANSCRIPT_OUTPUT_HIGH_WATER_LINES;
use transcript_render::TranscriptRenderCache;
use user_input::PendingUserInput;
use user_input::UserInputAdvance;
use workspace::WorkspaceGitStatus;

mod dashboard_controls;
mod item_ingest;
mod key_routes;
#[cfg(test)]
mod snapshot_fixture;
mod transcript_lines;
mod turn_lifecycle;
use item_ingest::compact_multiline;
use item_ingest::diff_summary_from_changes;
use item_ingest::file_change_detail;
use item_ingest::format_user_inputs;
use key_routes::DashboardRouteStep;
use key_routes::approval_action_from_key;
use key_routes::dashboard_route_from_key;
use key_routes::dashboard_route_step_from_key;
use key_routes::is_composer_newline_key;
use key_routes::is_unmodified_action_key;
use key_routes::is_unmodified_key_event;
use key_routes::is_unmodified_key_press;

mod construction;

const MAX_TRANSCRIPT_LINES: usize = 400;
const TRANSCRIPT_PAGE_SCROLL_STEP: usize = 8;
const TRANSCRIPT_SELECTION_STEP: usize = 1;
const BACKEND_ACTION_POLL_INTERVAL: Duration = Duration::from_millis(25);

fn next_transcript_render_revision() -> u64 {
    static NEXT_REVISION: AtomicU64 = AtomicU64::new(1);
    NEXT_REVISION.fetch_add(1, Ordering::Relaxed)
}

fn next_local_output_item_id() -> String {
    static NEXT_ID: AtomicU64 = AtomicU64::new(1);
    let id = NEXT_ID.fetch_add(1, Ordering::Relaxed);
    format!("local-output:{id}")
}

#[derive(Debug)]
struct TranscriptLine {
    kind: TranscriptKind,
    text: String,
    full_text: Option<ToolOutputBuffer>,
    tool_status: Option<ToolBlockStatus>,
    item_id: Option<String>,
    rewind_anchor: Option<rewind::RewindAnchor>,
    tool_action: Option<tool_groups::ToolAction>,
    approvals: Vec<guardian_activity::ToolApproval>,
    tool_group_expanded: bool,
    render_revision: u64,
}

impl TranscriptLine {
    fn new(kind: TranscriptKind, text: impl Into<String>) -> Self {
        Self {
            kind,
            text: text.into(),
            full_text: None,
            tool_status: None,
            item_id: None,
            rewind_anchor: None,
            tool_action: None,
            approvals: Vec::new(),
            tool_group_expanded: false,
            render_revision: next_transcript_render_revision(),
        }
    }

    fn tool_status(mut self, status: ToolBlockStatus) -> Self {
        self.tool_status = Some(status);
        self.mark_render_changed();
        self
    }

    fn item_id(mut self, item_id: impl Into<String>) -> Self {
        self.item_id = Some(item_id.into());
        self
    }

    fn rewind_anchor(mut self, anchor: rewind::RewindAnchor) -> Self {
        self.rewind_anchor = Some(anchor);
        self
    }

    fn mark_render_changed(&mut self) {
        self.render_revision = next_transcript_render_revision();
    }
}

impl Clone for TranscriptLine {
    fn clone(&self) -> Self {
        Self {
            kind: self.kind,
            text: self.text.clone(),
            full_text: self.full_text.clone(),
            tool_status: self.tool_status,
            item_id: self.item_id.clone(),
            rewind_anchor: self.rewind_anchor.clone(),
            tool_action: self.tool_action.clone(),
            approvals: self.approvals.clone(),
            tool_group_expanded: self.tool_group_expanded,
            render_revision: next_transcript_render_revision(),
        }
    }
}

impl PartialEq for TranscriptLine {
    fn eq(&self, other: &Self) -> bool {
        self.kind == other.kind
            && self.text == other.text
            && self.approvals == other.approvals
            && self.full_text == other.full_text
            && self.tool_status == other.tool_status
            && self.item_id == other.item_id
            && self.rewind_anchor == other.rewind_anchor
    }
}

impl Eq for TranscriptLine {}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TranscriptKind {
    System,
    User,
    Assistant,
    Tool,
    Diff,
    Output,
    Separator,
    Error,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ToolBlockStatus {
    Running,
    Success,
    Fail,
    Interrupted,
    Unconfirmed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum LocalSlashCommandOutcome {
    Continue,
    Exit,
}
impl TranscriptKind {
    fn label(self) -> &'static str {
        match self {
            Self::System => "system",
            Self::User => "you",
            Self::Assistant => "codex",
            Self::Tool => "tool",
            Self::Diff => "edited",
            Self::Output => "output",
            Self::Separator => "",
            Self::Error => "error",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct ToolActivity {
    id: String,
    title: String,
    status: String,
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct DiffSummary {
    files: usize,
    additions: usize,
    removals: usize,
}

#[derive(Debug, Clone)]
pub(crate) struct ResumeCwdRuntime {
    pub(crate) launch_cwd: std::path::PathBuf,
    pub(crate) explicit_cwd: Option<std::path::PathBuf>,
    pub(crate) uses_remote_workspace_or_environment: bool,
    pub(crate) daemon_update_available: bool,
}

struct ShellState {
    graphics: RefCell<crate::equations::Graphics>,
    pets: pets::PetState,
    status_surfaces: status_surfaces::StatusSurfaces,
    warnings: diagnostic_commands::WarningHistory,
    background_sessions: HashMap<ThreadId, Box<ShellState>>,
    warm_session: Option<ThreadId>,
    model_catalog_changed: bool,
    unread_completion: bool,
    waiting_for_writer: bool,
    side_parent: Option<Box<ShellState>>,
    recap: recap::RecapState,
    automatic_recap: automatic_recap::AutomaticRecap,
    automatic_title: automatic_title::AutomaticTitle,
    ephemeral: bool,
    can_accept_direct_input: bool,
    daybreak_enabled: bool,
    model_provider_id: String,
    /// Settings of a bridged harness session; `None` for Codex sessions.
    bridged: Option<crate::harness::BridgedSession>,
    harness_switch: harness_picker::HarnessSwitch,
    /// Slash commands the bridged harness offers, shown in its sessions.
    harness_commands: Vec<slash_command_popup::HarnessCommand>,
    /// Claude Code background tasks of this session, running ones first.
    claude_tasks: Vec<azel_claude_bridge::BackgroundTask>,
    next_model_provider: Option<String>,
    next_provider_model: Option<String>,
    voice: voice::VoiceState,
    worktree_loader: Option<crate::managed_worktree::WorktreeConfigLoader>,
    pending_worktree: Option<managed_worktree::PendingWorktree>,
    thread_id: ThreadId,
    session_unavailable_reason: Option<&'static str>,
    thread_name: Option<String>,
    model: String,
    available_models: Vec<ModelPreset>,
    permission_modes: Vec<permission_modes::PermissionMode>,
    service_tier_features: codex_features::Features,
    cwd: String,
    approval_policy: codex_app_server_protocol::AskForApproval,
    approvals_reviewer: codex_protocol::config_types::ApprovalsReviewer,
    permission_profile: codex_protocol::models::PermissionProfile,
    active_permission_profile: Option<codex_protocol::models::ActivePermissionProfile>,
    runtime_workspace_roots: Vec<codex_utils_path_uri::LegacyAppPathString>,
    reasoning_effort: Option<codex_protocol::openai_models::ReasoningEffort>,
    service_tier: Option<String>,
    collaboration_mode: Option<Box<codex_protocol::config_types::CollaborationMode>>,
    personality: Option<codex_protocol::config_types::Personality>,
    input_hint: Option<String>,
    transcript: VecDeque<TranscriptLine>,
    transcript_scroll: usize,
    transcript_scroll_max: Cell<usize>,
    transcript_effective_scroll: Cell<Option<usize>>,
    transcript_viewport_anchor: RefCell<Option<transcript_render::TranscriptViewportAnchor>>,
    transcript_selection: Option<usize>,
    transcript_selection_needs_reveal: Cell<bool>,
    text_selection: TextSelectionState,
    transcript_render_cache: RefCell<TranscriptRenderCache>,
    terminal_clear_requested: Cell<bool>,
    projects: project_hub::ProjectHub,
    session_list: SessionListState,
    settings: SettingsState,
    mcp_inventory: McpInventorySummary,
    mcp_catalog: Option<ListMcpServerStatusResponse>,
    plugin_inventory: PluginInventorySummary,
    plugin_catalog: Option<PluginListResponse>,
    tui_theme: Option<String>,
    app_theme: TuiAppTheme,
    animations: bool,
    shimmer_enabled: bool,
    show_tooltips: bool,
    command_palette: Option<CommandPaletteState>,
    selector: Option<SelectorState<SelectorValue>>,
    pending_account_auth: Option<AccountAuthState>,
    codex_home: std::path::PathBuf,
    client_config_path: AbsolutePathBuf,
    resume_cwd_runtime: ResumeCwdRuntime,
    dashboard_route: DashboardRoute,
    dashboard_visible: bool,
    dashboard_resize: dashboard_resize::DashboardResizeState,
    dashboard_scroll: Cell<usize>,
    pointer_position: Option<ratatui::layout::Position>,
    agents_focused: bool,
    composer: ComposerState,
    composer_layout: RefCell<composer_layout::ComposerLayout>,
    slash_command_popup: SlashCommandPopupState,
    rewind: rewind::RewindState,
    workspace_command_runner: Option<WorkspaceCommandRunner>,
    pending_shell_command: Option<PendingShellCommand>,
    session_hydration: SessionHydrationState,
    goal_rate_limit_recovery: GoalRateLimitRecoveryState,
    exit_confirmation_pending: bool,
    keybindings: keybindings::ShellKeymap,
    transcript_find: Option<crate::text_input::EditableText>,
    pending_update_action: Option<crate::UpdateAction>,
    ide: ide::IdeState,
    recent_guardian_denials:
        std::collections::VecDeque<codex_protocol::approvals::GuardianAssessmentEvent>,
    clipboard_lease: Option<ClipboardLease>,
    last_finished_turn: Option<String>,
    active_turn_id: Option<String>,
    turn_started_at: Option<std::time::Instant>,
    compaction_item_id: Option<String>,
    output_rate: output_rate::OutputRate,
    turn_outputs: HashMap<String, i64>,
    pending_approval: Option<PendingApproval>,
    pending_session_delete: Option<PendingSessionDelete>,
    pending_elicitation: Option<PendingElicitation>,
    queued_interactive_requests: VecDeque<PendingInteractiveRequest>,
    pending_external_agent_import: Option<ExternalAgentImportState>,
    pending_mcp_management: Option<McpManagementState>,
    pending_plugin_management: Option<PluginManagementState>,
    pending_prompt_submission: Option<String>,
    pending_user_input: Option<PendingUserInput>,
    pending_vim_input: Option<vim_input::VimInputRequest>,
    safety_buffering: SafetyBufferingState,
    streaming_assistant: String,
    streaming_assistant_item_id: Option<String>,
    streaming_assistant_revision: u64,
    plan_explanation: Option<String>,
    plan_steps: Vec<TurnPlanStep>,
    active_goal: Option<ThreadGoal>,
    tool_activity: VecDeque<ToolActivity>,
    agent_activity: AgentActivityState,
    agent_log: Option<AgentLogState>,
    agent_panel: Option<agent_panel::AgentPanel>,
    tool_output: Option<ToolOutputState>,
    tool_review: Option<review_popup::ReviewPopup>,
    preview: Option<preview::Preview>,
    diff_store: DiffStore,
    diff_view: Option<DiffViewState>,
    agent_history_task: Option<AgentHistoryTask>,
    active_agent_thread_ids: HashSet<String>,
    deferred_unsubscribe_thread_ids: Vec<ThreadId>,
    subscription_cleanup_task: Option<JoinHandle<()>>,
    backend_actions: backend_actions::BackendActions,
    queue_state: DurableQueueState,
    subagent_activity: VecDeque<ToolActivity>,
    latest_diff: Option<DiffSummary>,
    workspace_git_status: Option<WorkspaceGitStatus>,
    workspace_status_refresh_due: bool,
    rate_limits: Vec<RateLimitSnapshot>,
    status: String,
    chrome_animation_frame: usize,
    /// Advances on the fast animation tick while the start logo's planet orbits.
    start_logo_frame: usize,
    token_usage: TokenUsage,
    context_token_usage: TokenUsage,
    model_context_window: Option<i64>,
    thread_usage: Option<ThreadUsage>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CompletedItemOrigin {
    Historical,
    UnconfirmedHistorical,
    Live,
}

struct ShellClientConfig {
    codex_home: std::path::PathBuf,
    config_path: AbsolutePathBuf,
    app_theme: TuiAppTheme,
    tui_theme: Option<String>,
    animations: bool,
    shimmer_enabled: bool,
    show_tooltips: bool,
}

#[doc(hidden)]
pub mod bench_support;

#[cfg(test)]
#[path = "app_shell_tests.rs"]
mod tests;
