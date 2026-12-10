//! Azel's own records of Antigravity conversations, kept apart from
//! Antigravity's files in `~/.gemini`.
//!
//! Antigravity does not remember a conversation's model or thinking level
//! when it is reopened, so Azel keeps what the user chose for each one and
//! applies it again. The store also marks which conversations Azel started
//! or opened, holds archive state, and holds the defaults for new
//! conversations. Every Azel window shares the file: reads take the latest
//! file, and edits apply one change to it under a lock.

use crate::catalog::is_gemini_model;
use azel_antigravity::ToolPermissions;
use serde::Deserialize;
use serde::Serialize;
use std::collections::BTreeMap;
use std::collections::BTreeSet;
use std::io;
use std::path::PathBuf;

/// The settings of an Antigravity conversation, as config-option values.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct AntigravitySettings {
    /// The `model` option's value, such as `gemini-4-hydrogen`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// The `thought_level` option's value, such as `medium`.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thought_level: Option<String>,
    /// The ACP mode, or [`Self::FULL_ACCESS`] for the process-wide override.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub mode: Option<String>,
}

impl AntigravitySettings {
    /// Full Access uses a process flag, while all other modes are ACP session options.
    pub const FULL_ACCESS: &'static str = "bypassPermissions";

    pub(crate) fn tool_permissions(&self) -> ToolPermissions {
        match self.mode.as_deref() {
            Some(Self::FULL_ACCESS) => ToolPermissions::FullAccess,
            _ => ToolPermissions::Configured,
        }
    }

    /// These settings without a model Azel does not offer, such as a Claude
    /// model chosen before Azel offered only Gemini models.
    fn gemini_only(mut self) -> Self {
        self.model = self.model.filter(|model| is_gemini_model(model));
        self
    }

    /// These settings with `update`'s choices on top.
    pub fn merged(&self, update: &AntigravitySettings) -> AntigravitySettings {
        AntigravitySettings {
            model: update.model.clone().or_else(|| self.model.clone()),
            thought_level: update
                .thought_level
                .clone()
                .or_else(|| self.thought_level.clone()),
            mode: update.mode.clone().or_else(|| self.mode.clone()),
        }
    }
}

/// What Azel remembers about one conversation.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct SessionRecord {
    #[serde(flatten)]
    pub(crate) settings: AntigravitySettings,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub(crate) additional_dirs: Vec<PathBuf>,
}

#[derive(Debug, Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
struct Records {
    #[serde(default)]
    defaults: AntigravitySettings,
    #[serde(default)]
    sessions: BTreeMap<String, SessionRecord>,
    #[serde(default)]
    archived: BTreeSet<String>,
    // A window on a newer version can write records this one does not know.
    #[serde(flatten)]
    extra: BTreeMap<String, serde_json::Value>,
}

/// The store file `antigravity-sessions.json` under Azel's home.
#[derive(Debug, Clone)]
pub(crate) struct Store {
    path: Option<PathBuf>,
    records: Records,
}

impl Store {
    pub(crate) fn load(path: PathBuf) -> Self {
        let mut store = Self {
            path: Some(path),
            records: Records::default(),
        };
        store.refresh();
        store
    }

    /// A store that is never written, for tests.
    #[cfg(test)]
    pub(crate) fn in_memory() -> Self {
        Self {
            path: None,
            records: Records::default(),
        }
    }

    /// Takes the latest file, which another window may have changed.
    pub(crate) fn refresh(&mut self) {
        let Some(path) = &self.path else {
            return;
        };
        match read(path) {
            Ok(records) => self.records = records,
            Err(error) => tracing::warn!("could not read the Antigravity session store: {error}"),
        }
    }

    /// The settings new conversations start with.
    pub(crate) fn defaults(&self) -> AntigravitySettings {
        self.records.defaults.clone().gemini_only()
    }

    /// A conversation's settings: the defaults with its own choices on top.
    /// Neither brings a model Azel does not offer, so an old choice of one
    /// never hides a saved Gemini model.
    pub(crate) fn settings(&self, id: &str) -> Option<AntigravitySettings> {
        let own = self.session(id)?.settings.clone().gemini_only();
        Some(self.defaults().merged(&own))
    }

    pub(crate) fn session(&self, id: &str) -> Option<&SessionRecord> {
        self.records.sessions.get(id)
    }

    pub(crate) fn is_archived(&self, id: &str) -> bool {
        self.records.archived.contains(id)
    }

    pub(crate) fn merge_defaults(&mut self, update: &AntigravitySettings) -> io::Result<()> {
        self.edit(|records| {
            let mut defaults = records.defaults.merged(update);
            // A per-chat Full Access selection must not elevate other chats. The Mac app
            // sends its own explicit permission choice when it starts each new chat.
            if update.tool_permissions() == ToolPermissions::FullAccess {
                defaults.mode.clone_from(&records.defaults.mode);
            }
            records.defaults = defaults;
        })
    }

    /// Records a conversation Azel started or opened, with its settings.
    pub(crate) fn update_session(
        &mut self,
        id: &str,
        update: impl FnOnce(&mut SessionRecord),
    ) -> io::Result<()> {
        self.edit(|records| update(records.sessions.entry(id.to_string()).or_default()))
    }

    pub(crate) fn set_archived(&mut self, id: &str, archived: bool) -> io::Result<()> {
        self.edit(|records| {
            if archived {
                records.archived.insert(id.to_string());
            } else {
                records.archived.remove(id);
            }
        })
    }

    pub(crate) fn forget(&mut self, id: &str) -> io::Result<()> {
        self.edit(|records| {
            records.sessions.remove(id);
            records.archived.remove(id);
        })
    }

    // Reads under the writer lock so an edit changes the latest file. A
    // damaged file is set aside, not overwritten.
    fn edit(&mut self, update: impl FnOnce(&mut Records)) -> io::Result<()> {
        let Some(path) = self.path.clone() else {
            update(&mut self.records);
            return Ok(());
        };
        if let Some(parent) = path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let lock = std::fs::OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(path.with_extension("json.lock"))?;
        lock.lock()?;
        let mut latest = match read(&path) {
            Ok(records) => records,
            Err(error) if error.kind() == io::ErrorKind::InvalidData => {
                let damaged = path.with_extension(format!("json.damaged-{}", uuid::Uuid::new_v4()));
                std::fs::copy(&path, &damaged)?;
                tracing::warn!(
                    "the Antigravity session store was damaged ({error}); kept it as {}",
                    damaged.display()
                );
                self.records.clone()
            }
            Err(error) => return Err(error),
        };
        update(&mut latest);
        let staging = path.with_extension(format!("{}.tmp", uuid::Uuid::new_v4()));
        std::fs::write(&staging, serde_json::to_vec_pretty(&latest)?)?;
        if let Err(error) = std::fs::rename(&staging, &path) {
            let _ = std::fs::remove_file(staging);
            return Err(error);
        }
        self.records = latest;
        Ok(())
    }
}

fn read(path: &std::path::Path) -> io::Result<Records> {
    match std::fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes).map_err(io::Error::from),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Records::default()),
        Err(error) => Err(error),
    }
}

#[cfg(test)]
#[path = "store_tests.rs"]
mod tests;
