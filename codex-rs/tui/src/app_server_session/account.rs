//! Account, login, and external-agent configuration requests.

use super::AppServerSession;
use super::EXTERNAL_AGENT_CONFIG_IMPORT_IN_PROGRESS_MESSAGE;
use super::bootstrap_request_error;
use codex_app_server_protocol::CancelLoginAccountParams;
use codex_app_server_protocol::CancelLoginAccountResponse;
use codex_app_server_protocol::ClientRequest;
use codex_app_server_protocol::ExternalAgentConfigDetectParams;
use codex_app_server_protocol::ExternalAgentConfigDetectResponse;
use codex_app_server_protocol::ExternalAgentConfigImportParams;
use codex_app_server_protocol::ExternalAgentConfigImportResponse;
use codex_app_server_protocol::ExternalAgentConfigMigrationItem;
use codex_app_server_protocol::GetAccountParams;
use codex_app_server_protocol::GetAccountRateLimitsResponse;
use codex_app_server_protocol::GetAccountResponse;
use codex_app_server_protocol::LoginAccountParams;
use codex_app_server_protocol::LoginAccountResponse;
use codex_app_server_protocol::LogoutAccountResponse;
use color_eyre::eyre::Result;
use color_eyre::eyre::WrapErr;
use std::sync::atomic::Ordering;

impl AppServerSession {
    /// Fetches the current account info without refreshing the auth token.
    ///
    /// Used by both `bootstrap` (to populate the initial UI) and `get_login_status`
    /// (to check auth mode without the overhead of a full bootstrap).
    pub(crate) async fn read_account(&mut self) -> Result<GetAccountResponse> {
        let account_request_id = self.next_request_id();
        self.client
            .request_typed(ClientRequest::GetAccount {
                request_id: account_request_id,
                params: GetAccountParams {
                    refresh_token: false,
                },
            })
            .await
            .map_err(|err| bootstrap_request_error("account/read failed during TUI bootstrap", err))
    }

    pub(crate) async fn account_rate_limits(&mut self) -> Result<GetAccountRateLimitsResponse> {
        let request_id = self.next_request_id();
        self.client
            .request_typed(ClientRequest::GetAccountRateLimits {
                request_id,
                params: None,
            })
            .await
            .wrap_err("account/rateLimits/read failed")
    }

    pub(crate) async fn login_account(
        &mut self,
        params: LoginAccountParams,
    ) -> Result<LoginAccountResponse> {
        let request_id = self.next_request_id();
        self.client
            .request_typed(ClientRequest::LoginAccount { request_id, params })
            .await
            .wrap_err("account/login/start failed")
    }

    pub(crate) async fn cancel_login_account(
        &mut self,
        login_id: String,
    ) -> Result<CancelLoginAccountResponse> {
        let request_id = self.next_request_id();
        self.client
            .request_typed(ClientRequest::CancelLoginAccount {
                request_id,
                params: CancelLoginAccountParams { login_id },
            })
            .await
            .wrap_err("account/login/cancel failed")
    }

    pub(crate) async fn external_agent_config_detect(
        &mut self,
        params: ExternalAgentConfigDetectParams,
    ) -> Result<ExternalAgentConfigDetectResponse> {
        let request_id = self.next_request_id();
        self.client
            .request_typed(ClientRequest::ExternalAgentConfigDetect { request_id, params })
            .await
            .wrap_err("externalAgentConfig/detect failed during Claude Code import")
    }

    pub(crate) async fn external_agent_config_import(
        &mut self,
        migration_items: Vec<ExternalAgentConfigMigrationItem>,
    ) -> Result<()> {
        // Mark the import active before sending the request so a fast completion notification
        // cannot arrive before the TUI records it.
        if self
            .external_agent_config_import_completion_pending
            .swap(true, Ordering::Relaxed)
        {
            color_eyre::eyre::bail!(EXTERNAL_AGENT_CONFIG_IMPORT_IN_PROGRESS_MESSAGE);
        }
        let request_id = self.next_request_id();
        let response: Result<ExternalAgentConfigImportResponse> = self
            .client
            .request_typed(ClientRequest::ExternalAgentConfigImport {
                request_id,
                params: ExternalAgentConfigImportParams {
                    migration_source: None,
                    provider_id: None,
                    migration_items,
                    source: None,
                },
            })
            .await
            .wrap_err("externalAgentConfig/import failed during Claude Code import");
        match response {
            Ok(_) => Ok(()),
            Err(err) => {
                self.external_agent_config_import_completion_pending
                    .store(false, Ordering::Relaxed);
                Err(err)
            }
        }
    }

    pub(crate) fn external_agent_config_import_in_progress(&self) -> bool {
        self.external_agent_config_import_completion_pending
            .load(Ordering::Relaxed)
    }

    pub(crate) fn consume_external_agent_config_import_completion(&self) -> bool {
        self.external_agent_config_import_completion_pending
            .swap(false, Ordering::Relaxed)
    }

    pub(crate) async fn logout_account(&mut self) -> Result<()> {
        let request_id = self.next_request_id();
        let _: LogoutAccountResponse = self
            .client
            .request_typed(ClientRequest::LogoutAccount {
                request_id,
                params: None,
            })
            .await
            .wrap_err("account/logout failed in TUI")?;
        Ok(())
    }
}
