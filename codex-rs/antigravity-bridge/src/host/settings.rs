//! The model, thinking level, and mode of a conversation: applied in the
//! order Antigravity needs them, and kept as Antigravity accepted them.

use super::AntigravityHost;
use super::BridgeError;
use super::lock;
use crate::AntigravitySettings;
use crate::catalog::is_gemini_model;
use azel_antigravity::AcpClient;
use azel_antigravity::RpcErrorKind;
use azel_antigravity::protocol::ConfigOption;
use azel_antigravity::protocol::MODE_OPTION;
use azel_antigravity::protocol::MODEL_OPTION;
use azel_antigravity::protocol::THOUGHT_LEVEL_OPTION;
use codex_app_server_protocol::ServerNotification;
use codex_app_server_protocol::WarningNotification;

impl AntigravityHost {
    /// Applies the model, then the thinking level the model offers, then
    /// the mode, keeping what Antigravity accepted. A value it rejects is
    /// reported as a warning and leaves its own choice in place.
    ///
    /// Only Gemini models run from Azel: a choice of another model is
    /// ignored, and a conversation on one, such as a conversation started in
    /// `agy`, moves to the first Gemini model Antigravity offers.
    pub(super) async fn apply_settings(
        &self,
        client: &AcpClient,
        thread_id: &str,
        wanted: &AntigravitySettings,
    ) -> Result<(), BridgeError> {
        let mut options = lock(&self.inner.state)
            .sessions
            .get(thread_id)
            .map(|session| session.options.clone())
            .unwrap_or_default();
        let catalog = self.cached_catalog();
        let mut warnings = Vec::new();
        if let Some(model) = wanted
            .model
            .as_deref()
            .filter(|model| !is_gemini_model(model))
        {
            tracing::debug!("ignoring {model}: Azel offers only Antigravity's Gemini models");
        }
        let model = wanted
            .model
            .as_deref()
            .filter(|model| is_gemini_model(model))
            .or_else(|| current(&options, MODEL_OPTION).filter(|model| is_gemini_model(model)))
            .or_else(|| first_gemini_model(&options))
            .map(str::to_string);
        let changes = [
            (MODEL_OPTION, model.as_deref()),
            (THOUGHT_LEVEL_OPTION, wanted.thought_level.as_deref()),
            (
                MODE_OPTION,
                match wanted.mode.as_deref() {
                    Some(AntigravitySettings::FULL_ACCESS) => Some("default"),
                    mode => mode,
                },
            ),
        ];
        for (option, value) in changes {
            let Some(value) = value else {
                continue;
            };
            if current(&options, option) == Some(value) {
                continue;
            }
            let model = current(&options, MODEL_OPTION)
                .unwrap_or_default()
                .to_string();
            let unoffered = option == THOUGHT_LEVEL_OPTION
                && catalog
                    .as_ref()
                    .is_some_and(|catalog| !catalog.offers_level(&model, value));
            if unoffered {
                continue;
            }
            match client.set_config_option(thread_id, option, value).await {
                Ok(updated) => options = updated,
                Err(error) => match error.rpc() {
                    Some(rpc) if rpc.kind() == RpcErrorKind::InvalidParams => {
                        warnings.push(format!(
                            "Antigravity kept its own {option} setting: {}",
                            rpc.message
                        ));
                    }
                    _ => return Err(error.into()),
                },
            }
        }
        if let Some(session) = lock(&self.inner.state).sessions.get_mut(thread_id) {
            session.options = options;
        }
        self.emit(warnings.into_iter().map(|message| {
            ServerNotification::Warning(WarningNotification {
                thread_id: Some(thread_id.to_string()),
                message,
            })
        }));
        Ok(())
    }

    /// Changes a conversation's settings and makes them the defaults for
    /// new conversations. Returns the settings Antigravity accepted.
    ///
    /// # Errors
    ///
    /// Fails when the settings cannot be saved or Antigravity fails.
    pub async fn update_settings(
        &self,
        thread_id: &str,
        update: AntigravitySettings,
    ) -> Result<AntigravitySettings, BridgeError> {
        let _opening = self.inner.attach.acquire().await;
        let cwd = {
            let state = lock(&self.inner.state);
            match state.sessions.get(thread_id) {
                Some(session)
                    if session.translator.is_busy()
                        && update.mode.is_some()
                        && update.tool_permissions() != session.permissions =>
                {
                    return Err(BridgeError::Busy);
                }
                Some(session) => Some(session.translator.cwd().clone()),
                None => None,
            }
        };
        if let Some(cwd) = cwd {
            self.attach(thread_id, cwd, &update).await?;
        }
        {
            let mut store = lock(&self.inner.store);
            store.update_session(thread_id, |record| {
                record.settings = record.settings.merged(&update);
            })?;
            store.merge_defaults(&update)?;
        }
        Ok(self.thread_settings(thread_id).unwrap_or_default())
    }
}

fn current<'a>(options: &'a [ConfigOption], id: &str) -> Option<&'a str> {
    azel_antigravity::protocol::config_option(options, id).and_then(ConfigOption::current)
}

/// The first Gemini model a session's settings offer.
fn first_gemini_model(options: &[ConfigOption]) -> Option<&str> {
    azel_antigravity::protocol::config_option(options, MODEL_OPTION)?
        .options
        .iter()
        .map(|choice| choice.value.as_str())
        .find(|model| is_gemini_model(model))
}
