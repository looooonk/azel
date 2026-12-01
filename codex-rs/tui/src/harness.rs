//! Which agent harness runs a session, and the Claude Code settings Azel
//! tracks for sessions that run on it.
//!
//! A session's harness is fixed once its first message is sent. Codex
//! sessions keep Codex's permission and model settings; Claude Code sessions
//! carry a [`ClaudeSessionSettings`] instead.

use azel_claude_bridge::CLAUDE_PROVIDER_ID;
use azel_claude_bridge::ClaudeCatalog;
use azel_claude_bridge::PermissionMode;
use codex_protocol::openai_models::ModelPreset;
use codex_protocol::openai_models::ModelServiceTier;
use codex_protocol::openai_models::ReasoningEffort;
use codex_protocol::openai_models::ReasoningEffortPreset;

/// The agent harness behind a session.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
pub(crate) enum Harness {
    #[default]
    Codex,
    ClaudeCode,
}

impl Harness {
    pub(crate) const ALL: [Self; 2] = [Self::Codex, Self::ClaudeCode];

    /// The harness a thread's model provider belongs to.
    pub(crate) fn of_provider(provider: &str) -> Self {
        if provider == CLAUDE_PROVIDER_ID {
            Self::ClaudeCode
        } else {
            Self::Codex
        }
    }

    pub(crate) fn label(self) -> &'static str {
        match self {
            Self::Codex => "Codex",
            Self::ClaudeCode => "Claude Code",
        }
    }

    /// The name the composer toolbar shows, where space is tight.
    pub(crate) fn short_label(self) -> &'static str {
        match self {
            Self::Codex => "Codex",
            Self::ClaudeCode => "Claude",
        }
    }

    /// A short mark used in dense lists such as the Sessions dashboard.
    pub(crate) fn badge(self) -> &'static str {
        match self {
            Self::Codex => "CX",
            Self::ClaudeCode => "CC",
        }
    }

    pub(crate) fn icon(self) -> &'static str {
        match self {
            Self::Codex => "◆",
            Self::ClaudeCode => "✳",
        }
    }

    pub(crate) fn description(self) -> &'static str {
        match self {
            Self::Codex => "OpenAI models through the Codex harness and your OpenAI subscription.",
            Self::ClaudeCode => {
                "Anthropic models through the installed Claude Code and your Claude subscription."
            }
        }
    }
}

/// How a Claude Code session decides which tool calls need approval.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum ClaudePermissionMode {
    /// Plan mode: Claude Code researches and proposes a plan without editing.
    Plan,
    /// Ask before edits and commands.
    Ask,
    /// Apply file edits without asking; ask before commands.
    AcceptEdits,
    /// Claude Code's classifier approves safe actions.
    Auto,
    /// Skip every permission check.
    Bypass,
}

impl ClaudePermissionMode {
    pub(crate) const ALL: [Self; 5] = [
        Self::Plan,
        Self::Ask,
        Self::AcceptEdits,
        Self::Auto,
        Self::Bypass,
    ];

    pub(crate) fn caption(self) -> &'static str {
        match self {
            Self::Plan => "◈ Plan only",
            Self::Ask => "ⓘ Ask for approval",
            Self::AcceptEdits => "✎ Accept edits",
            Self::Auto => "⛨ Approve for me",
            Self::Bypass => "⚠ Full access",
        }
    }

    pub(crate) fn description(self) -> &'static str {
        match self {
            Self::Plan => "Read and plan without changing files; approve the plan to start.",
            Self::Ask => "Ask before editing files or running commands.",
            Self::AcceptEdits => "Edit files without asking; ask before running commands.",
            Self::Auto => "Claude Code approves routine actions and asks about risky ones.",
            Self::Bypass => "Run every tool without asking. Use only in a sandbox.",
        }
    }

    pub(crate) fn is_dangerous(self) -> bool {
        self == Self::Bypass
    }

    pub(crate) fn to_claude(self) -> PermissionMode {
        match self {
            Self::Plan => PermissionMode::Plan,
            Self::Ask => PermissionMode::Default,
            Self::AcceptEdits => PermissionMode::AcceptEdits,
            Self::Auto => PermissionMode::Auto,
            Self::Bypass => PermissionMode::BypassPermissions,
        }
    }

    pub(crate) fn from_claude(mode: &PermissionMode) -> Self {
        match mode {
            PermissionMode::Plan => Self::Plan,
            PermissionMode::AcceptEdits => Self::AcceptEdits,
            PermissionMode::Auto => Self::Auto,
            PermissionMode::BypassPermissions => Self::Bypass,
            PermissionMode::Default | PermissionMode::DontAsk | PermissionMode::Other(_) => {
                Self::Ask
            }
        }
    }

    /// The stored name, matching Claude Code's own mode names.
    pub(crate) fn id(self) -> &'static str {
        match self {
            Self::Plan => "plan",
            Self::Ask => "default",
            Self::AcceptEdits => "acceptEdits",
            Self::Auto => "auto",
            Self::Bypass => "bypassPermissions",
        }
    }

    pub(crate) fn from_id(id: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|mode| mode.id() == id)
    }
}

/// Settings a Claude Code session carries in place of Codex's permission
/// profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct ClaudeSessionSettings {
    pub(crate) permission_mode: ClaudePermissionMode,
}

/// The service tier ID that turns on Claude Code's fast mode.
pub(crate) const CLAUDE_FAST_TIER: &str = "fast";

/// The model Claude Code recommends when the user has not picked one.
pub(crate) const CLAUDE_DEFAULT_MODEL: &str = "default";

/// Converts Claude Code's model catalog into model-picker presets.
pub(crate) fn claude_model_presets(catalog: &ClaudeCatalog) -> Vec<ModelPreset> {
    catalog
        .models
        .iter()
        .map(|model| {
            let supported_reasoning_efforts = model
                .supported_effort_levels
                .iter()
                .filter_map(|level| claude_effort(level))
                .map(|effort| ReasoningEffortPreset {
                    description: claude_effort_description(&effort).to_string(),
                    effort,
                })
                .collect::<Vec<_>>();
            let default_reasoning_effort = supported_reasoning_efforts
                .iter()
                .map(|preset| preset.effort.clone())
                .find(|effort| *effort == ReasoningEffort::High)
                .or_else(|| {
                    supported_reasoning_efforts
                        .first()
                        .map(|preset| preset.effort.clone())
                })
                .unwrap_or_default();
            let service_tiers = if model.supports_fast_mode {
                vec![ModelServiceTier {
                    id: CLAUDE_FAST_TIER.to_string(),
                    name: "Fast".to_string(),
                    description: "Claude Code's fast mode: faster output at a higher usage cost."
                        .to_string(),
                }]
            } else {
                Vec::new()
            };
            let description = match &model.resolved_model {
                Some(resolved) if resolved != &model.value && model.description.is_empty() => {
                    resolved.clone()
                }
                _ => model.description.clone(),
            };
            // Claude Code names its default "Default (recommended)"; name the model it picks.
            let display_name = match model.description.split_once(" · ") {
                Some((picked, _)) if model.value == CLAUDE_DEFAULT_MODEL => {
                    format!("Default · {picked}")
                }
                _ => model.display_name.clone(),
            };
            ModelPreset {
                id: model.value.clone(),
                model: model.value.clone(),
                display_name,
                description,
                model_specialty: None,
                default_reasoning_effort,
                supported_reasoning_efforts,
                supports_personality: false,
                additional_speed_tiers: Vec::new(),
                service_tiers,
                default_service_tier: None,
                available_access_programs: None,
                is_default: model.value == CLAUDE_DEFAULT_MODEL,
                upgrade: None,
                show_in_picker: true,
                multi_agent_version: None,
                availability_nux: None,
                supported_in_api: true,
                input_modalities: codex_protocol::openai_models::default_input_modalities(),
            }
        })
        .collect()
}

/// Maps a Claude Code effort level onto Codex's effort scale.
pub(crate) fn claude_effort(level: &str) -> Option<ReasoningEffort> {
    match level {
        "low" => Some(ReasoningEffort::Low),
        "medium" => Some(ReasoningEffort::Medium),
        "high" => Some(ReasoningEffort::High),
        "xhigh" => Some(ReasoningEffort::XHigh),
        "max" => Some(ReasoningEffort::Max),
        _ => None,
    }
}

/// The Claude Code effort level for a Codex effort, when one exists.
pub(crate) fn claude_effort_level(effort: &ReasoningEffort) -> Option<&'static str> {
    match effort {
        ReasoningEffort::Low => Some("low"),
        ReasoningEffort::Medium => Some("medium"),
        ReasoningEffort::High => Some("high"),
        ReasoningEffort::XHigh => Some("xhigh"),
        ReasoningEffort::Max | ReasoningEffort::Ultra | ReasoningEffort::Persistent => Some("max"),
        ReasoningEffort::None | ReasoningEffort::Minimal => Some("low"),
        ReasoningEffort::Custom(_) => None,
    }
}

fn claude_effort_description(effort: &ReasoningEffort) -> &'static str {
    match effort {
        ReasoningEffort::Low => "Quick answers with light reasoning.",
        ReasoningEffort::Medium => "Balanced speed and depth.",
        ReasoningEffort::High => "Thorough reasoning for most work.",
        ReasoningEffort::XHigh => "Extended reasoning for hard problems.",
        ReasoningEffort::Max => "The deepest reasoning Claude Code offers.",
        _ => "",
    }
}

#[cfg(test)]
#[path = "harness_tests.rs"]
mod tests;
