use super::*;
use pretty_assertions::assert_eq;

fn catalog() -> ClaudeCatalog {
    serde_json::from_value::<Vec<azel_claude_bridge::ModelInfo>>(serde_json::json!([
        {"value": "default", "displayName": "Default (recommended)", "description": "Opus 5.5 · Best for everyday, complex tasks",
         "supportsEffort": true, "supportedEffortLevels": ["low", "medium", "high", "xhigh", "max"], "supportsFastMode": true},
        {"value": "claude-haiku-4-5-20251001", "displayName": "Haiku 4.5", "description": "Fastest for quick answers"},
    ]))
    .map(|models| ClaudeCatalog {
        version: None,
        models,
        commands: Vec::new(),
        agents: Vec::new(),
        permission_mode: None,
    })
    .expect("a catalog")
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
                preset.is_default,
                preset.default_reasoning_effort.clone(),
                preset
                    .supported_reasoning_efforts
                    .iter()
                    .map(|effort| effort.effort.clone())
                    .collect::<Vec<_>>(),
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
                "Default · Opus 5.5",
                true,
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
                false,
                ReasoningEffort::default(),
                Vec::new(),
                Vec::new(),
            ),
        ]
    );
}

#[test]
fn effort_levels_round_trip() {
    for level in ["low", "medium", "high", "xhigh", "max"] {
        let effort = claude_effort(level).expect("a known level");
        assert_eq!(claude_effort_level(&effort), Some(level));
    }
}

#[test]
fn permission_modes_round_trip_through_claude_code_names() {
    for mode in ClaudePermissionMode::ALL {
        assert_eq!(ClaudePermissionMode::from_id(mode.id()), Some(mode));
        assert_eq!(ClaudePermissionMode::from_claude(&mode.to_claude()), mode);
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
