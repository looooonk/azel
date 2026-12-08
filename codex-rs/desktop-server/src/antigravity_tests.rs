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

#[test]
fn desktop_choices_become_antigravity_settings() {
    let choices: Choices = serde_json::from_value(json!({
        "model": "gemini-4-hydrogen",
        "effort": "medium",
        "permissionMode": "acceptEdits",
        "fastMode": false,
    }))
    .unwrap();
    assert_eq!(
        choices.settings().unwrap(),
        AntigravitySettings {
            model: Some("gemini-4-hydrogen".to_string()),
            thought_level: Some("medium".to_string()),
            mode: Some("accept-edits".to_string()),
        }
    );
    let empty: Choices = serde_json::from_value(json!({"model": "", "effort": ""})).unwrap();
    assert_eq!(empty.settings().unwrap(), AntigravitySettings::default());
}

#[test]
fn full_access_is_refused_rather_than_downgraded() {
    let choices: Choices =
        serde_json::from_value(json!({"permissionMode": "bypassPermissions"})).unwrap();
    assert_eq!(
        choices.settings().unwrap_err().to_string(),
        "Antigravity has no bypassPermissions permission mode"
    );
}

#[test]
fn permission_modes_round_trip_between_desktop_and_antigravity_names() {
    for desktop in ["default", "plan", "acceptEdits", "auto"] {
        let antigravity = antigravity_mode(desktop).unwrap();
        assert_eq!(desktop_mode(antigravity), Some(desktop));
    }
    assert_eq!(desktop_mode("orchestrate"), None);
}

#[test]
fn models_list_each_with_the_thinking_levels_it_offers() {
    let catalog = AntigravityCatalog {
        version: "1.5.26".to_string(),
        models: vec![
            CatalogModel {
                id: "gemini-4-hydrogen".to_string(),
                name: "Gemini 4 Hydrogen".to_string(),
                description: Some("Fast".to_string()),
                levels: vec![choice("low", "Low"), choice("medium", "Medium")],
            },
            CatalogModel {
                id: "orchestrator".to_string(),
                name: "Orchestrator".to_string(),
                description: None,
                levels: Vec::new(),
            },
        ],
        default_model: Some("orchestrator".to_string()),
        default_level: Some("high".to_string()),
        ..AntigravityCatalog::default()
    };
    assert_eq!(
        picker_models(&catalog),
        vec![
            json!({
                "id": "gemini-4-hydrogen", "model": "gemini-4-hydrogen",
                "displayName": "Gemini 4 Hydrogen", "description": "Fast", "isDefault": false,
                "serviceTiers": [],
                "supportedReasoningEfforts": [
                    {"reasoningEffort": "low", "description": "Low"},
                    {"reasoningEffort": "medium", "description": "Medium"},
                ],
                "defaultReasoningEffort": "low",
            }),
            json!({
                "id": "orchestrator", "model": "orchestrator", "displayName": "Orchestrator",
                "description": "", "isDefault": true, "serviceTiers": [],
                "supportedReasoningEfforts": [], "defaultReasoningEffort": null,
            }),
        ]
    );
}
