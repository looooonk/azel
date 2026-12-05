//! GUI operations on the same local catalog and harness-store identities as the TUI.

use anyhow::Context;
use anyhow::Result;
use anyhow::ensure;
use azel_claude_bridge::ClaudeHome;
use azel_projects::Catalog;
use azel_projects::ProjectId;
use serde::Deserialize;
use serde_json::Value;
use serde_json::json;
use std::path::Path;
use std::path::PathBuf;
use tokio::sync::OnceCell;
use uuid::Uuid;

pub(crate) struct Projects {
    catalog: OnceCell<Catalog>,
    codex: String,
    claude: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Create {
    name: String,
    #[serde(default)]
    roots: Vec<PathBuf>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Assignment {
    harness: Harness,
    thread_id: Uuid,
    // An explicit null removes membership. A missing projectId is a client error.
    #[serde(deserialize_with = "Option::deserialize")]
    project_id: Option<String>,
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Harness {
    Codex,
    Claude,
}

// A source identifies a harness AND its selected on-disk home. Keep this
// encoding in sync with tui/src/app_shell/project_library.rs.
fn source(harness: &str, path: &Path) -> String {
    let home = path.canonicalize().unwrap_or_else(|_| path.to_owned());
    json!([harness, "local", home]).to_string()
}

fn validate_roots(roots: &[PathBuf]) -> Result<()> {
    ensure!(
        roots.iter().all(|root| root.is_absolute()),
        "project roots must be absolute paths"
    );
    Ok(())
}

impl Projects {
    pub(crate) fn new(codex_home: &Path) -> Self {
        Self {
            catalog: OnceCell::new(),
            codex: source("codex", codex_home),
            claude: ClaudeHome::locate().map(|home| source("claude", home.root())),
        }
    }

    pub(crate) async fn request(&self, method: &str, params: Value) -> Result<Value> {
        let catalog = self
            .catalog
            .get_or_try_init(|| async { Catalog::open(&azel_projects::azel_home()?).await })
            .await?;
        match method {
            "project/list" => {
                let mut projects = Vec::new();
                for project in catalog.projects().await? {
                    let mut members = Vec::new();
                    for (harness, key) in [
                        ("codex", Some(&self.codex)),
                        ("claude", self.claude.as_ref()),
                    ] {
                        if let Some(key) = key {
                            for thread in catalog.members(&project.id, key).await? {
                                members.push(json!({"harness": harness, "threadId": thread}));
                            }
                        }
                    }
                    projects.push(json!({
                        "id": project.id.0,
                        "name": project.name,
                        "roots": project.roots.get("local").map(Vec::as_slice).unwrap_or_default(),
                        "color": project.metadata.get("appearance.color"),
                        "members": members
                    }));
                }
                Ok(json!({"data": projects}))
            }
            "project/create" => {
                let create: Create = serde_json::from_value(params)?;
                validate_roots(&create.roots)?;
                let id = catalog
                    .create_with_roots(
                        &create.name,
                        /*member*/ None,
                        Some(("local", &create.roots)),
                    )
                    .await?;
                Ok(json!({"projectId": id.0}))
            }
            "project/assign" => {
                let assign: Assignment = serde_json::from_value(params)?;
                let key = match assign.harness {
                    Harness::Codex => &self.codex,
                    Harness::Claude => self
                        .claude
                        .as_ref()
                        .context("could not locate Claude home")?,
                };
                catalog
                    .assign(
                        key,
                        &assign.thread_id.to_string(),
                        assign.project_id.map(ProjectId).as_ref(),
                    )
                    .await?;
                Ok(json!({}))
            }
            "project/rename" | "project/setRoots" | "project/delete" => {
                let id = ProjectId(super::string(&params, "projectId")?.to_string());
                match method {
                    "project/rename" => {
                        catalog.rename(&id, super::string(&params, "name")?).await?
                    }
                    "project/setRoots" => {
                        let roots: Vec<PathBuf> = serde_json::from_value(params["roots"].clone())?;
                        validate_roots(&roots)?;
                        catalog.set_roots(&id, "local", &roots).await?;
                    }
                    _ => catalog.delete(&id).await?,
                }
                Ok(json!({}))
            }
            _ => Err(super::UnknownMethod(method.to_string()).into()),
        }
    }
}
