use super::ShellState;
use crate::app_server_session::AppServerSession;
use crate::harness::Harness;
use crate::legacy_core::config::Config;
use azel_projects::Catalog;
use azel_projects::ProjectId;
use codex_protocol::ThreadId;
use color_eyre::Result;
use color_eyre::eyre::eyre;
use std::path::Path;
use std::path::PathBuf;

#[derive(Clone)]
pub(super) struct Library {
    pub db: Catalog,
    pub codex: Option<String>,
    pub claude: String,
    pub antigravity: String,
    pub codex_host: Option<String>,
    pub legacy_file: PathBuf,
}

fn local_path(path: &Path) -> PathBuf {
    path.canonicalize().unwrap_or_else(|_| path.to_owned())
}

impl Library {
    pub async fn open(server: &AppServerSession, config: &Config) -> Result<Self> {
        let home = azel_projects::azel_home().map_err(|e| eyre!("{e:#}"))?;
        let db = Catalog::open(&home).await.map_err(|e| eyre!("{e:#}"))?;
        let (codex_host, codex) = if server.uses_remote_workspace() {
            // Tunnel endpoints and a remote filesystem path alone cannot identify a machine.
            let host = std::env::var("AZEL_REMOTE_SOURCE")
                .ok()
                .filter(|s| !s.trim().is_empty())
                .map(|s| format!("remote:{s}"));
            let source = host
                .as_ref()
                .zip(server.codex_home_path(&config.codex_home))
                .map(|(host, home)| serde_json::json!(["codex", host, home.as_str()]).to_string());
            (host, source)
        } else {
            (
                Some("local".into()),
                Some(
                    serde_json::json!(["codex", "local", local_path(config.codex_home.as_path())])
                        .to_string(),
                ),
            )
        };
        let claude_home = azel_claude_bridge::ClaudeHome::locate()
            .ok_or_else(|| eyre!("could not locate Claude home"))?;
        Ok(Self {
            db,
            codex_host,
            codex,
            claude: serde_json::json!(["claude", "local", local_path(claude_home.root())])
                .to_string(),
            antigravity: serde_json::json!([
                "antigravity",
                "local",
                local_path(
                    &azel_antigravity_bridge::data_home()
                        .ok_or_else(|| eyre!("could not locate the home directory"))?
                )
            ])
            .to_string(),
            legacy_file: config
                .codex_home
                .join("azel")
                .join("claude-sessions.json")
                .to_path_buf(),
        })
    }

    pub fn source(&self, harness: Harness) -> Result<&str> {
        match harness {
            Harness::ClaudeCode => Ok(&self.claude),
            Harness::Antigravity => Ok(&self.antigravity),
            Harness::Codex => self.codex.as_deref().ok_or_else(|| {
                eyre!("Set AZEL_REMOTE_SOURCE to a stable name for this remote connection")
            }),
        }
    }

    pub fn host(&self, harness: Harness) -> Result<&str> {
        match harness {
            Harness::ClaudeCode | Harness::Antigravity => Ok("local"),
            Harness::Codex => self.codex_host.as_deref().ok_or_else(|| {
                eyre!("Set AZEL_REMOTE_SOURCE to a stable name for this remote connection")
            }),
        }
    }
}

impl ShellState {
    pub(super) async fn inherit_started_project(
        &mut self,
        parent: ThreadId,
        child: &crate::session_state::ThreadSessionState,
    ) {
        if !child.ephemeral {
            self.inherit_project(
                parent,
                child.thread_id,
                Harness::of_provider(&child.model_provider_id),
            )
            .await;
        }
    }

    pub(super) async fn inherit_project(
        &mut self,
        parent: ThreadId,
        child: ThreadId,
        harness: Harness,
    ) {
        let Some(lib) = &self.projects.library else {
            return;
        };
        let result: Result<()> = async {
            let source = lib.source(harness)?;
            lib.db
                .inherit(source, &parent.to_string(), &child.to_string())
                .await
                .map_err(|e| eyre!("{e:#}"))?;
            Ok(())
        }
        .await;
        if let Err(err) = result {
            self.push_error(format!(
                "Chat created. Could not copy project membership: {err}"
            ));
        }
    }

    pub(super) async fn place_started_chat(
        &self,
        harness: Harness,
        child: ThreadId,
        project: &str,
    ) -> Result<()> {
        let Some(lib) = &self.projects.library else {
            return Ok(());
        };
        let source = lib.source(harness)?;
        let project = ProjectId(project.to_owned());
        if let Some((old, _)) = &self.harness_switch.replacing {
            lib.db
                .transfer(
                    (lib.source(self.harness())?, &old.to_string()),
                    (source, &child.to_string()),
                    &project,
                )
                .await
                .map_err(|e| eyre!("{e:#}"))
        } else {
            lib.db
                .assign(source, &child.to_string(), Some(&project))
                .await
                .map_err(|e| eyre!("{e:#}"))
        }
    }

    pub(super) async fn assign_project(
        &self,
        harness: Harness,
        thread: ThreadId,
        id: Option<&str>,
    ) -> Result<()> {
        let lib = self
            .projects
            .library
            .as_ref()
            .ok_or_else(|| eyre!("project catalog unavailable"))?;
        lib.db
            .assign(
                lib.source(harness)?,
                &thread.to_string(),
                id.map(|s| ProjectId(s.to_owned())).as_ref(),
            )
            .await
            .map_err(|e| eyre!("{e:#}"))
    }
}
