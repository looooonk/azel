//! The models, thinking levels, and permission modes the installed
//! Antigravity offers, read from the config options of a session.
//!
//! Azel offers only Antigravity's Gemini models, orchestrators included, so
//! every model it runs draws on the one quota it shows: the Gemini models'.
//! Antigravity's Claude and GPT models are left out.

use azel_antigravity::SessionSetup;
use azel_antigravity::protocol::AvailableCommand;
use azel_antigravity::protocol::ConfigChoice;
use azel_antigravity::protocol::ConfigOption;
use azel_antigravity::protocol::MODE_OPTION;
use azel_antigravity::protocol::MODEL_OPTION;
use azel_antigravity::protocol::THOUGHT_LEVEL_OPTION;
use azel_antigravity::protocol::config_option;

/// Whether Azel offers a model: one of Antigravity's Gemini models, such as
/// `gemini-4-hydrogen`, or orchestrators, such as `gemini-pro-orchestrator`.
pub(crate) fn is_gemini_model(id: &str) -> bool {
    id.get(..GEMINI_PREFIX.len())
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case(GEMINI_PREFIX))
}

/// How the IDs of Antigravity's Gemini models and orchestrators begin.
const GEMINI_PREFIX: &str = "gemini";

/// A value the user can pick, as Antigravity names and describes it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CatalogChoice {
    pub id: String,
    pub name: String,
    pub description: Option<String>,
}

impl From<&ConfigChoice> for CatalogChoice {
    fn from(choice: &ConfigChoice) -> Self {
        Self {
            id: choice.value.clone(),
            name: choice.name.clone(),
            description: choice.description.clone(),
        }
    }
}

/// A model and the thinking levels it offers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CatalogModel {
    pub id: String,
    pub name: String,
    pub description: Option<String>,
    /// Empty for a model without thinking levels, such as an orchestrator.
    pub levels: Vec<CatalogChoice>,
}

/// What the installed Antigravity offers this account.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct AntigravityCatalog {
    /// The `agy` release.
    pub version: String,
    pub models: Vec<CatalogModel>,
    pub modes: Vec<CatalogChoice>,
    /// The model, thinking level, and mode a new conversation starts with.
    pub default_model: Option<String>,
    pub default_level: Option<String>,
    pub default_mode: Option<String>,
    /// The account's plan, such as "Google AI Pro", when Antigravity says.
    pub plan: Option<String>,
    /// The slash commands Antigravity lists.
    pub commands: Vec<AvailableCommand>,
}

impl AntigravityCatalog {
    /// Reads the catalog from a fresh session's settings.
    pub(crate) fn from_setup(version: &str, setup: &SessionSetup) -> Self {
        let options = &setup.config_options;
        let current = |id: &str| {
            config_option(options, id)
                .and_then(ConfigOption::current)
                .map(str::to_string)
        };
        let levels: Vec<CatalogChoice> = config_option(options, THOUGHT_LEVEL_OPTION)
            .map(|option| option.options.iter().map(CatalogChoice::from).collect())
            .unwrap_or_default();
        // The unstable model list names each model and level pair, such as
        // `gemini-4-hydrogen-medium`, which shows the levels of each model.
        let pairs: Vec<&str> = setup
            .models
            .as_ref()
            .map(|models| {
                models
                    .available_models
                    .iter()
                    .map(|info| info.model_id.as_str())
                    .collect()
            })
            .unwrap_or_default();
        let models: Vec<CatalogModel> = config_option(options, MODEL_OPTION)
            .map(|option| {
                option
                    .options
                    .iter()
                    .filter(|choice| is_gemini_model(&choice.value))
                    .map(|choice| CatalogModel {
                        id: choice.value.clone(),
                        name: choice.name.clone(),
                        description: choice.description.clone(),
                        levels: if pairs.is_empty() {
                            levels.clone()
                        } else {
                            levels
                                .iter()
                                .filter(|level| {
                                    pairs.contains(
                                        &format!("{}-{}", choice.value, level.id).as_str(),
                                    )
                                })
                                .cloned()
                                .collect()
                        },
                    })
                    .collect()
            })
            .unwrap_or_default();
        let modes = config_option(options, MODE_OPTION)
            .map(|option| option.options.iter().map(CatalogChoice::from).collect())
            .unwrap_or_default();
        // Antigravity's own default can be a model Azel does not offer.
        let default_model = current(MODEL_OPTION)
            .filter(|model| is_gemini_model(model))
            .or_else(|| models.first().map(|model| model.id.clone()));
        Self {
            version: version.to_string(),
            models,
            modes,
            default_model,
            default_level: current(THOUGHT_LEVEL_OPTION),
            default_mode: current(MODE_OPTION).or_else(|| setup.current_mode.clone()),
            plan: setup.plan.clone(),
            commands: Vec::new(),
        }
    }

    pub fn model(&self, id: &str) -> Option<&CatalogModel> {
        self.models.iter().find(|model| model.id == id)
    }

    /// Whether `model` offers `level`. An unknown model is given the benefit
    /// of the doubt; Antigravity rejects what it does not offer.
    pub fn offers_level(&self, model: &str, level: &str) -> bool {
        self.model(model)
            .is_none_or(|model| model.levels.iter().any(|choice| choice.id == level))
    }
}

#[cfg(test)]
#[path = "catalog_tests.rs"]
mod tests;
