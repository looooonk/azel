use super::app_shell_request_id;
use crate::app_server_session::AppServerSession;
use crate::app_shell::account_limits::AccountLimitsRefresh;
use crate::app_shell::account_limits::HARNESS_ANSWER_BUDGET;
use codex_app_server_protocol::ClientRequest;
use codex_app_server_protocol::GetAccountRateLimitsResponse;
use codex_app_server_protocol::LoginAccountParams;
use codex_app_server_protocol::LoginAccountResponse;
use color_eyre::Result;
use std::future::Future;

/// Account sign-in, available models and harness usage limits.
pub(in crate::app_shell) trait AccountBackend {
    /// Keep new-session defaults synchronized with an account's refreshed model catalog.
    fn replace_available_models(&self, models: Vec<codex_protocol::openai_models::ModelPreset>);

    /// Starts a lookup of Codex's account rate limits without borrowing the
    /// event-loop-owned backend.
    fn account_rate_limits_in_background(
        &self,
    ) -> impl Future<Output = Result<GetAccountRateLimitsResponse>> + Send + 'static;

    /// Starts a refresh of every harness's account limits. Each harness
    /// answers on its own; a backend that only speaks to Codex reports Codex.
    fn account_limits_refresh_in_background(
        &self,
    ) -> impl Future<Output = AccountLimitsRefresh> + Send + 'static {
        AccountLimitsRefresh::gather(
            self.account_rate_limits_in_background(),
            std::future::ready(None),
            std::future::ready(None),
            HARNESS_ANSWER_BUDGET,
        )
    }

    fn login_account(
        &mut self,
        params: LoginAccountParams,
    ) -> impl Future<Output = Result<LoginAccountResponse>> + Send;

    fn cancel_login_account(&mut self, login_id: String)
    -> impl Future<Output = Result<()>> + Send;

    fn logout_account(&mut self) -> impl Future<Output = Result<()>> + Send;
}

impl AccountBackend for AppServerSession {
    fn replace_available_models(&self, models: Vec<codex_protocol::openai_models::ModelPreset>) {
        AppServerSession::replace_available_models(self, models);
    }

    fn account_rate_limits_in_background(
        &self,
    ) -> impl Future<Output = Result<GetAccountRateLimitsResponse>> + Send + 'static {
        let request_handle = AppServerSession::request_handle(self);
        async move {
            request_handle
                .request_typed(ClientRequest::GetAccountRateLimits {
                    request_id: app_shell_request_id("app-shell-rate-limits"),
                    params: None,
                })
                .await
                .map_err(Into::into)
        }
    }

    async fn login_account(&mut self, params: LoginAccountParams) -> Result<LoginAccountResponse> {
        AppServerSession::login_account(self, params).await
    }

    async fn cancel_login_account(&mut self, login_id: String) -> Result<()> {
        AppServerSession::cancel_login_account(self, login_id).await?;
        Ok(())
    }

    async fn logout_account(&mut self) -> Result<()> {
        AppServerSession::logout_account(self).await
    }
}
