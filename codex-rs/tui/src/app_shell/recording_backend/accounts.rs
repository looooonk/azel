use super::*;

impl backend::AccountBackend for RecordingBackend {
    fn replace_available_models(&self, models: Vec<ModelPreset>) {
        *self.available_models.lock().unwrap() = models;
    }

    fn account_rate_limits_in_background(
        &self,
    ) -> impl std::future::Future<Output = color_eyre::Result<GetAccountRateLimitsResponse>>
    + Send
    + 'static {
        self.push(RecordedBackendCall::RateLimits);
        let gate = self.rate_limits_gate.clone();
        let used_percent = *self
            .rate_limits_used_percent
            .lock()
            .expect("rate-limit percentage should lock");
        async move {
            if let Some(gate) = gate {
                gate.acquire_owned()
                    .await
                    .expect("rate-limit gate should remain open")
                    .forget();
            }
            Ok(GetAccountRateLimitsResponse {
                account_id: None,
                ordinary_usage_allowed: None,
                rate_limit_upsell: None,

                rate_limits: RateLimitSnapshot {
                    normal_model_slug: None,
                    spend_control_reached: None,

                    limit_id: Some("codex".to_string()),
                    limit_name: Some("Codex".to_string()),
                    primary: Some(codex_app_server_protocol::RateLimitWindow {
                        used_percent,
                        window_duration_mins: Some(300),
                        resets_at: None,
                    }),
                    secondary: None,
                    credits: None,
                    individual_limit: None,
                    plan_type: None,
                    rate_limit_reached_type: None,
                },
                rate_limits_by_limit_id: None,
                rate_limit_reset_credits: None,
            })
        }
    }

    async fn login_account(
        &mut self,
        params: LoginAccountParams,
    ) -> color_eyre::Result<LoginAccountResponse> {
        self.push(RecordedBackendCall::Login(params));
        if let Some(error) = self.take_action_error() {
            return Err(color_eyre::eyre::eyre!(error));
        }
        Ok(self
            .login_response
            .lock()
            .expect("login response should lock")
            .clone())
    }

    async fn cancel_login_account(&mut self, login_id: String) -> color_eyre::Result<()> {
        self.push(RecordedBackendCall::CancelLogin(login_id));
        if let Some(error) = self.take_action_error() {
            return Err(color_eyre::eyre::eyre!(error));
        }
        Ok(())
    }

    async fn logout_account(&mut self) -> color_eyre::Result<()> {
        self.push(RecordedBackendCall::Logout);
        if let Some(error) = self.take_action_error() {
            return Err(color_eyre::eyre::eyre!(error));
        }
        Ok(())
    }
}
