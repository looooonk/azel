//! Matching key strokes against configured chords, and the function-key dispatch tokens.

use super::FIRST_DISPATCH_FUNCTION_KEY;
use super::KEY_CHORD_TIMEOUT;
use super::KeymapContextSet;
use super::LAST_DISPATCH_FUNCTION_KEY;
use super::RuntimeChordKeymap;
use crate::key_hint::KeyBinding;
use crate::keymap::RuntimeKeymap;
use crate::keymap::bindings::KeymapActionId;
use crate::keymap::bindings::KeymapContext;
use crate::keymap::bindings::keymap_action_ids;
use crate::keymap::bindings::push_binding_for_action;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;
use tokio::time::Instant;

/// Outcome of routing one physical key through the chord state machine.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum KeyChordMatch {
    PassThrough,
    Pending(KeyBinding),
    Completed(KeyEvent),
    Cancelled,
    Ignored,
}

#[derive(Clone, Copy, Debug)]
pub(super) struct PendingChord {
    // Persistent leader menus have no deadline.
    started_at: Option<Instant>,
    prefix: KeyBinding,
    contexts: KeymapContextSet,
}

/// Tracks one pending chord or leader menu without buffering ordinary input.
#[derive(Clone, Debug, Default)]
pub(crate) struct KeyChordMatcher {
    pending: Option<PendingChord>,
}

impl KeyChordMatcher {
    pub(crate) fn is_pending(&self) -> bool {
        self.pending.is_some()
    }

    /// Derive one presentation for the pending chord from the matcher that owns it.
    pub(crate) fn pending_hint_items(
        &self,
        keymap: &RuntimeChordKeymap,
        width: u16,
    ) -> Option<Vec<(String, String)>> {
        let pending = self.pending?;
        let mut items = vec![(pending.prefix.display_label(), "then".to_string())];
        for binding in keymap
            .bindings
            .iter()
            .filter(|binding| {
                let (code, modifiers) = binding.chord.completion.parts();
                keymap
                    .binding_for_completion(
                        pending.prefix,
                        KeyEvent::new(code, modifiers),
                        pending.contexts,
                    )
                    .is_some_and(|active| std::ptr::eq(active, *binding))
            })
            .take(/*n*/ 6)
        {
            let label = match binding.action.action {
                "open_presets" if pending.started_at.is_none() => "presets",
                "focus_activity" => "activity",
                "find_transcript" => "find",
                "open_warnings" => "warnings",
                action => action,
            };
            items.push((
                binding.chord.completion.display_label(),
                label.replace('_', " "),
            ));
        }
        items.push(("esc".to_string(), "cancel".to_string()));
        if crate::key_hint::footer_hint_items_line(&items).width() > usize::from(width) {
            let compact: Vec<_> = items[1..]
                .iter()
                .map(|(key, action)| {
                    let action = match action.as_str() {
                        "activity" => "inspect",
                        action => action,
                    };
                    (key.clone(), action.to_string())
                })
                .collect();
            let mut fitting = Vec::new();
            for item in compact {
                fitting.push(item);
                if crate::key_hint::footer_hint_items_line(&fitting).width() > usize::from(width) {
                    fitting.pop();
                }
            }
            return Some(fitting);
        }
        Some(items)
    }

    pub(crate) fn cancel(&mut self) -> bool {
        self.pending.take().is_some()
    }

    pub(crate) fn expire(&mut self, contexts: KeymapContextSet) -> bool {
        if self.pending.is_some_and(|pending| {
            pending.contexts != contexts
                || pending
                    .started_at
                    .is_some_and(|started_at| started_at.elapsed() >= KEY_CHORD_TIMEOUT)
        }) {
            self.pending = None;
            return true;
        }
        false
    }

    pub(crate) fn advance(
        &mut self,
        key_event: KeyEvent,
        keymap: &RuntimeChordKeymap,
        contexts: KeymapContextSet,
    ) -> KeyChordMatch {
        if is_dispatch_token_event(key_event) {
            return KeyChordMatch::Ignored;
        }

        self.expire(contexts);

        if self.pending.is_some() && key_event.kind != KeyEventKind::Press {
            return KeyChordMatch::Ignored;
        }
        if key_event.kind != KeyEventKind::Press {
            return KeyChordMatch::PassThrough;
        }

        if let Some(pending) = self.pending.take() {
            if crate::key_hint::plain(KeyCode::Esc).is_press(key_event)
                || (pending.started_at.is_none() && chord_stroke_matches(pending.prefix, key_event))
            {
                return KeyChordMatch::Cancelled;
            }
            if let Some(binding) =
                keymap.binding_for_completion(pending.prefix, key_event, contexts)
            {
                let Some(dispatch_event) = dispatch_event(binding.action) else {
                    return KeyChordMatch::Ignored;
                };
                return KeyChordMatch::Completed(dispatch_event);
            }
        }

        if let Some(prefix) = keymap
            .bindings
            .iter()
            .find(|binding| {
                contexts.contains_action(binding.action)
                    && chord_stroke_matches(binding.chord.prefix, key_event)
            })
            .map(|binding| binding.chord.prefix)
        {
            let persistent = keymap.bindings.iter().any(|binding| {
                binding.chord.prefix == prefix
                    && contexts.contains_action(binding.action)
                    && (binding.is_leader()
                        || (keymap.leader.contains(&prefix)
                            && contexts.contains(KeymapContext::Global)
                            && !contexts.contains(KeymapContext::List)
                            && binding.action.context.overlaps(KeymapContext::Global)))
            });
            self.pending = Some(PendingChord {
                started_at: (!persistent).then(Instant::now),
                prefix,
                contexts,
            });
            return KeyChordMatch::Pending(prefix);
        }

        KeyChordMatch::PassThrough
    }
}

pub(in crate::keymap) fn install_dispatch_bindings(
    keymap: &mut RuntimeKeymap,
) -> Result<(), String> {
    let actions = keymap
        .chords
        .bindings
        .iter()
        .map(|binding| binding.action)
        .collect::<std::collections::HashSet<_>>();
    for action in actions {
        let binding = dispatch_binding(action).ok_or_else(|| {
            format!(
                "Cannot dispatch `{}`: the keymap action inventory exceeds {} internal tokens.",
                action.config_path(),
                LAST_DISPATCH_FUNCTION_KEY - FIRST_DISPATCH_FUNCTION_KEY + 1,
            )
        })?;
        if !push_binding_for_action(keymap, action, binding) {
            return Err(format!(
                "Cannot dispatch unknown keymap action `{}`.",
                action.config_path()
            ));
        }
    }
    Ok(())
}

pub(crate) fn dispatch_binding(action: KeymapActionId) -> Option<KeyBinding> {
    let index = keymap_action_ids().position(|candidate| candidate == action)?;
    let function_key = FIRST_DISPATCH_FUNCTION_KEY.checked_add(u8::try_from(index).ok()?)?;
    Some(KeyBinding::new(
        KeyCode::F(function_key),
        KeyModifiers::NONE,
    ))
}

pub(crate) fn dispatch_event(action: KeymapActionId) -> Option<KeyEvent> {
    let (code, modifiers) = dispatch_binding(action)?.parts();
    Some(KeyEvent::new(code, modifiers))
}

pub(crate) fn is_dispatch_token(binding: KeyBinding) -> bool {
    matches!(
        binding.parts(),
        (
            KeyCode::F(FIRST_DISPATCH_FUNCTION_KEY..=LAST_DISPATCH_FUNCTION_KEY),
            _
        )
    )
}

pub(crate) fn is_dispatch_token_event(event: KeyEvent) -> bool {
    matches!(
        event.code,
        KeyCode::F(FIRST_DISPATCH_FUNCTION_KEY..=LAST_DISPATCH_FUNCTION_KEY)
    )
}

pub(crate) fn chord_stroke_matches(binding: KeyBinding, key_event: KeyEvent) -> bool {
    let ctrl_slash = crate::key_hint::ctrl(KeyCode::Char('/'));
    let ctrl_seven = crate::key_hint::ctrl(KeyCode::Char('7'));

    binding.is_press(key_event)
        || binding.parts() == ctrl_slash.parts() && ctrl_seven.is_press(key_event)
        || binding.parts() == ctrl_seven.parts() && ctrl_slash.is_press(key_event)
}
