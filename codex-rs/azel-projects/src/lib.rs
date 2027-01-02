//! Azel's local project catalog. Session content and permissions belong to the harness.
mod import;
mod source;
pub use import::ImportCounts;
pub use import::LegacyProject;
pub use source::SessionSource;

use anyhow::Context;
use anyhow::Result;
use anyhow::ensure;
use codex_state::SqliteConfig;
use codex_state::SqlitePoolWriteExt;
use codex_utils_absolute_path::AbsolutePathBuf;
use sqlx::Row;
use sqlx::Sqlite;
use sqlx::SqlitePool;
use sqlx::Transaction;
use std::collections::BTreeMap;
use std::path::Path;
use std::path::PathBuf;
use uuid::Uuid;

#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct ProjectId(pub String);

#[derive(Clone, Debug)]
pub struct Project {
    pub id: ProjectId,
    pub name: String,
    pub metadata: BTreeMap<String, String>,
    /// Ordered paths per execution host. Local Claude and local Codex share a host.
    pub roots: BTreeMap<String, Vec<PathBuf>>,
}

impl Project {
    /// Imported projects may still use the original, unqualified color key.
    pub fn color(&self) -> Option<&str> {
        self.metadata
            .get("appearance.color")
            .or_else(|| self.metadata.get("color"))
            .map(String::as_str)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OrderChange {
    Earlier,
    Later,
}

#[derive(Clone)]
pub struct Catalog {
    pool: SqlitePool,
}

pub fn azel_home() -> Result<PathBuf> {
    let home = std::env::var_os("AZEL_HOME")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| dirs::home_dir().map(|p| p.join(".azel")))
        .context("could not find Azel home")?;
    ensure!(home.is_absolute(), "AZEL_HOME must be absolute");
    Ok(home)
}

impl Catalog {
    pub async fn open(home: &Path) -> Result<Self> {
        let mut directory = std::fs::DirBuilder::new();
        directory.recursive(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            directory.mode(0o700);
        }
        directory.create(home)?;
        let config = SqliteConfig::from_sqlite_home_with_nfs_enforcement(
            AbsolutePathBuf::from_absolute_path(home)?,
            /*enforce_delete_on_nfs*/ true,
        );
        let pool = config
            .open_read_write_pool(&home.join("projects.db"))
            .await?;
        let mut tx = pool.begin_immediate().await?;
        let version: i64 = sqlx::query_scalar("PRAGMA user_version")
            .fetch_one(&mut *tx)
            .await?;
        match version {
            0 => {
                sqlx::raw_sql(include_str!("schema.sql"))
                    .execute(&mut *tx)
                    .await?;
            }
            1 => {}
            other => anyhow::bail!("unsupported Azel project database version {other}"),
        }
        tx.commit().await?;
        Ok(Self { pool })
    }

    pub async fn projects(&self) -> Result<Vec<Project>> {
        let mut tx = self.pool.begin().await?;
        let rows = sqlx::query("SELECT id,name,metadata FROM projects ORDER BY position,id")
            .fetch_all(&mut *tx)
            .await?;
        let mut roots: BTreeMap<String, BTreeMap<String, Vec<PathBuf>>> = BTreeMap::new();
        for row in sqlx::query("SELECT project,host,paths FROM roots")
            .fetch_all(&mut *tx)
            .await?
        {
            roots.entry(row.try_get("project")?).or_default().insert(
                row.try_get("host")?,
                serde_json::from_str(row.try_get("paths")?)?,
            );
        }
        tx.commit().await?;
        rows.into_iter()
            .map(|row| {
                let id: String = row.try_get("id")?;
                Ok(Project {
                    roots: roots.remove(&id).unwrap_or_default(),
                    id: ProjectId(id),
                    name: row.try_get("name")?,
                    metadata: serde_json::from_str(row.try_get("metadata")?)?,
                })
            })
            .collect()
    }

    pub async fn create(&self, name: &str, member: Option<(&str, &str)>) -> Result<ProjectId> {
        self.create_with_roots(name, member, /*roots*/ None).await
    }

    /// Creates the project, initial member and ordered host directories together.
    pub async fn create_with_roots(
        &self,
        name: &str,
        member: Option<(&str, &str)>,
        roots: Option<(&str, &[PathBuf])>,
    ) -> Result<ProjectId> {
        self.create_with_metadata(name, member, roots, &BTreeMap::new())
            .await
    }

    /// Creates a project with its appearance and directories in one transaction.
    pub async fn create_with_metadata(
        &self,
        name: &str,
        member: Option<(&str, &str)>,
        roots: Option<(&str, &[PathBuf])>,
        metadata: &BTreeMap<String, String>,
    ) -> Result<ProjectId> {
        ensure!(!name.trim().is_empty(), "enter a project name");
        let id = Uuid::new_v4().to_string();
        let mut tx = self.pool.begin_immediate().await?;
        sqlx::query("INSERT INTO projects SELECT ?,?,COALESCE(MAX(position),0)+1,? FROM projects")
            .bind(&id)
            .bind(name.trim())
            .bind(serde_json::to_string(metadata)?)
            .execute(&mut *tx)
            .await?;
        if let Some((source, session)) = member {
            write_member(&mut tx, source, session, Some(&id)).await?;
        }
        let id = ProjectId(id);
        if let Some((host, paths)) = roots {
            Self::write_roots(&mut tx, &id, host, paths).await?;
        }
        tx.commit().await?;
        Ok(id)
    }

    /// Applies only the editor's changes, retaining other hosts and imported metadata.
    pub async fn update_details(
        &self,
        id: &ProjectId,
        name: Option<&str>,
        roots: Option<(&str, &[PathBuf])>,
        metadata: &BTreeMap<String, String>,
    ) -> Result<()> {
        let name = name.map(str::trim);
        ensure!(name != Some(""), "enter a project name");
        let mut tx = self.pool.begin_immediate().await?;
        let changed = sqlx::query(
            "UPDATE projects SET name=COALESCE(?,name),metadata=json_patch(metadata,?) WHERE id=?",
        )
        .bind(name)
        .bind(serde_json::to_string(metadata)?)
        .bind(&id.0)
        .execute(&mut *tx)
        .await?;
        ensure!(changed.rows_affected() == 1, "project was deleted");
        if let Some((host, paths)) = roots {
            Self::write_roots(&mut tx, id, host, paths).await?;
        }
        tx.commit().await?;
        Ok(())
    }

    pub async fn rename(&self, id: &ProjectId, name: &str) -> Result<()> {
        ensure!(!name.trim().is_empty(), "enter a project name");
        let changed = sqlx::query("UPDATE projects SET name=? WHERE id=?")
            .bind(name.trim())
            .bind(&id.0)
            .execute(&self.pool)
            .await?;
        ensure!(changed.rows_affected() == 1, "project was deleted");
        Ok(())
    }

    /// Updates the display color without overwriting imported project metadata.
    pub async fn set_color(&self, id: &ProjectId, color: &str) -> Result<()> {
        let changed = sqlx::query(r#"UPDATE projects SET metadata=json_set(metadata, '$."appearance.color"', ?) WHERE id=?"#)
            .bind(color)
            .bind(&id.0)
            .execute(&self.pool)
            .await?;
        ensure!(changed.rows_affected() == 1, "project was deleted");
        Ok(())
    }

    /// Change one directory without overwriting edits to other rows or hosts.
    pub async fn edit_root(
        &self,
        id: &ProjectId,
        host: &str,
        original: Option<(usize, &Path)>,
        replacement: Option<&Path>,
    ) -> Result<Vec<PathBuf>> {
        let mut tx = self.pool.begin_immediate().await?;
        let stored: Option<String> =
            sqlx::query_scalar("SELECT paths FROM roots WHERE project=? AND host=?")
                .bind(&id.0)
                .bind(host)
                .fetch_optional(&mut *tx)
                .await?;
        let mut paths: Vec<PathBuf> = serde_json::from_str(stored.as_deref().unwrap_or("[]"))?;
        if let Some((index, expected)) = original {
            ensure!(
                paths.get(index).is_some_and(|path| path == expected),
                "This directory changed in another window. Reopen project settings and try again."
            );
            if let Some(path) = replacement {
                paths[index] = path.to_owned();
            } else {
                paths.remove(index);
            }
        } else if let Some(path) = replacement {
            paths.push(path.to_owned());
        }
        Self::write_roots(&mut tx, id, host, &paths).await?;
        tx.commit().await?;
        Ok(paths)
    }

    pub async fn set_roots(&self, id: &ProjectId, host: &str, paths: &[PathBuf]) -> Result<()> {
        let mut tx = self.pool.begin_immediate().await?;
        Self::write_roots(&mut tx, id, host, paths).await?;
        tx.commit().await?;
        Ok(())
    }

    async fn write_roots(
        tx: &mut Transaction<'_, Sqlite>,
        id: &ProjectId,
        host: &str,
        paths: &[PathBuf],
    ) -> Result<()> {
        if paths.is_empty() {
            sqlx::query("DELETE FROM roots WHERE project=? AND host=?")
                .bind(&id.0)
                .bind(host)
                .execute(&mut **tx)
                .await?;
        } else {
            sqlx::query("INSERT INTO roots(project,host,paths) VALUES (?,?,?) ON CONFLICT(project,host) DO UPDATE SET paths=excluded.paths")
                .bind(&id.0).bind(host).bind(serde_json::to_string(paths)?).execute(&mut **tx).await?;
        }
        Ok(())
    }

    /// Save the whole visible order, including any desktop grouping. Refuse to
    /// overwrite a move, creation or deletion made since the list was loaded.
    pub async fn reorder(&self, expected: &[String], ordered: &[String]) -> Result<()> {
        let mut tx = self.pool.begin_immediate().await?;
        let current: Vec<String> =
            sqlx::query_scalar("SELECT id FROM projects ORDER BY position,id")
                .fetch_all(&mut *tx)
                .await?;
        ensure!(
            current == expected,
            "Projects changed in another window. Try moving the project again."
        );
        let mut remaining: std::collections::HashSet<_> = current.iter().collect();
        ensure!(
            ordered.len() == current.len() && ordered.iter().all(|id| remaining.remove(id)),
            "invalid project order"
        );
        for (index, id) in ordered.iter().enumerate() {
            sqlx::query("UPDATE projects SET position=? WHERE id=?")
                .bind(i64::try_from(index)? + 1)
                .bind(id)
                .execute(&mut *tx)
                .await?;
        }
        tx.commit().await?;
        Ok(())
    }

    pub async fn shift(&self, id: &ProjectId, change: OrderChange) -> Result<()> {
        let mut tx = self.pool.begin_immediate().await?;
        let rows: Vec<(String, i64)> =
            sqlx::query_as("SELECT id,position FROM projects ORDER BY position,id")
                .fetch_all(&mut *tx)
                .await?;
        let index = rows
            .iter()
            .position(|(key, _)| key == &id.0)
            .context("project was deleted")?;
        let other = match change {
            OrderChange::Earlier => index.checked_sub(1),
            OrderChange::Later => Some(index + 1),
        };
        if let Some((peer, position)) = other.and_then(|i| rows.get(i)) {
            sqlx::query(
                "UPDATE projects SET position = CASE id WHEN ? THEN ? ELSE ? END WHERE id IN (?,?)",
            )
            .bind(&id.0)
            .bind(position)
            .bind(rows[index].1)
            .bind(&id.0)
            .bind(peer)
            .execute(&mut *tx)
            .await?;
        }
        tx.commit().await?;
        Ok(())
    }

    pub async fn delete(&self, id: &ProjectId) -> Result<()> {
        sqlx::query("DELETE FROM projects WHERE id=?")
            .bind(&id.0)
            .execute(&self.pool)
            .await?;
        Ok(())
    }

    pub async fn members(&self, project: &ProjectId, source: &str) -> Result<Vec<String>> {
        Ok(sqlx::query_scalar(
            "SELECT session FROM members WHERE project=? AND source=? ORDER BY session",
        )
        .bind(&project.0)
        .bind(source)
        .fetch_all(&self.pool)
        .await?)
    }

    pub async fn membership(&self, source: &str, session: &str) -> Result<Option<ProjectId>> {
        Ok(
            sqlx::query_scalar("SELECT project FROM members WHERE source=? AND session=?")
                .bind(source)
                .bind(session)
                .fetch_optional(&self.pool)
                .await?
                .map(ProjectId),
        )
    }

    pub async fn assign(
        &self,
        source: &str,
        session: &str,
        project: Option<&ProjectId>,
    ) -> Result<()> {
        let mut tx = self.pool.begin_immediate().await?;
        write_member(&mut tx, source, session, project.map(|p| p.0.as_str())).await?;
        tx.commit().await?;
        Ok(())
    }

    /// Transfer an unsent draft across harnesses without losing a concurrent reassignment.
    pub async fn transfer(
        &self,
        old: (&str, &str),
        new: (&str, &str),
        project: &ProjectId,
    ) -> Result<()> {
        let mut tx = self.pool.begin_immediate().await?;
        write_member(&mut tx, new.0, new.1, Some(&project.0)).await?;
        sqlx::query("DELETE FROM members WHERE source=? AND session=? AND project=?")
            .bind(old.0)
            .bind(old.1)
            .bind(&project.0)
            .execute(&mut *tx)
            .await?;
        tx.commit().await?;
        Ok(())
    }

    pub async fn inherit(&self, source: &str, parent: &str, child: &str) -> Result<()> {
        sqlx::query("INSERT OR IGNORE INTO members(source,session,project) SELECT source,?,project FROM members WHERE source=? AND session=?")
            .bind(child).bind(source).bind(parent).execute(&self.pool).await?;
        Ok(())
    }
}

async fn write_member(
    tx: &mut Transaction<'_, Sqlite>,
    source: &str,
    session: &str,
    project: Option<&str>,
) -> Result<()> {
    // Explicit edits take precedence even when the legacy importer runs later.
    sqlx::query("INSERT OR IGNORE INTO imported_members VALUES (?,?)")
        .bind(source)
        .bind(session)
        .execute(&mut **tx)
        .await?;
    if let Some(id) = project {
        sqlx::query("INSERT INTO members VALUES (?,?,?) ON CONFLICT(source,session) DO UPDATE SET project=excluded.project")
            .bind(source).bind(session).bind(id).execute(&mut **tx).await?;
    } else {
        sqlx::query("DELETE FROM members WHERE source=? AND session=?")
            .bind(source)
            .bind(session)
            .execute(&mut **tx)
            .await?;
    }
    Ok(())
}

#[cfg(test)]
mod tests;
