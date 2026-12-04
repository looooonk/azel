//! Where a Claude Code session works.

use codex_utils_absolute_path::AbsolutePathBuf;

/// The directories a session may work in: its working directory, plus any
/// other project roots, which Claude Code is given with `--add-dir`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Workspace {
    cwd: AbsolutePathBuf,
    additional_dirs: Vec<AbsolutePathBuf>,
}

impl Workspace {
    /// A workspace of only the working directory.
    pub fn new(cwd: AbsolutePathBuf) -> Self {
        Self {
            cwd,
            additional_dirs: Vec::new(),
        }
    }

    /// Adds directories the session may also work in, leaving out the
    /// working directory itself and any directory already added.
    #[must_use]
    pub fn with_additional_dirs(mut self, dirs: impl IntoIterator<Item = AbsolutePathBuf>) -> Self {
        for dir in dirs {
            if dir != self.cwd && !self.additional_dirs.contains(&dir) {
                self.additional_dirs.push(dir);
            }
        }
        self
    }

    /// The directory the session's process runs in.
    pub fn cwd(&self) -> &AbsolutePathBuf {
        &self.cwd
    }

    /// The other directories the session may work in.
    pub fn additional_dirs(&self) -> &[AbsolutePathBuf] {
        &self.additional_dirs
    }
}

impl From<AbsolutePathBuf> for Workspace {
    fn from(cwd: AbsolutePathBuf) -> Self {
        Self::new(cwd)
    }
}
