use super::*;
use pretty_assertions::assert_eq;

fn catalog() -> ClaudeCatalog {
    catalog_of(
        serde_json::json!([
            {"value": "default", "displayName": "Default (recommended)", "description": "Opus 5.5 · Best for everyday, complex tasks",
             "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"], "supportsFastMode": true},
            {"value": "claude-haiku-4-5-20251001", "displayName": "Haiku 4.5", "description": "Fastest for quick answers"},
        ]),
        serde_json::json!([]),
    )
}

fn catalog_of(models: serde_json::Value, commands: serde_json::Value) -> ClaudeCatalog {
    ClaudeCatalog {
        version: None,
        models: serde_json::from_value(models).expect("models"),
        commands: serde_json::from_value(commands).expect("commands"),
        agents: Vec::new(),
        permission_mode: None,
    }
}

fn efforts(preset: &ModelPreset) -> Vec<ReasoningEffort> {
    preset
        .supported_reasoning_efforts
        .iter()
        .map(|effort| effort.effort.clone())
        .collect()
}

#[test]
fn claude_models_become_picker_presets() {
    let presets = claude_model_presets(&catalog());
    let summary: Vec<_> = presets
        .iter()
        .map(|preset| {
            (
                preset.model.as_str(),
                preset.display_name.as_str(),
                (preset.is_default, preset.show_in_picker),
                preset.default_reasoning_effort.clone(),
                efforts(preset),
                preset
                    .service_tiers
                    .iter()
                    .map(|tier| tier.id.as_str())
                    .collect::<Vec<_>>(),
            )
        })
        .collect();
    assert_eq!(
        summary,
        vec![
            (
                "default",
                "Opus 5.5",
                (true, false),
                ReasoningEffort::High,
                vec![
                    ReasoningEffort::Low,
                    ReasoningEffort::Medium,
                    ReasoningEffort::High,
                    ReasoningEffort::XHigh,
                    ReasoningEffort::Max,
                ],
                vec![CLAUDE_FAST_TIER],
            ),
            (
                "claude-haiku-4-5-20251001",
                "Haiku 4.5",
                (false, true),
                ReasoningEffort::default(),
                Vec::new(),
                Vec::new(),
            ),
        ]
    );
}

#[test]
fn the_picker_lists_newest_releases_first_then_the_strongest_family() {
    let names = [
        "Haiku 4.5",
        "Fable 5.2",
        "Opus 5.5",
        "Sonnet 5",
        "Mythos 5.2",
        "Opus 5",
        "Haiku 5.5",
        "Fable 5.1",
        "Sonnet 5.5",
        "Fable 5",
    ];
    let models: Vec<_> = names
        .iter()
        .map(|name| serde_json::json!({"value": name, "displayName": name}))
        .collect();
    let presets = claude_model_presets(&catalog_of(models.into(), serde_json::json!([])));

    assert_eq!(
        presets
            .iter()
            .map(|preset| preset.display_name.as_str())
            .collect::<Vec<_>>(),
        vec![
            "Opus 5.5",
            "Sonnet 5.5",
            "Haiku 5.5",
            "Mythos 5.2",
            "Fable 5.2",
            "Fable 5.1",
            "Fable 5",
            "Opus 5",
            "Sonnet 5",
            "Haiku 4.5",
        ]
    );
}

#[test]
fn ultracode_follows_max_on_xhigh_models_when_claude_code_offers_it() {
    let models = serde_json::json!([
        {"value": "opus", "displayName": "Opus 5.5", "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"]},
        {"value": "claude-opus-4-6", "displayName": "Opus 4.6", "supportedEffortLevels": ["low", "medium", "high", "max"]},
    ]);
    let effort = |hint: &str| serde_json::json!([{"name": "effort", "argumentHint": hint}]);
    let offered = claude_model_presets(&catalog_of(
        models.clone(),
        effort("<low|medium|high|xhigh|max|auto|ultracode [on|off]>"),
    ));
    let withheld = claude_model_presets(&catalog_of(
        models,
        effort("<low|medium|high|xhigh|max|auto>"),
    ));

    assert_eq!(
        [
            offered.iter().map(efforts).collect::<Vec<_>>(),
            withheld.iter().map(efforts).collect()
        ],
        [
            vec![
                vec![
                    ReasoningEffort::Low,
                    ReasoningEffort::Medium,
                    ReasoningEffort::High,
                    ReasoningEffort::XHigh,
                    ReasoningEffort::Max,
                    ReasoningEffort::Ultra,
                ],
                vec![
                    ReasoningEffort::Low,
                    ReasoningEffort::Medium,
                    ReasoningEffort::High,
                    ReasoningEffort::Max,
                ],
            ],
            vec![
                vec![
                    ReasoningEffort::Low,
                    ReasoningEffort::Medium,
                    ReasoningEffort::High,
                    ReasoningEffort::XHigh,
                    ReasoningEffort::Max,
                ],
                vec![
                    ReasoningEffort::Low,
                    ReasoningEffort::Medium,
                    ReasoningEffort::High,
                    ReasoningEffort::Max,
                ],
            ],
        ]
    );
}

#[test]
fn effort_levels_round_trip() {
    for level in ["low", "medium", "high", "xhigh", "max", "ultracode"] {
        let effort = claude_effort(level).expect("a known level");
        assert_eq!(claude_effort_level(&effort), Some(level));
    }
}

#[test]
fn permission_modes_round_trip_through_claude_code_names() {
    for mode in HarnessPermissionMode::ALL {
        assert_eq!(HarnessPermissionMode::from_id(mode.id()), Some(mode));
        assert_eq!(HarnessPermissionMode::from_claude(&mode.to_claude()), mode);
    }
}

#[test]
fn threads_name_their_harness_by_provider() {
    assert_eq!(
        [
            Harness::of_provider("claude-code"),
            Harness::of_provider("openai")
        ],
        [Harness::ClaudeCode, Harness::Codex]
    );
}
