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
use std::collections::BTreeMap;
use std::path::Path;
use std::path::PathBuf;
use tokio::sync::OnceCell;
use uuid::Uuid;

pub(crate) struct Projects {
    catalog: OnceCell<Catalog>,
    codex: String,
    claude: Option<String>,
    antigravity: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Details {
    name: Option<String>,
    roots: Option<Vec<PathBuf>>,
    icon: Option<String>,
    color: Option<String>,
}

impl Details {
    fn metadata(&self) -> BTreeMap<String, String> {
        let mut metadata = BTreeMap::new();
        if let Some(color) = &self.color {
            metadata.insert("appearance.color".into(), color.clone());
        }
        if let Some(icon) = &self.icon {
            let marker = match icon.strip_prefix("emoji:") {
                Some(emoji) => json!({"kind": "emoji", "emoji": emoji}),
                None => json!({"kind": "icon", "icon": icon}),
            };
            metadata.insert("appearance.marker".into(), marker.to_string());
        }
        metadata
    }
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
    Antigravity,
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
            antigravity: azel_antigravity_bridge::data_home()
                .map(|home| source("antigravity", &home)),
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
                        ("antigravity", self.antigravity.as_ref()),
                    ] {
                        if let Some(key) = key {
                            for thread in catalog.members(&project.id, key).await? {
                                members.push(json!({"harness": harness, "threadId": thread}));
                            }
                        }
                    }
                    let marker = project
                        .metadata
                        .get("appearance.marker")
                        .and_then(|raw| serde_json::from_str::<Value>(raw).ok());
                    projects.push(json!({
                        "id": project.id.0,
                        "name": project.name,
                        "roots": project.roots.get("local").map(Vec::as_slice).unwrap_or_default(),
                        "color": project.metadata.get("appearance.color").or_else(|| project.metadata.get("color")),
                        "icon": marker.as_ref().and_then(|marker| {
                            marker["icon"].as_str().map(str::to_owned)
                                .or_else(|| marker["emoji"].as_str().map(|emoji| format!("emoji:{emoji}")))
                        }),
                        "members": members
                    }));
                }
                Ok(json!({"data": projects}))
            }
            "project/create" | "project/update" => {
                let id = if method == "project/update" {
                    Some(ProjectId(super::string(&params, "projectId")?.to_owned()))
                } else {
                    None
                };
                let details: Details = serde_json::from_value(params)?;
                let roots = details.roots.as_deref();
                if let Some(roots) = roots {
                    validate_roots(roots)?;
                }
                let roots = roots.map(|paths| ("local", paths));
                let metadata = details.metadata();
                let name = details.name.as_deref();
                match id {
                    Some(id) => {
                        catalog.update_details(&id, name, roots, &metadata).await?;
                        Ok(json!({"projectId": id.0}))
                    }
                    None => {
                        let name = name.context("enter a project name")?;
                        let id = catalog
                            .create_with_metadata(name, /*member*/ None, roots, &metadata)
                            .await?;
                        Ok(json!({"projectId": id.0}))
                    }
                }
            }
            "project/reorder" => {
                let expected: Vec<String> = serde_json::from_value(params["expected"].clone())?;
                let ordered: Vec<String> = serde_json::from_value(params["ordered"].clone())?;
                catalog.reorder(&expected, &ordered).await?;
                Ok(json!({}))
            }
            "project/assign" => {
                let assign: Assignment = serde_json::from_value(params)?;
                let key = match assign.harness {
                    Harness::Codex => &self.codex,
                    Harness::Claude => self
                        .claude
                        .as_ref()
                        .context("could not locate Claude home")?,
                    Harness::Antigravity => self
                        .antigravity
                        .as_ref()
                        .context("could not locate the home directory")?,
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
