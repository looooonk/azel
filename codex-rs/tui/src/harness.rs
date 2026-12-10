//! Which agent harness runs a session, and the settings Azel tracks for
//! sessions that run on a harness it bridges: Claude Code or Antigravity.
//!
//! A session's harness is fixed once its first message is sent. Codex
//! sessions keep Codex's permission and model settings; bridged sessions
//! carry a [`BridgedSession`] instead.

mod antigravity;

pub(crate) use antigravity::ANTIGRAVITY_DEFAULT_MODEL;
pub(crate) use antigravity::antigravity_effort;
pub(crate) use antigravity::antigravity_level;
pub(crate) use antigravity::antigravity_model_presets;
pub(crate) use antigravity::antigravity_permission_modes;

use azel_antigravity_bridge::ANTIGRAVITY_PROVIDER_ID;
use azel_claude_bridge::CLAUDE_PROVIDER_ID;
use azel_claude_bridge::ClaudeCatalog;
use azel_claude_bridge::PermissionMode;
use azel_claude_bridge::ULTRACODE_EFFORT;
use codex_protocol::openai_models::ModelPreset;
use codex_protocol::openai_models::ModelServiceTier;
use codex_protocol::openai_models::ReasoningEffort;
use codex_protocol::openai_models::ReasoningEffortPreset;
use std::cmp::Reverse;

/// The agent harness behind a session.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Hash)]
pub(crate) enum Harness {
    #[default]
    Codex,
    ClaudeCode,
    Antigravity,
}

impl Harness {
    pub(crate) const ALL: [Self; 3] = [Self::Codex, Self::ClaudeCode, Self::Antigravity];

    /// The harness a thread's model provider belongs to.
    pub(crate) fn of_provider(provider: &str) -> Self {
        match provider {
            CLAUDE_PROVIDER_ID => Self::ClaudeCode,
            ANTIGRAVITY_PROVIDER_ID => Self::Antigravity,
            _ => Self::Codex,
        }
    }

    /// The model provider ID that starts a session on this harness, or
    /// `None` for Codex's configured provider.
    pub(crate) fn provider_id(self) -> Option<&'static str> {
        match self {
            Self::Codex => None,
            Self::ClaudeCode => Some(CLAUDE_PROVIDER_ID),
            Self::Antigravity => Some(ANTIGRAVITY_PROVIDER_ID),
        }
    }

    pub(crate) fn label(self) -> &'static str {
        match self {
            Self::Codex => "Codex",
            Self::ClaudeCode => "Claude Code",
            Self::Antigravity => "Antigravity",
        }
    }

    pub(crate) fn icon(self) -> &'static str {
        match self {
            Self::Codex => "◆",
            Self::ClaudeCode => "✳",
            Self::Antigravity => "▲",
        }
    }

    pub(crate) fn description(self) -> &'static str {
        match self {
            Self::Codex => "OpenAI models through the Codex harness and your OpenAI subscription.",
            Self::ClaudeCode => {
                "Anthropic models through the installed Claude Code and your Claude subscription."
            }
            Self::Antigravity => {
                "Google models through the installed Antigravity CLI and your Google account."
            }
        }
    }
}

/// How a bridged session decides which tool calls need approval. Claude
/// Code offers every mode; Antigravity offers all but full access.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(crate) enum HarnessPermissionMode {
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

impl HarnessPermissionMode {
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

    /// The per-session modes advertised by Antigravity's ACP picker.
    pub(crate) fn antigravity_id(self) -> Option<&'static str> {
        match self {
            Self::Plan => Some("plan"),
            Self::Ask => Some("default"),
            Self::AcceptEdits => Some("accept-edits"),
            Self::Auto => Some("auto"),
            Self::Bypass => None,
        }
    }

    pub(crate) fn from_antigravity(id: &str) -> Option<Self> {
        // The desktop app can reopen this conversation with Antigravity's launch flag.
        if id == azel_antigravity_bridge::AntigravitySettings::FULL_ACCESS {
            return Some(Self::Bypass);
        }
        Self::ALL
            .into_iter()
            .find(|mode| mode.antigravity_id() == Some(id))
    }

    /// How Antigravity describes the mode, for when it has not said.
    pub(crate) fn antigravity_description(self) -> &'static str {
        match self {
            Self::Plan => "Plan carefully before executing a task.",
            Self::Ask => "Ask before edits and commands, per your Antigravity permission settings.",
            Self::AcceptEdits => "Approve file edits in the workspace without asking.",
            Self::Auto => "Approve edits and safe commands; ask before irreversible actions.",
            Self::Bypass => "",
        }
    }
}

/// Settings a session on a bridged harness carries in place of Codex's
/// permission profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct BridgedSession {
    pub(crate) permission_mode: HarnessPermissionMode,
}

/// The service tier ID that turns on Claude Code's fast mode.
pub(crate) const CLAUDE_FAST_TIER: &str = "fast";

/// The model Claude Code recommends when the user has not picked one. The
/// picker lists the model it selects instead.
pub(crate) const CLAUDE_DEFAULT_MODEL: &str = "default";

/// Claude model families, strongest first.
const CLAUDE_FAMILIES: [&str; 5] = ["Mythos", "Fable", "Opus", "Sonnet", "Haiku"];

/// Converts Claude Code's model catalog into model-picker presets, newest
/// release first and the strongest family first within a release.
pub(crate) fn claude_model_presets(catalog: &ClaudeCatalog) -> Vec<ModelPreset> {
    // Claude Code lists ultracode under `/effort` only where the installation
    // and account allow it; it needs a model with xhigh effort.
    let ultracode = catalog.commands.iter().any(|command| {
        command.name == "effort"
            && command
                .argument_hint
                .as_deref()
                .is_some_and(|hint| hint.contains(ULTRACODE_EFFORT))
    });
    let mut presets: Vec<ModelPreset> = catalog
        .models
        .iter()
        .map(|model| {
            let mut levels: Vec<&str> = model
                .supported_effort_levels
                .iter()
                .map(String::as_str)
                .collect();
            if ultracode && levels.contains(&"xhigh") {
                levels.push(ULTRACODE_EFFORT);
            }
            let supported_reasoning_efforts = levels
                .into_iter()
                .filter_map(claude_effort)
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
                Some((picked, _)) if model.value == CLAUDE_DEFAULT_MODEL => picked.to_string(),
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
                show_in_picker: model.value != CLAUDE_DEFAULT_MODEL,
                multi_agent_version: None,
                availability_nux: None,
                supported_in_api: true,
                input_modalities: codex_protocol::openai_models::default_input_modalities(),
            }
        })
        .collect();
    presets.sort_by_cached_key(|preset| {
        let mut words = preset.display_name.split_whitespace();
        let family = words.next().unwrap_or_default();
        let release = words.last().and_then(|version| {
            version
                .split('.')
                .map(str::parse::<u32>)
                .collect::<Result<Vec<_>, _>>()
                .ok()
        });
        let strength = CLAUDE_FAMILIES
            .iter()
            .position(|name| *name == family)
            .unwrap_or(CLAUDE_FAMILIES.len());
        (Reverse(release), strength)
    });
    presets
}

/// Maps a Claude Code effort level onto Codex's effort scale.
pub(crate) fn claude_effort(level: &str) -> Option<ReasoningEffort> {
    match level {
        "low" => Some(ReasoningEffort::Low),
        "medium" => Some(ReasoningEffort::Medium),
        "high" => Some(ReasoningEffort::High),
        "xhigh" => Some(ReasoningEffort::XHigh),
        "max" => Some(ReasoningEffort::Max),
        ULTRACODE_EFFORT => Some(ReasoningEffort::Ultra),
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
        ReasoningEffort::Max | ReasoningEffort::Persistent => Some("max"),
        // Claude Code's ultracode sits where Codex shows Ultra.
        ReasoningEffort::Ultra => Some(ULTRACODE_EFFORT),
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
        ReasoningEffort::Ultra => "Extended reasoning, with multi-agent workflows on every task.",
        _ => "",
    }
}

#[cfg(test)]
#[path = "harness_tests.rs"]
mod tests;
