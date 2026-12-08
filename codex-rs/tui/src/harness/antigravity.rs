//! Antigravity's models, thinking levels, and permission modes, in the
//! shapes the shell's pickers already use. Everything offered comes from the
//! installed Antigravity's own settings.

use super::HarnessPermissionMode;
use azel_antigravity_bridge::AntigravityCatalog;
use codex_protocol::openai_models::ModelPreset;
use codex_protocol::openai_models::ReasoningEffort;
use codex_protocol::openai_models::ReasoningEffortPreset;

/// What the model picker shows before Antigravity reports its models.
pub(crate) const ANTIGRAVITY_DEFAULT_MODEL: &str = "Antigravity";

/// Converts Antigravity's models into model-picker presets, in its order.
pub(crate) fn antigravity_model_presets(catalog: &AntigravityCatalog) -> Vec<ModelPreset> {
    catalog
        .models
        .iter()
        .map(|model| {
            let supported_reasoning_efforts: Vec<ReasoningEffortPreset> = model
                .levels
                .iter()
                .filter_map(|level| {
                    Some(ReasoningEffortPreset {
                        effort: antigravity_effort(&level.id)?,
                        description: level.description.clone().unwrap_or_default(),
                    })
                })
                .collect();
            let offered = |effort: &ReasoningEffort| {
                supported_reasoning_efforts
                    .iter()
                    .any(|preset| &preset.effort == effort)
            };
            let default_reasoning_effort = catalog
                .default_level
                .as_deref()
                .and_then(antigravity_effort)
                .filter(offered)
                .or_else(|| {
                    supported_reasoning_efforts
                        .first()
                        .map(|preset| preset.effort.clone())
                })
                .unwrap_or_default();
            ModelPreset {
                id: model.id.clone(),
                model: model.id.clone(),
                display_name: model.name.clone(),
                description: model.description.clone().unwrap_or_default(),
                model_specialty: None,
                default_reasoning_effort,
                supported_reasoning_efforts,
                supports_personality: false,
                additional_speed_tiers: Vec::new(),
                service_tiers: Vec::new(),
                default_service_tier: None,
                available_access_programs: None,
                is_default: catalog.default_model.as_deref() == Some(model.id.as_str()),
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

/// Maps an Antigravity thinking level onto Codex's effort scale.
pub(crate) fn antigravity_effort(level: &str) -> Option<ReasoningEffort> {
    match level {
        "low" => Some(ReasoningEffort::Low),
        "medium" => Some(ReasoningEffort::Medium),
        "high" => Some(ReasoningEffort::High),
        "xhigh" => Some(ReasoningEffort::XHigh),
        _ => None,
    }
}

/// The Antigravity thinking level for a Codex effort, when one exists.
pub(crate) fn antigravity_level(effort: &ReasoningEffort) -> Option<&'static str> {
    match effort {
        ReasoningEffort::None | ReasoningEffort::Minimal | ReasoningEffort::Low => Some("low"),
        ReasoningEffort::Medium => Some("medium"),
        ReasoningEffort::High => Some("high"),
        ReasoningEffort::XHigh => Some("xhigh"),
        ReasoningEffort::Max
        | ReasoningEffort::Persistent
        | ReasoningEffort::Ultra
        | ReasoningEffort::Custom(_) => None,
    }
}

/// The permission modes Antigravity offers, with its descriptions of them.
/// Without a catalog, the modes Antigravity 1.5 offers.
pub(crate) fn antigravity_permission_modes(
    catalog: Option<&AntigravityCatalog>,
) -> Vec<(HarnessPermissionMode, String)> {
    let Some(catalog) = catalog.filter(|catalog| !catalog.modes.is_empty()) else {
        return HarnessPermissionMode::ALL
            .into_iter()
            .filter(|mode| mode.antigravity_id().is_some())
            .map(|mode| (mode, mode.antigravity_description().to_string()))
            .collect();
    };
    HarnessPermissionMode::ALL
        .into_iter()
        .filter_map(|mode| {
            let id = mode.antigravity_id()?;
            let offered = catalog.modes.iter().find(|choice| choice.id == id)?;
            let description = offered
                .description
                .clone()
                .unwrap_or_else(|| mode.antigravity_description().to_string());
            Some((mode, description))
        })
        .collect()
}

#[cfg(test)]
#[path = "antigravity_tests.rs"]
mod tests;
