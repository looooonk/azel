use super::*;

impl backend::SettingsBackend for RecordingBackend {
    async fn write_config(
        &mut self,
        edits: Vec<ConfigEdit>,
    ) -> color_eyre::Result<ConfigWriteResponse> {
        self.push(RecordedBackendCall::ConfigWrite(
            edits
                .iter()
                .map(|edit| (edit.key_path.clone(), edit.value.clone()))
                .collect(),
        ));
        if let Some(error) = self.take_action_error() {
            return Err(color_eyre::eyre::eyre!(error));
        }
        let mut values = self
            .config_values
            .lock()
            .expect("config values should lock");
        for edit in edits {
            if edit.value.is_null() {
                values.remove(&edit.key_path);
            } else {
                values.insert(edit.key_path, edit.value);
            }
        }
        Ok(ConfigWriteResponse {
            status: WriteStatus::Ok,
            version: "1".to_string(),
            file_path: test_absolute_path("codex-home/config.toml"),
            overridden_metadata: None,
        })
    }

    fn persist_settings_update_in_background(
        &self,
        edits: Vec<ConfigEdit>,
        thread_update: Option<ThreadSettingsUpdateParams>,
    ) -> impl std::future::Future<Output = color_eyre::Result<()>> + Send + 'static {
        let mut backend = self.clone();
        async move {
            let rollback_edits = {
                let values = backend
                    .config_values
                    .lock()
                    .expect("config values should lock");
                edits
                    .iter()
                    .map(|edit| ConfigEdit {
                        key_path: edit.key_path.clone(),
                        value: values
                            .get(&edit.key_path)
                            .cloned()
                            .unwrap_or(serde_json::Value::Null),
                        merge_strategy: MergeStrategy::Replace,
                    })
                    .collect()
            };
            let has_config_edits = !edits.is_empty();
            if has_config_edits {
                backend.write_config(edits).await?;
            }
            let Some(params) = thread_update else {
                return Ok(());
            };
            backend.push(RecordedBackendCall::ThreadSettingsUpdate {
                model: params.model,
                effort: params.effort,
                service_tier: params.service_tier,
                approval_policy: params
                    .approval_policy
                    .unwrap_or(codex_app_server_protocol::AskForApproval::OnRequest),
            });
            let Some(error) = backend.take_thread_settings_error() else {
                return Ok(());
            };
            if !has_config_edits {
                return Err(color_eyre::eyre::eyre!(error));
            }
            match backend.write_config(rollback_edits).await {
                Ok(_) => Err(color_eyre::eyre::eyre!(error)).wrap_err(
                    "thread settings update failed; global config changes were rolled back",
                ),
                Err(rollback_error) => Err(color_eyre::eyre::eyre!(
                    "thread settings update failed: {error}; global config rollback also failed: {rollback_error:#}"
                )),
            }
        }
    }

    fn persist_app_theme_in_background(
        &self,
        config_path: AbsolutePathBuf,
        app_theme: TuiAppTheme,
    ) -> impl std::future::Future<Output = color_eyre::Result<()>> + Send + 'static {
        let backend = self.clone();
        async move {
            backend.push(RecordedBackendCall::AppThemeWrite {
                config_path,
                app_theme,
            });
            if let Some(error) = backend.take_action_error() {
                return Err(color_eyre::eyre::eyre!(error));
            }
            Ok(())
        }
    }

    async fn mcp_server_status_list(
        &mut self,
        params: ListMcpServerStatusParams,
    ) -> color_eyre::Result<ListMcpServerStatusResponse> {
        self.push(RecordedBackendCall::McpServerStatusList {
            cursor: params.cursor,
            detail: params.detail,
            thread_id: params.thread_id,
        });
        Ok(ListMcpServerStatusResponse {
            data: self
                .mcp_statuses
                .lock()
                .expect("mcp statuses should lock")
                .clone(),
            next_cursor: None,
        })
    }

    async fn mcp_server_oauth_login(
        &mut self,
        params: McpServerOauthLoginParams,
    ) -> color_eyre::Result<McpServerOauthLoginResponse> {
        self.push(RecordedBackendCall::McpServerOauthLogin {
            name: params.name,
            thread_id: params.thread_id,
        });
        Ok(McpServerOauthLoginResponse {
            login_id: None,

            authorization_url: "https://auth.example.test/mcp".to_string(),
        })
    }

    async fn mcp_server_refresh(&mut self) -> color_eyre::Result<McpServerRefreshResponse> {
        self.push(RecordedBackendCall::McpServerRefresh);
        Ok(McpServerRefreshResponse {})
    }

    async fn mcp_server_write_config(
        &mut self,
        server_name: String,
        value: serde_json::Value,
        merge_strategy: MergeStrategy,
    ) -> color_eyre::Result<ConfigWriteResponse> {
        self.push(RecordedBackendCall::McpServerWriteConfig {
            server_name: server_name.clone(),
            value: value.clone(),
            merge_strategy,
        });
        if value.is_null() {
            remove_mcp_status(&self.mcp_statuses, &server_name);
        } else if !self
            .mcp_statuses
            .lock()
            .expect("mcp statuses should lock")
            .iter()
            .any(|status| status.name == server_name)
        {
            self.mcp_statuses
                .lock()
                .expect("mcp statuses should lock")
                .push(mcp_status_fixture(
                    &server_name,
                    McpAuthStatus::Unsupported,
                    [],
                ));
        }
        Ok(ConfigWriteResponse {
            status: WriteStatus::Ok,
            version: "1".to_string(),
            file_path: test_absolute_path("codex-home/config.toml"),
            overridden_metadata: None,
        })
    }

    async fn plugin_list(
        &mut self,
        params: PluginListParams,
    ) -> color_eyre::Result<PluginListResponse> {
        self.push(RecordedBackendCall::PluginList {
            cwd: params.cwds,
            marketplace_kinds: params.marketplace_kinds,
        });
        Ok(self
            .plugin_response
            .lock()
            .expect("plugin response should lock")
            .clone()
            .unwrap_or(PluginListResponse {
                marketplaces: Vec::new(),
                marketplace_load_errors: Vec::new(),
                featured_plugin_ids: Vec::new(),
            }))
    }

    async fn plugin_install(
        &mut self,
        params: PluginInstallParams,
    ) -> color_eyre::Result<PluginInstallResponse> {
        self.push(RecordedBackendCall::PluginInstall {
            marketplace_path: params.marketplace_path.clone(),
            remote_marketplace_name: params.remote_marketplace_name.clone(),
            plugin_name: params.plugin_name.clone(),
        });
        mutate_plugin(&self.plugin_response, &params.plugin_name, |plugin| {
            plugin.installed = true;
            plugin.enabled = true;
        });
        Ok(self
            .plugin_install_response
            .lock()
            .expect("plugin install response should lock")
            .clone())
    }

    async fn plugin_uninstall(
        &mut self,
        params: PluginUninstallParams,
    ) -> color_eyre::Result<PluginUninstallResponse> {
        self.push(RecordedBackendCall::PluginUninstall {
            plugin_id: params.plugin_id.clone(),
        });
        mutate_plugin(&self.plugin_response, &params.plugin_id, |plugin| {
            plugin.installed = false;
            plugin.enabled = false;
        });
        Ok(PluginUninstallResponse {})
    }

    async fn plugin_set_enabled(
        &mut self,
        plugin_id: String,
        enabled: bool,
    ) -> color_eyre::Result<ConfigWriteResponse> {
        self.push(RecordedBackendCall::PluginSetEnabled {
            plugin_id: plugin_id.clone(),
            enabled,
        });
        mutate_plugin(&self.plugin_response, &plugin_id, |plugin| {
            plugin.enabled = enabled;
        });
        Ok(ConfigWriteResponse {
            status: WriteStatus::Ok,
            version: "1".to_string(),
            file_path: test_absolute_path("codex-home/config.toml"),
            overridden_metadata: None,
        })
    }

    fn external_agent_config_import_in_progress(&self) -> bool {
        *self
            .external_agent_import_in_progress
            .lock()
            .expect("import progress should lock")
    }

    async fn external_agent_config_detect(
        &mut self,
        params: ExternalAgentConfigDetectParams,
    ) -> color_eyre::Result<ExternalAgentConfigDetectResponse> {
        self.push(RecordedBackendCall::ExternalAgentConfigDetect {
            include_home: params.include_home,
            cwds: params.cwds,
        });
        Ok(ExternalAgentConfigDetectResponse {
            connectors: Vec::new(),

            items: self
                .external_agent_items
                .lock()
                .expect("external agent items should lock")
                .clone(),
        })
    }

    async fn external_agent_config_import(
        &mut self,
        migration_items: Vec<ExternalAgentConfigMigrationItem>,
    ) -> color_eyre::Result<()> {
        *self
            .external_agent_import_in_progress
            .lock()
            .expect("import progress should lock") = true;
        self.push(RecordedBackendCall::ExternalAgentConfigImport(
            migration_items,
        ));
        Ok(())
    }

    fn consume_external_agent_config_import_completion(&self) -> bool {
        let mut in_progress = self
            .external_agent_import_in_progress
            .lock()
            .expect("import progress should lock");
        let should_report = *in_progress;
        *in_progress = false;
        if should_report {
            self.push(RecordedBackendCall::ExternalAgentConfigImportCompletionConsumed);
        }
        should_report
    }
}
