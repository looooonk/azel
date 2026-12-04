//! Read the old per-Codex-home catalog only when the user requests an import.
use super::backend::app_shell_request_id;
use super::project_catalog::ClaudeChats;
use super::project_catalog::codex_threads;
use super::project_library::Library;
use azel_projects::LegacyProject;
use codex_app_server_client::AppServerRequestHandle;
use codex_app_server_protocol::ClientRequest;
use codex_app_server_protocol::ProjectListParams;
use codex_app_server_protocol::ProjectSortKey;
use codex_app_server_protocol::SortDirection;
use codex_app_server_protocol::ThreadListParams;
use color_eyre::Result;
use color_eyre::eyre::ensure;
use color_eyre::eyre::eyre;
use std::collections::BTreeMap;
use std::collections::HashMap;
use std::collections::HashSet;

// Native ProjectRoot validates paths on the client. Import remote roots as wire text.
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct LegacyPage {
    data: Vec<NativeProject>,
    next_cursor: Option<String>,
}

#[derive(serde::Deserialize)]
struct NativeProject {
    id: String,
    name: String,
    metadata: BTreeMap<String, String>,
    roots: Vec<NativeRoot>,
}

#[derive(serde::Deserialize)]
struct NativeRoot {
    path: std::path::PathBuf,
}

pub(super) struct Preview {
    pub projects: Vec<LegacyProject>,
    pub unresolved: usize,
}

pub(super) async fn preview(
    lib: &Library,
    handle: AppServerRequestHandle,
    mut params: ThreadListParams,
    claude: Option<ClaudeChats>,
) -> Result<Preview> {
    let source = lib.source(crate::harness::Harness::Codex)?;
    let mut projects = Vec::new();
    let mut cursor = None;
    let mut seen = HashSet::new();
    params.search_term = None;
    params.use_state_db_only = true;
    params.limit = Some(100);
    loop {
        let page: LegacyPage = handle
            .request_typed(ClientRequest::ProjectList {
                request_id: app_shell_request_id("legacy-projects"),
                params: ProjectListParams {
                    cursor: cursor.take(),
                    limit: Some(100),
                    sort_key: Some(ProjectSortKey::Position),
                    sort_direction: Some(SortDirection::Asc),
                },
            })
            .await?;
        for p in page.data {
            let mut members = Vec::new();
            params.project_id = Some(Some(p.id.clone()));
            for archived in [false, true] {
                params.archived = Some(archived);
                members.extend(
                    codex_threads(&handle, params.clone())
                        .await?
                        .into_iter()
                        .filter(|t| t.project_id.as_deref() == Some(p.id.as_str()))
                        .map(|t| (source.to_owned(), t.id)),
                );
            }
            projects.push(LegacyProject {
                native_id: p.id,
                name: p.name,
                metadata: p.metadata,
                roots: p.roots.into_iter().map(|r| r.path).collect(),
                members,
            });
        }
        let Some(next) = page.next_cursor else { break };
        ensure!(seen.insert(next.clone()), "repeated legacy project cursor");
        cursor = Some(next);
    }
    let mut unresolved = 0;
    // The legacy file belongs to the local Codex home. A remote catalog cannot resolve it.
    if lib.codex_host.as_deref() == Some("local") {
        let bytes = match tokio::fs::read(&lib.legacy_file).await {
            Ok(bytes) => Some(bytes),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
            Err(e) => return Err(e.into()),
        };
        if let Some(bytes) = bytes {
            #[derive(serde::Deserialize)]
            struct Legacy {
                #[serde(default)]
                projects: BTreeMap<String, String>,
            }
            let legacy: Legacy = serde_json::from_slice(&bytes)
                .map_err(|e| eyre!("could not read legacy Claude assignments: {e}"))?;
            let mut visible = HashSet::new();
            if !legacy.projects.is_empty()
                && let Some(claude) = claude
            {
                for archived in [false, true] {
                    visible.extend(
                        claude
                            .host
                            .list_threads_complete(archived, None, claude.fallback_cwd.clone())
                            .await?
                            .into_iter()
                            .map(|t| t.id),
                    );
                }
            }
            let by_id: HashMap<_, _> = projects
                .iter()
                .enumerate()
                .map(|(i, p)| (p.native_id.clone(), i))
                .collect();
            for (session, native) in legacy.projects {
                if let Some(&index) = by_id.get(&native)
                    && visible.contains(&session)
                {
                    projects[index].members.push((lib.claude.clone(), session));
                } else {
                    unresolved += 1;
                }
            }
        }
    }
    Ok(Preview {
        projects,
        unresolved,
    })
}
