use super::HarnessBackend;
use crate::app_shell::account_limits::AccountLimitsRefresh;
use crate::app_shell::account_limits::HARNESS_ANSWER_BUDGET;
use crate::app_shell::backend::AccountBackend;
use codex_app_server_protocol::GetAccountRateLimitsResponse;
use codex_app_server_protocol::LoginAccountParams;
use codex_app_server_protocol::LoginAccountResponse;
use color_eyre::Result;
use std::future::Future;

impl AccountBackend for HarnessBackend {
    fn replace_available_models(&self, models: Vec<codex_protocol::openai_models::ModelPreset>) {
        // Bridged harness models never become defaults for new Codex sessions.
        let antigravity = self
            .antigravity
            .host
            .cached_catalog()
            .is_some_and(|catalog| {
                models
                    .iter()
                    .any(|model| catalog.model(&model.id).is_some())
            });
        if !antigravity
            && !models
                .iter()
                .any(|model| model.id == crate::harness::CLAUDE_DEFAULT_MODEL)
        {
            AccountBackend::replace_available_models(&self.codex, models);
        }
    }

    fn account_rate_limits_in_background(
        &self,
    ) -> impl Future<Output = Result<GetAccountRateLimitsResponse>> + Send + 'static {
        AccountBackend::account_rate_limits_in_background(&self.codex)
    }

    fn account_limits_refresh_in_background(
        &self,
    ) -> impl Future<Output = AccountLimitsRefresh> + Send + 'static {
        let claude = self.claude.host.clone();
        let antigravity = self.antigravity.host.clone();
        AccountLimitsRefresh::gather(
            AccountBackend::account_rate_limits_in_background(&self.codex),
            async move { claude.rate_limits().await.map(|limits| limits.overall) },
            async move { antigravity.rate_limits() },
            HARNESS_ANSWER_BUDGET,
        )
    }

    async fn login_account(&mut self, params: LoginAccountParams) -> Result<LoginAccountResponse> {
        AccountBackend::login_account(&mut self.codex, params).await
    }

    async fn cancel_login_account(&mut self, login_id: String) -> Result<()> {
        AccountBackend::cancel_login_account(&mut self.codex, login_id).await
    }

    async fn logout_account(&mut self) -> Result<()> {
        AccountBackend::logout_account(&mut self.codex).await
    }
}
