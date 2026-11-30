//! Bounded, context-aware two-stroke shortcuts for TUI actions.
//!
//! Single-event bindings remain in the ordinary runtime keymaps. A completed
//! chord becomes an internal function-key token appended to the target action,
//! so existing handlers remain the only action dispatch table.
//! Ordinary chords expire after one second. Shared leader prefixes stay pending until
//! completion or cancellation; both kinds cancel when their active context changes.
//! Symbolic leader expansion is capped before quadratic conflict validation.

use super::RuntimeKeymap;
use super::bindings::KeymapActionId;
use super::bindings::KeymapContext;
use super::bindings::keymap_action_ids;
use super::parse_keybinding;
use super::runtime_action_bindings;
use crate::key_hint::KeyBinding;
use crate::key_hint::ctrl;
use codex_config::types::KeybindingsSpec;
use codex_config::types::TuiKeymap;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use std::time::Duration;

mod matcher;
mod validation;
pub(crate) use matcher::KeyChordMatch;
pub(crate) use matcher::KeyChordMatcher;
pub(crate) use matcher::chord_stroke_matches;
pub(crate) use matcher::dispatch_binding;
pub(super) use matcher::install_dispatch_bindings;
pub(crate) use matcher::is_dispatch_token;
use validation::effective_configured_binding;
pub(crate) use validation::normalize_chord_binding;
pub(super) use validation::validate_chord_conflicts;

pub(crate) const KEY_CHORD_TIMEOUT: Duration = Duration::from_secs(/*secs*/ 1);

const FIRST_DISPATCH_FUNCTION_KEY: u8 = codex_config::types::MAX_FUNCTION_KEY + 1;
const LAST_DISPATCH_FUNCTION_KEY: u8 = u8::MAX;
const MAX_LEADER_CHORD_BINDINGS: usize = 1024;

pub(super) mod leader_defaults;
const LIST_RESERVED_BINDINGS: &[(&str, KeyBinding)] = &[
    ("cancel", ctrl(KeyCode::Char('c'))),
    ("resume_picker.toggle_transcript", ctrl(KeyCode::Char('t'))),
    ("resume_picker.toggle_expansion", ctrl(KeyCode::Char('e'))),
    ("resume_picker.toggle_density", ctrl(KeyCode::Char('o'))),
];

/// Compact set of keymap contexts that share one active input path.
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(crate) struct KeymapContextSet(u32);

const ACTIVITY_FOCUS: u32 = 1 << 13;
const TRANSCRIPT_CLOSE: u32 = 1 << 15;
const WARNINGS_FOCUS: u32 = 1 << 16;
const VOICE_TOGGLE: u32 = 1 << 17;
const RAW_KEY_CAPTURE: u32 = 1 << 18;
const VOICE_TOGGLE_BLOCKED: u32 = 1 << 19;
const TRANSCRIPT_ACTIONS: u32 = 1 << 20;
const COPY_FOCUS: u32 = 1 << 21;
const ANSWER_EDITOR: u32 = 1 << 22;

const TRANSCRIPT_BROWSING: u32 = 1 << 14;

impl KeymapContextSet {
    pub(crate) const fn new(context: KeymapContext) -> Self {
        Self(context_bit(context))
    }

    /// Activity navigation combines list actions with global focus and Find.
    /// Other global actions remain inactive so existing list remaps keep priority.
    pub(crate) const fn activity() -> Self {
        Self(context_bit(KeymapContext::List) | context_bit(KeymapContext::Global) | ACTIVITY_FOCUS)
    }

    /// Add only the detail-close action to an owned composer path.
    pub(crate) const fn with_transcript_close(self) -> Self {
        Self(self.0 | context_bit(KeymapContext::Pager) | TRANSCRIPT_CLOSE)
    }

    /// Native browsing keeps pager actions and the configured detail toggle active.
    /// Other global actions must not steal keys from the pager.
    pub(crate) const fn browsing() -> Self {
        Self(
            context_bit(KeymapContext::Pager)
                | context_bit(KeymapContext::Global)
                | TRANSCRIPT_BROWSING,
        )
    }

    /// Transcript overlays admit pager bindings plus the explicit selection and Find actions.
    pub(crate) const fn transcript() -> Self {
        Self(
            context_bit(KeymapContext::Pager)
                | context_bit(KeymapContext::Global)
                | TRANSCRIPT_ACTIONS,
        )
    }

    /// Warning pages admit navigation plus their own toggle and copy.
    pub(crate) const fn warnings() -> Self {
        Self(context_bit(KeymapContext::List) | context_bit(KeymapContext::Global) | WARNINGS_FOCUS)
    }

    pub(crate) const fn is_warnings(self) -> bool {
        self.0 & WARNINGS_FOCUS != 0
    }

    pub(crate) const fn raw_key_capture() -> Self {
        Self(RAW_KEY_CAPTURE)
    }

    /// Only function-key voice bindings extend beyond chat; other surfaces own editing keys.
    /// Existing surface bindings and chord prefixes still win.
    pub(crate) fn with_voice_toggle(self, keymap: &RuntimeKeymap) -> Self {
        let voice = KeymapActionId {
            context: KeymapContext::Chat,
            action: "toggle_voice",
        };
        let mut prefixes = keymap
            .chat
            .toggle_voice
            .iter()
            .map(|key| (*key, None))
            .chain(
                keymap
                    .chords
                    .bindings
                    .iter()
                    .filter(|binding| binding.action == voice)
                    .map(|binding| (binding.chord.prefix, Some(binding.chord.completion))),
            );
        // Only the native chat path combines Chat and Global; dialogs can include Chat alone.
        let native_chat =
            self.contains(KeymapContext::Chat) && self.contains(KeymapContext::Global);
        let conflicts = prefixes.any(|(prefix, completion)| {
            (!native_chat && !matches!(prefix.parts().0, KeyCode::F(_)))
                || runtime_action_bindings(keymap).any(|binding| {
                    binding.id != voice
                        && self.contains_action(binding.id)
                        && binding.bindings.iter().any(|key| {
                            normalize_chord_binding(*key) == normalize_chord_binding(prefix)
                        })
                })
                || keymap.chords.bindings.iter().any(|binding| {
                    binding.action != voice
                        && self.contains_action(binding.action)
                        && binding.chord.prefix == normalize_chord_binding(prefix)
                        && completion.is_none_or(|key| key == binding.chord.completion)
                })
        });
        if self.0 & RAW_KEY_CAPTURE != 0 || conflicts {
            Self(self.0 | VOICE_TOGGLE_BLOCKED)
        } else {
            Self(self.0 | VOICE_TOGGLE)
        }
    }

    /// Whether this input path can dispatch the action, including focus-specific exclusions.
    pub(crate) fn contains_action(self, action: KeymapActionId) -> bool {
        if action.context == KeymapContext::Chat && action.action == "open_presets" {
            return self.contains(KeymapContext::Chat)
                && self.contains(KeymapContext::Global)
                && !self.contains(KeymapContext::List);
        }
        if action.context == KeymapContext::Chat && action.action == "toggle_voice" {
            return self.0 & VOICE_TOGGLE_BLOCKED == 0
                && (self.0 & VOICE_TOGGLE != 0 || self.contains(KeymapContext::Chat));
        }
        self.contains(action.context)
            && (self.0 & COPY_FOCUS == 0
                || action.context != KeymapContext::Global
                || action.action == "copy")
            && (self.0 & ANSWER_EDITOR == 0
                || action.context != KeymapContext::Global
                || matches!(action.action, "open_external_editor" | "copy"))
            && (self.0 & ACTIVITY_FOCUS == 0
                || action.context != KeymapContext::Global
                || matches!(
                    action.action,
                    "focus_activity" | "find_transcript" | "select_transcript"
                ))
            && (self.0 & TRANSCRIPT_CLOSE == 0
                || action.context != KeymapContext::Pager
                || action.action == "close_transcript")
            && (self.0 & TRANSCRIPT_BROWSING == 0
                || action.context != KeymapContext::Global
                || matches!(action.action, "open_transcript" | "select_transcript"))
            && (self.0 & TRANSCRIPT_ACTIONS == 0
                || action.context != KeymapContext::Global
                || matches!(action.action, "find_transcript" | "select_transcript"))
            && (!self.is_warnings()
                || action.context != KeymapContext::List
                || action.action != "accept")
            && (!self.is_warnings()
                || action.context != KeymapContext::Global
                || matches!(action.action, "open_warnings" | "copy"))
    }

    pub(crate) const fn answer_editor() -> Self {
        Self(
            context_bit(KeymapContext::Editor)
                | context_bit(KeymapContext::Composer)
                | context_bit(KeymapContext::Global)
                | ANSWER_EDITOR,
        )
    }

    pub(crate) const fn with_copy(self) -> Self {
        Self(self.0 | context_bit(KeymapContext::Global) | COPY_FOCUS)
    }

    pub(crate) const fn with(self, context: KeymapContext) -> Self {
        Self(self.0 | context_bit(context))
    }

    pub(crate) const fn without(self, context: KeymapContext) -> Self {
        Self(self.0 & !context_bit(context))
    }

    pub(crate) const fn contains(self, context: KeymapContext) -> bool {
        self.0 & context_bit(context) != 0
    }
}

const fn context_bit(context: KeymapContext) -> u32 {
    1 << match context {
        KeymapContext::Global => 0,
        KeymapContext::Chat => 1,
        KeymapContext::Composer => 2,
        KeymapContext::Editor => 3,
        KeymapContext::VimNormal => 4,
        KeymapContext::VimOperator => 5,
        KeymapContext::VimTextObject => 6,
        KeymapContext::Pager => 7,
        KeymapContext::List => 8,
        KeymapContext::Approval => 9,
        KeymapContext::Agents => 10,
        KeymapContext::VimSearch => 11,
        KeymapContext::Voice => 12,
    }
}

#[derive(Clone, Copy, Debug, Eq, Hash, PartialEq)]
pub(crate) struct KeyChord {
    pub(crate) prefix: KeyBinding,
    pub(crate) completion: KeyBinding,
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(crate) struct RuntimeChordBinding {
    pub(crate) action: KeymapActionId,
    pub(crate) chord: KeyChord,
    pub(crate) spec: String,
}

impl RuntimeChordBinding {
    fn is_leader(&self) -> bool {
        self.spec.starts_with("leader ")
    }

    /// Transcript selection remains active beside pager actions on native transcript surfaces.
    fn overlaps(&self, action: KeymapActionId) -> bool {
        self.action.overlaps(action)
            || (matches!(
                (self.action.context, self.action.action),
                (KeymapContext::Global, "select_transcript")
            ) || matches!(
                (action.context, action.action),
                (KeymapContext::Global, "select_transcript")
            )) && KeymapContextSet::transcript().contains_action(self.action)
                && KeymapContextSet::transcript().contains_action(action)
            || self.is_leader()
                && [
                    KeymapContextSet::browsing(),
                    KeymapContextSet::new(KeymapContext::Global)
                        .with(KeymapContext::Chat)
                        .with_transcript_close(),
                ]
                .iter()
                .any(|contexts| {
                    contexts.contains_action(self.action) && contexts.contains_action(action)
                })
    }
}

/// Chord bindings plus configured alternatives in declaration order.
#[derive(Clone, Debug, Default)]
pub(crate) struct RuntimeChordKeymap {
    pub(crate) leader: Vec<KeyBinding>,
    pub(crate) bindings: Vec<RuntimeChordBinding>,
    configured_specs: Vec<(KeymapActionId, Vec<String>)>,
}

impl RuntimeChordKeymap {
    pub(super) fn from_config(keymap: &TuiKeymap) -> Result<Self, String> {
        let mut keymap_chords = Self::default();
        let mut leader_bindings = Vec::new();
        for action in keymap_action_ids() {
            let Some(configured) = effective_configured_binding(keymap, action) else {
                continue;
            };
            let mut configured_specs = Vec::new();
            for spec in configured.specs() {
                let raw = spec.as_str();
                if configured_specs.iter().any(|configured| configured == raw) {
                    continue;
                }
                if let Some(completion) = raw.strip_prefix("leader ") {
                    let invalid_binding = || {
                        format!(
                            "Invalid `{}` = `{raw}`. Use `leader` followed by one key, such as \
`leader c`.",
                            action.config_path()
                        )
                    };
                    leader_bindings.push((
                        action,
                        normalize_chord_binding(
                            parse_keybinding(completion).ok_or_else(invalid_binding)?,
                        ),
                        raw.to_string(),
                    ));
                } else if let Some((prefix, completion)) = raw.split_once(' ') {
                    let invalid_binding = || {
                        format!(
                            "Invalid `{}` = `{raw}`. Use a single key such as `ctrl-a` \
or a two-stroke chord such as `ctrl-x ctrl-t`.",
                            action.config_path()
                        )
                    };
                    keymap_chords.bindings.push(RuntimeChordBinding {
                        action,
                        chord: KeyChord {
                            prefix: normalize_chord_binding(
                                parse_keybinding(prefix).ok_or_else(invalid_binding)?,
                            ),
                            completion: normalize_chord_binding(
                                parse_keybinding(completion).ok_or_else(invalid_binding)?,
                            ),
                        },
                        spec: raw.to_string(),
                    });
                }
                configured_specs.push(raw.to_string());
            }
            keymap_chords
                .configured_specs
                .push((action, configured_specs));
        }

        let g = crate::key_hint::plain(KeyCode::Char('g'));
        let jump_top = KeyChord {
            prefix: g,
            completion: g,
        };
        for action in keymap_action_ids().filter(|action| {
            matches!(
                (action.context, action.action),
                (KeymapContext::VimNormal, "jump_top")
                    | (KeymapContext::VimOperator, "motion_jump_top")
            )
        }) {
            if effective_configured_binding(keymap, action).is_some()
                || keymap_chords.bindings.iter().any(|configured| {
                    action.context.overlaps(configured.action.context)
                        && configured.chord == jump_top
                })
                || keymap_action_ids()
                    .filter(|configured| action.context.overlaps(configured.context))
                    .filter_map(|configured| effective_configured_binding(keymap, configured))
                    .flat_map(KeybindingsSpec::specs)
                    .any(|spec| {
                        parse_keybinding(spec.as_str())
                            .is_some_and(|binding| binding.parts() == g.parts())
                    })
            {
                continue;
            }

            keymap_chords.bindings.push(RuntimeChordBinding {
                action,
                chord: jump_top,
                spec: "g g".to_string(),
            });
        }
        super::leader::resolve(keymap, &mut keymap_chords)?;
        let explicit_count = leader_bindings
            .len()
            .saturating_mul(keymap_chords.leader.len());
        if explicit_count > MAX_LEADER_CHORD_BINDINGS {
            return Err(format!(
                "Too many leader shortcut combinations (maximum {MAX_LEADER_CHORD_BINDINGS}). \
Reduce `tui.keymap.global.leader` alternatives or `leader ...` bindings."
            ));
        }
        for (action, completion, spec) in leader_bindings {
            for &prefix in &keymap_chords.leader {
                let chord = KeyChord { prefix, completion };
                if let Some(existing) = keymap_chords
                    .bindings
                    .iter_mut()
                    .find(|existing| existing.action == action && existing.chord == chord)
                {
                    existing.spec.clone_from(&spec);
                } else {
                    keymap_chords.bindings.push(RuntimeChordBinding {
                        action,
                        chord,
                        spec: spec.clone(),
                    });
                }
            }
        }
        Ok(keymap_chords)
    }

    fn binding_for_completion(
        &self,
        prefix: KeyBinding,
        event: KeyEvent,
        contexts: KeymapContextSet,
    ) -> Option<&RuntimeChordBinding> {
        self.bindings
            .iter()
            .filter(|binding| {
                contexts.contains_action(binding.action)
                    && binding.chord.prefix == prefix
                    && chord_stroke_matches(binding.chord.completion, event)
            })
            .min_by_key(|binding| {
                (
                    !(contexts.0 & TRANSCRIPT_CLOSE != 0
                        && binding.action.context == KeymapContext::Pager
                        && binding.action.action == "close_transcript"),
                    !(contexts.0 & TRANSCRIPT_ACTIONS != 0
                        && binding.action.context == KeymapContext::Pager),
                    contexts.is_warnings() && binding.action.context != KeymapContext::List,
                    contexts.is_warnings() && binding.action.context == KeymapContext::Global,
                )
            })
    }

    pub(crate) fn configured_specs(&self, action: KeymapActionId) -> Option<&[String]> {
        self.configured_specs
            .iter()
            .find_map(|(configured_action, specs)| {
                (*configured_action == action).then_some(specs.as_slice())
            })
    }

    /// Return the user's first active configured shortcut without exposing dispatch tokens.
    pub(crate) fn primary_hint(
        &self,
        action: KeymapActionId,
        bindings: &[KeyBinding],
    ) -> Option<crate::key_hint::ShortcutHint> {
        if let Some(hint) = self.configured_specs(action).and_then(|specs| {
            specs.iter().find_map(|spec| {
                if let Some((prefix, completion)) = spec.split_once(' ') {
                    Some(crate::key_hint::ShortcutHint::Chord {
                        prefix: if prefix == "leader" {
                            *self.leader.first()?
                        } else {
                            parse_keybinding(prefix)?
                        },
                        completion: parse_keybinding(completion)?,
                    })
                } else {
                    parse_keybinding(spec)
                        .filter(|configured| {
                            bindings.iter().any(|binding| {
                                binding.normalized_parts() == configured.normalized_parts()
                            })
                        })
                        .map(crate::key_hint::ShortcutHint::Single)
                }
            })
        }) {
            return Some(hint);
        }

        super::primary_binding(bindings)
            .map(crate::key_hint::ShortcutHint::Single)
            .or_else(|| {
                self.bindings
                    .iter()
                    .find(|binding| binding.action == action)
                    .map(|binding| crate::key_hint::ShortcutHint::Chord {
                        prefix: binding.chord.prefix,
                        completion: binding.chord.completion,
                    })
            })
    }
}

#[cfg(test)]
#[path = "chords_tests.rs"]
mod tests;
