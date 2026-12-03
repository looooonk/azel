use super::*;

#[derive(Default, Clone, Debug)]
pub struct LegacyProject {
    pub native_id: String,
    pub name: String,
    pub metadata: BTreeMap<String, String>,
    pub roots: Vec<PathBuf>,
    /// Pairs of source identity and native session ID.
    pub members: Vec<(String, String)>,
}

#[derive(Default, Debug, PartialEq, Eq)]
pub struct ImportCounts {
    pub projects: usize,
    pub sessions: usize,
}

impl Catalog {
    /// Publish a fully read snapshot atomically. The ledger outlives deletions.
    pub async fn import(
        &self,
        source: &str,
        host: &str,
        snapshot: &[LegacyProject],
    ) -> Result<ImportCounts> {
        let mut tx = self.pool.begin_immediate().await?;
        let mut counts = ImportCounts::default();
        for legacy in snapshot {
            let existing: Option<String> = sqlx::query_scalar(
                "SELECT local FROM imported_projects WHERE source=? AND native=?",
            )
            .bind(source)
            .bind(&legacy.native_id)
            .fetch_optional(&mut *tx)
            .await?;
            let id = if let Some(existing) = existing {
                existing
            } else {
                let id = Uuid::new_v4().to_string();
                sqlx::query(
                    "INSERT INTO projects SELECT ?,?,COALESCE(MAX(position),0)+1,? FROM projects",
                )
                .bind(&id)
                .bind(&legacy.name)
                .bind(serde_json::to_string(&legacy.metadata)?)
                .execute(&mut *tx)
                .await?;
                if !legacy.roots.is_empty() {
                    sqlx::query("INSERT INTO roots VALUES (?,?,?)")
                        .bind(&id)
                        .bind(host)
                        .bind(serde_json::to_string(&legacy.roots)?)
                        .execute(&mut *tx)
                        .await?;
                }
                sqlx::query("INSERT INTO imported_projects VALUES (?,?,?)")
                    .bind(source)
                    .bind(&legacy.native_id)
                    .bind(&id)
                    .execute(&mut *tx)
                    .await?;
                counts.projects += 1;
                id
            };
            for (owner, session) in &legacy.members {
                let first = sqlx::query("INSERT OR IGNORE INTO imported_members VALUES (?,?)")
                    .bind(owner)
                    .bind(session)
                    .execute(&mut *tx)
                    .await?
                    .rows_affected()
                    == 1;
                if first {
                    counts.sessions += sqlx::query(
                        "INSERT OR IGNORE INTO members SELECT ?,?,id FROM projects WHERE id=?",
                    )
                    .bind(owner)
                    .bind(session)
                    .bind(&id)
                    .execute(&mut *tx)
                    .await?
                    .rows_affected() as usize;
                }
            }
        }
        tx.commit().await?;
        Ok(counts)
    }
}
