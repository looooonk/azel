use super::ShellState;
use super::slash_commands::SLASH_COMMANDS;
use super::slash_commands::SlashCommandDefinition;
use super::slash_commands::SlashCommandId;
use super::slash_commands::codex_only;
use super::workspace_commands::WorkspaceCommand;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;
use std::ops::Range;

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub(super) struct SlashCommandPopupState {
    query: Option<String>,
    selected: usize,
    dismissed_query: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum SlashCommandPopupKeyResult {
    Unhandled,
    Consumed,
    Submit,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CompletionMode {
    ContinueEditing,
    Submit,
}

pub(super) struct SlashCommandSuggestions {
    query: String,
    token_range: Range<usize>,
    entries: Vec<SlashCommandDefinition>,
    /// Commands the session's harness provides, listed after Azel's own.
    harness: Vec<HarnessCommand>,
    selected: usize,
}

/// A slash command Claude Code provides, such as a skill or plugin command.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(super) struct HarnessCommand {
    /// With the leading slash, such as `/deep-research`.
    pub(super) name: String,
    pub(super) description: String,
}

impl SlashCommandPopupState {
    pub(super) fn reset(&mut self) {
        *self = Self::default();
    }

    fn sync(&mut self, query: &str, entry_count: usize) {
        if self.query.as_deref() != Some(query) {
            self.query = Some(query.to_string());
            self.selected = 0;
            self.dismissed_query = None;
        }
        self.selected = self.selected.min(entry_count.saturating_sub(1));
    }
}

impl SlashCommandSuggestions {
    fn candidate(shell: &ShellState) -> Option<Self> {
        let composer = &shell.composer;
        let text = composer.text();
        let cursor = composer.cursor();
        let before_cursor = text.get(..cursor)?;
        if !text.starts_with('/') || before_cursor.contains('\n') {
            return None;
        }
        let token_end = text.find(char::is_whitespace).unwrap_or(text.len());
        if cursor > token_end {
            return None;
        }
        let query = before_cursor.to_string();
        let mut entries = SLASH_COMMANDS
            .iter()
            .copied()
            .filter(|entry| {
                entry.id() != SlashCommandId::Workspace(WorkspaceCommand::Daemon)
                    || shell.resume_cwd_runtime.daemon_update_available
            })
            .filter(|entry| shell.bridged.is_none() || !codex_only(entry.id()))
            .filter(|definition| definition.names.iter().any(|name| name.starts_with(&query)))
            .collect::<Vec<_>>();
        // Prefer an exact spelling, then canonical prefixes, then alias prefixes.
        entries.sort_by_key(|entry| {
            (
                !entry.names.contains(&query.as_str()),
                !entry.name().starts_with(&query),
            )
        });
        let harness = if shell.bridged.is_some() {
            shell
                .harness_commands
                .iter()
                .filter(|command| command.name.starts_with(&query))
                .filter(|command| {
                    !entries
                        .iter()
                        .any(|entry| entry.names.contains(&command.name.as_str()))
                })
                .cloned()
                .collect()
        } else {
            Vec::new()
        };
        (!entries.is_empty() || !harness.is_empty()).then_some(Self {
            query,
            token_range: 0..token_end,
            entries,
            harness,
            selected: 0,
        })
    }

    #[cfg(test)]
    pub(super) fn entries(&self) -> &[SlashCommandDefinition] {
        &self.entries
    }

    /// Every suggestion as `(name, description, from the harness)`.
    pub(super) fn rows(&self) -> impl Iterator<Item = (&str, &str, bool)> {
        self.entries
            .iter()
            .map(|entry| (entry.name(), entry.description(), false))
            .chain(
                self.harness
                    .iter()
                    .map(|command| (command.name.as_str(), command.description.as_str(), true)),
            )
    }

    pub(super) fn len(&self) -> usize {
        self.entries.len() + self.harness.len()
    }

    pub(super) fn selected(&self) -> usize {
        self.selected
    }

    #[cfg(test)]
    fn selected_definition(&self) -> SlashCommandDefinition {
        self.entries[self.selected]
    }

    fn selected_name(&self) -> &str {
        self.rows()
            .nth(self.selected)
            .map(|(name, _, _)| name)
            .unwrap_or_default()
    }
}

impl ShellState {
    pub(super) fn slash_command_suggestions(&self) -> Option<SlashCommandSuggestions> {
        if !self.composer_owns_focus() {
            return None;
        }
        let mut suggestions = SlashCommandSuggestions::candidate(self)?;
        if self.slash_command_popup.dismissed_query.as_deref() == Some(&suggestions.query) {
            return None;
        }
        if self.slash_command_popup.query.as_deref() == Some(&suggestions.query) {
            suggestions.selected = self
                .slash_command_popup
                .selected
                .min(suggestions.len().saturating_sub(1));
        }
        Some(suggestions)
    }

    pub(super) fn handle_slash_command_popup_key(
        &mut self,
        key: KeyEvent,
    ) -> SlashCommandPopupKeyResult {
        if key.modifiers != KeyModifiers::NONE || !self.composer_owns_focus() {
            return SlashCommandPopupKeyResult::Unhandled;
        }
        let Some(mut suggestions) = SlashCommandSuggestions::candidate(self) else {
            return SlashCommandPopupKeyResult::Unhandled;
        };
        self.slash_command_popup
            .sync(&suggestions.query, suggestions.len());
        if self.slash_command_popup.dismissed_query.as_deref() == Some(&suggestions.query) {
            return SlashCommandPopupKeyResult::Unhandled;
        }
        suggestions.selected = self.slash_command_popup.selected;

        match key.code {
            KeyCode::Up => {
                self.slash_command_popup.selected = self
                    .slash_command_popup
                    .selected
                    .checked_sub(1)
                    .unwrap_or(suggestions.len() - 1);
                SlashCommandPopupKeyResult::Consumed
            }
            KeyCode::Down => {
                self.slash_command_popup.selected =
                    (self.slash_command_popup.selected + 1) % suggestions.len();
                SlashCommandPopupKeyResult::Consumed
            }
            KeyCode::Tab => {
                self.complete_slash_command(&suggestions, CompletionMode::ContinueEditing);
                SlashCommandPopupKeyResult::Consumed
            }
            KeyCode::Enter => {
                self.complete_slash_command(&suggestions, CompletionMode::Submit);
                SlashCommandPopupKeyResult::Submit
            }
            KeyCode::Esc => {
                self.slash_command_popup.dismissed_query = Some(suggestions.query);
                SlashCommandPopupKeyResult::Consumed
            }
            KeyCode::BackTab
            | KeyCode::Backspace
            | KeyCode::Left
            | KeyCode::Right
            | KeyCode::Home
            | KeyCode::End
            | KeyCode::PageUp
            | KeyCode::PageDown
            | KeyCode::Delete
            | KeyCode::Insert
            | KeyCode::F(_)
            | KeyCode::Char(_)
            | KeyCode::Null
            | KeyCode::CapsLock
            | KeyCode::ScrollLock
            | KeyCode::NumLock
            | KeyCode::PrintScreen
            | KeyCode::Pause
            | KeyCode::Menu
            | KeyCode::KeypadBegin
            | KeyCode::Media(_)
            | KeyCode::Modifier(_) => SlashCommandPopupKeyResult::Unhandled,
        }
    }

    fn complete_slash_command(
        &mut self,
        suggestions: &SlashCommandSuggestions,
        mode: CompletionMode,
    ) {
        let command = suggestions.selected_name().to_string();
        let command = command.as_str();
        let suffix = &self.composer.text()[suggestions.token_range.end..];
        let existing_horizontal_space = suffix
            .chars()
            .next()
            .filter(|ch| matches!(ch, ' ' | '\t'))
            .map_or(0, char::len_utf8);
        let add_space = existing_horizontal_space == 0 && mode == CompletionMode::ContinueEditing;
        let mut text = String::with_capacity(command.len() + usize::from(add_space) + suffix.len());
        text.push_str(command);
        if add_space {
            text.push(' ');
        }
        text.push_str(suffix);
        let cursor = command.len() + usize::from(add_space) + existing_horizontal_space;
        self.composer.set_text(text);
        self.composer.set_cursor(cursor);
        self.slash_command_popup.reset();
    }
}

#[cfg(test)]
#[path = "slash_command_popup_tests.rs"]
mod tests;
