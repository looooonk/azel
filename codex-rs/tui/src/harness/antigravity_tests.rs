use super::*;
use azel_antigravity_bridge::CatalogChoice;
use azel_antigravity_bridge::CatalogModel;
use pretty_assertions::assert_eq;

fn choice(id: &str, name: &str) -> CatalogChoice {
    CatalogChoice {
        id: id.to_string(),
        name: name.to_string(),
        description: None,
    }
}

fn catalog() -> AntigravityCatalog {
    let levels = vec![
        choice("low", "Low"),
        choice("medium", "Medium"),
        choice("high", "High"),
        choice("xhigh", "Extra"),
    ];
    AntigravityCatalog {
        version: "1.5.26".to_string(),
        models: vec![
            CatalogModel {
                id: "gemini-4-hydrogen".to_string(),
                name: "Gemini 4 Hydrogen".to_string(),
                description: None,
                levels: levels.clone(),
            },
            CatalogModel {
                id: "gemini-4-carbon".to_string(),
                name: "Gemini 4 Carbon".to_string(),
                description: None,
                levels: levels[..3].to_vec(),
            },
            CatalogModel {
                id: "gemini-pro-orchestrator".to_string(),
                name: "Orchestrator (Carbon)".to_string(),
                description: None,
                levels: Vec::new(),
            },
        ],
        modes: vec![
            CatalogChoice {
                description: Some("Ask first.".to_string()),
                ..choice("default", "Default")
            },
            choice("plan", "Plan"),
        ],
        default_model: Some("gemini-4-hydrogen".to_string()),
        default_level: Some("high".to_string()),
        default_mode: Some("default".to_string()),
        plan: None,
        commands: Vec::new(),
    }
}

#[test]
fn offers_each_model_with_the_levels_antigravity_lists() {
    let presets = antigravity_model_presets(&catalog());
    let summary: Vec<(String, Vec<ReasoningEffort>, ReasoningEffort, bool)> = presets
        .iter()
        .map(|preset| {
            (
                preset.display_name.clone(),
                preset
                    .supported_reasoning_efforts
                    .iter()
                    .map(|effort| effort.effort.clone())
                    .collect(),
                preset.default_reasoning_effort.clone(),
                preset.is_default,
            )
        })
        .collect();
    assert_eq!(
        summary,
        [
            (
                "Gemini 4 Hydrogen".to_string(),
                vec![
                    ReasoningEffort::Low,
                    ReasoningEffort::Medium,
                    ReasoningEffort::High,
                    ReasoningEffort::XHigh
                ],
                ReasoningEffort::High,
                true
            ),
            (
                "Gemini 4 Carbon".to_string(),
                vec![
                    ReasoningEffort::Low,
                    ReasoningEffort::Medium,
                    ReasoningEffort::High
                ],
                ReasoningEffort::High,
                false
            ),
            (
                "Orchestrator (Carbon)".to_string(),
                Vec::new(),
                ReasoningEffort::default(),
                false
            ),
        ]
    );
}

#[test]
fn maps_efforts_both_ways() {
    for level in ["low", "medium", "high", "xhigh"] {
        assert_eq!(
            antigravity_effort(level)
                .as_ref()
                .and_then(antigravity_level),
            Some(level)
        );
    }
    assert_eq!(antigravity_level(&ReasoningEffort::Max), None);
}

#[test]
fn recognizes_full_access_on_a_conversation_reopened_from_the_desktop_app() {
    assert_eq!(
        HarnessPermissionMode::from_antigravity(
            azel_antigravity_bridge::AntigravitySettings::FULL_ACCESS
        ),
        Some(HarnessPermissionMode::Bypass)
    );
}

#[test]
fn offers_only_the_permission_modes_antigravity_lists() {
    assert_eq!(
        antigravity_permission_modes(Some(&catalog())),
        [
            (
                HarnessPermissionMode::Plan,
                "Plan carefully before executing a task.".to_string()
            ),
            (HarnessPermissionMode::Ask, "Ask first.".to_string()),
        ]
    );
    let fallback: Vec<HarnessPermissionMode> = antigravity_permission_modes(None)
        .into_iter()
        .map(|(mode, _)| mode)
        .collect();
    assert_eq!(
        fallback,
        [
            HarnessPermissionMode::Plan,
            HarnessPermissionMode::Ask,
            HarnessPermissionMode::AcceptEdits,
            HarnessPermissionMode::Auto,
        ]
    );
}
