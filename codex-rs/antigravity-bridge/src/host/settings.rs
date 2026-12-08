//! The model, thinking level, and mode of a conversation: applied in the
//! order Antigravity needs them, and kept as Antigravity accepted them.

use super::AntigravityHost;
use super::BridgeError;
use super::lock;
use crate::AntigravitySettings;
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
        let changes = [
            (MODEL_OPTION, wanted.model.as_deref()),
            (THOUGHT_LEVEL_OPTION, wanted.thought_level.as_deref()),
            (MODE_OPTION, wanted.mode.as_deref()),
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
        {
            let mut store = lock(&self.inner.store);
            store.update_session(thread_id, |record| {
                record.settings = record.settings.merged(&update);
            })?;
            store.merge_defaults(&update)?;
        }
        let pooled = {
            let state = lock(&self.inner.state);
            let attached = state
                .sessions
                .get(thread_id)
                .and_then(|session| session.attached);
            state
                .clients
                .values()
                .find(|pooled| Some(pooled.generation) == attached)
                .cloned()
        };
        if let Some(pooled) = pooled {
            self.apply_settings(&pooled.client, thread_id, &update)
                .await?;
        }
        Ok(self.thread_settings(thread_id).unwrap_or_default())
    }
}

fn current<'a>(options: &'a [ConfigOption], id: &str) -> Option<&'a str> {
    azel_antigravity::protocol::config_option(options, id).and_then(ConfigOption::current)
}
