use super::*;
use azel_antigravity::protocol::SessionModels;
use pretty_assertions::assert_eq;

/// The settings agy 1.5.26 offers in a new session, trimmed to three models.
pub(crate) fn setup() -> SessionSetup {
    let options: Vec<ConfigOption> = serde_json::from_value(serde_json::json!([
        {"id": "model", "name": "Model", "category": "model", "type": "select",
         "currentValue": "gemini-4-neon", "options": [
            {"value": "gemini-4-neon", "name": "Gemini 4 Neon"},
            {"value": "gemini-4-carbon", "name": "Gemini 4 Carbon"},
            {"value": "gemini-4-hydrogen", "name": "Gemini 4 Hydrogen"},
            {"value": "gemini-pro-orchestrator", "name": "Orchestrator (Carbon)"}]},
        {"id": "thought_level", "name": "Thinking Level", "type": "select", "currentValue": "high",
         "options": [{"value": "low", "name": "Low"}, {"value": "medium", "name": "Medium"},
                     {"value": "high", "name": "High"}, {"value": "xhigh", "name": "Extra"}]},
        {"id": "mode", "name": "Mode", "type": "select", "currentValue": "default", "options": [
            {"value": "default", "name": "Default", "description": "Ask before edits and commands, per your permission settings."},
            {"value": "accept-edits", "name": "Accept edits", "description": "Approve file edits in the workspace without asking."},
            {"value": "auto", "name": "Auto", "description": "Approve edits and safe commands; ask before irreversible actions."},
            {"value": "plan", "name": "Plan", "description": "Plan carefully before executing a task."}]}
    ]))
    .unwrap();
    let ids = [
        "gemini-4-neon-high",
        "gemini-4-neon-xhigh",
        "gemini-4-neon-medium",
        "gemini-4-neon-low",
        "gemini-4-carbon-medium",
        "gemini-4-carbon-high",
        "gemini-4-carbon-low",
        "gemini-4-hydrogen-high",
        "gemini-4-hydrogen-xhigh",
        "gemini-4-hydrogen-medium",
        "gemini-4-hydrogen-low",
        "gemini-pro-orchestrator-neon",
        "gemini-pro-orchestrator",
    ];
    let available: Vec<serde_json::Value> = ids
        .iter()
        .map(|id| serde_json::json!({"modelId": id, "name": id}))
        .collect();
    let models: SessionModels = serde_json::from_value(serde_json::json!({
        "currentModelId": "gemini-4-neon-high",
        "availableModels": available,
    }))
    .unwrap();
    SessionSetup {
        session_id: "catalog".to_string(),
        config_options: options,
        models: Some(models),
        current_mode: Some("default".to_string()),
        plan: Some("Example Plan".to_string()),
    }
}

fn level_ids(catalog: &AntigravityCatalog, model: &str) -> Vec<String> {
    catalog
        .model(model)
        .unwrap()
        .levels
        .iter()
        .map(|level| level.id.clone())
        .collect()
}

#[test]
fn offers_each_model_only_the_levels_antigravity_lists_for_it() {
    let catalog = AntigravityCatalog::from_setup("1.5.26", &setup());
    assert_eq!(
        level_ids(&catalog, "gemini-4-hydrogen"),
        ["low", "medium", "high", "xhigh"]
    );
    assert_eq!(
        level_ids(&catalog, "gemini-4-carbon"),
        ["low", "medium", "high"]
    );
    assert_eq!(
        level_ids(&catalog, "gemini-pro-orchestrator"),
        Vec::<String>::new()
    );
    assert!(catalog.offers_level("gemini-4-hydrogen", "medium"));
    assert!(!catalog.offers_level("gemini-4-carbon", "xhigh"));
    assert_eq!(
        catalog.model("gemini-4-hydrogen").unwrap().levels[3],
        CatalogChoice {
            id: "xhigh".to_string(),
            name: "Extra".to_string(),
            description: None,
        }
    );
}

#[test]
fn reads_the_defaults_and_modes() {
    let catalog = AntigravityCatalog::from_setup("1.5.26", &setup());
    assert_eq!(
        (
            catalog.default_model.as_deref(),
            catalog.default_level.as_deref(),
            catalog.default_mode.as_deref(),
            catalog.plan.as_deref(),
        ),
        (
            Some("gemini-4-neon"),
            Some("high"),
            Some("default"),
            Some("Example Plan")
        )
    );
    let modes: Vec<&str> = catalog.modes.iter().map(|mode| mode.id.as_str()).collect();
    assert_eq!(modes, ["default", "accept-edits", "auto", "plan"]);
}

#[test]
fn offers_every_level_when_the_model_list_is_missing() {
    let mut setup = setup();
    setup.models = None;
    let catalog = AntigravityCatalog::from_setup("1.5.26", &setup);
    assert_eq!(
        level_ids(&catalog, "gemini-pro-orchestrator"),
        ["low", "medium", "high", "xhigh"]
    );
}

/// The test setup with Antigravity's Claude models offered too, one of them
/// as the default, as when it was picked in `agy` itself.
fn setup_with_claude_default() -> SessionSetup {
    let mut setup = setup();
    let option = setup
        .config_options
        .iter_mut()
        .find(|option| option.id == MODEL_OPTION)
        .unwrap();
    *option = serde_json::from_value(serde_json::json!(
        {"id": "model", "name": "Model", "category": "model", "type": "select",
         "currentValue": "claude-opus-5-5", "options": [
            {"value": "gemini-4-neon", "name": "Gemini 4 Neon"},
            {"value": "gemini-pro-orchestrator-argon", "name": "Orchestrator (Argon)"},
            {"value": "claude-opus-5-5", "name": "Claude Opus 5.5"},
            {"value": "claude-sonnet-5-5", "name": "Claude Sonnet 5.5"}]}
    ))
    .unwrap();
    setup
}

#[test]
fn offers_only_gemini_models_and_orchestrators() {
    let catalog = AntigravityCatalog::from_setup("1.5.26", &setup_with_claude_default());
    let models: Vec<&str> = catalog
        .models
        .iter()
        .map(|model| model.id.as_str())
        .collect();
    assert_eq!(models, ["gemini-4-neon", "gemini-pro-orchestrator-argon"]);
    assert_eq!(catalog.default_model.as_deref(), Some("gemini-4-neon"));
    assert!(catalog.model("claude-opus-5-5").is_none());
}

#[test]
fn recognizes_gemini_models_by_their_ids() {
    let cases = [
        ("gemini-4-hydrogen", true),
        ("gemini-pro-orchestrator", true),
        ("Gemini-4-Neon", true),
        ("claude-sonnet-5-5", false),
        ("gpt-6-luna", false),
        ("gem", false),
        ("", false),
    ];
    assert_eq!(cases.map(|(id, _)| (id, is_gemini_model(id))), cases);
}
