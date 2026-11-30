//! Validation of configured chords against each other and against reserved strokes.

use super::LIST_RESERVED_BINDINGS;
use super::RuntimeChordBinding;
use crate::key_hint::KeyBinding;
use crate::key_hint::ctrl;
use crate::keymap::MAIN_RESERVED_BINDINGS;
use crate::keymap::RuntimeKeymap;
use crate::keymap::TRANSCRIPT_BACKTRACK_RESERVED_BINDINGS;
use crate::keymap::bindings::KeymapActionId;
use crate::keymap::bindings::KeymapContext;
use crate::keymap::bindings::configured_binding_for_action;
use crate::keymap::runtime_action_bindings;
use codex_config::types::KeybindingsSpec;
use codex_config::types::TuiKeymap;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyModifiers;

pub(super) fn effective_configured_binding(
    keymap: &TuiKeymap,
    action: KeymapActionId,
) -> Option<&KeybindingsSpec> {
    if let Some(configured) = configured_binding_for_action(keymap, action)?.as_ref() {
        return Some(configured);
    }
    if action.context != KeymapContext::Composer {
        return None;
    }
    match action.action {
        "submit" => keymap.global.submit.as_ref(),
        "queue" => keymap.global.queue.as_ref(),
        "toggle_shortcuts" => keymap.global.toggle_shortcuts.as_ref(),
        _ => None,
    }
}

pub(crate) fn normalize_chord_binding(binding: KeyBinding) -> KeyBinding {
    let (key, modifiers) = binding.normalized_parts();
    let binding = KeyBinding::new(key, modifiers);
    if binding.parts() == crate::key_hint::ctrl(KeyCode::Char('7')).parts() {
        crate::key_hint::ctrl(KeyCode::Char('/'))
    } else {
        binding
    }
}

/// Reject chords that would shadow an active single binding or fixed shortcut.
pub(in crate::keymap) fn validate_chord_conflicts(keymap: &RuntimeKeymap) -> Result<(), String> {
    for (index, binding) in keymap.chords.bindings.iter().enumerate() {
        validate_binding_shape(binding)?;
        validate_reserved_strokes(binding)?;
        if binding.chord.completion == binding.chord.prefix
            && ((keymap.chords.leader.contains(&binding.chord.prefix)
                && binding.action.context.overlaps(KeymapContext::Global))
                || keymap.chords.bindings.iter().any(|leader| {
                    leader.is_leader()
                        && leader.chord.prefix == binding.chord.prefix
                        && leader.overlaps(binding.action)
                }))
        {
            return Err(format!(
                "Ambiguous `{}` = `{}`: repeating the leader is reserved for cancellation.",
                binding.action.config_path(),
                binding.spec,
            ));
        }

        if let Some(conflict) = runtime_action_bindings(keymap)
            .filter(|candidate| binding.overlaps(candidate.id))
            .find(|candidate| {
                candidate.bindings.iter().any(|single| {
                    normalize_chord_binding(*single).parts() == binding.chord.prefix.parts()
                })
            })
        {
            return Err(format!(
                "Ambiguous `{}` = `{}`: its prefix shadows `{}`. \
Unbind or remap the existing shortcut before using it as a chord prefix.",
                binding.action.config_path(),
                binding.spec,
                conflict.id.config_path(),
            ));
        }

        for previous in &keymap.chords.bindings[..index] {
            if previous.action != binding.action
                && (previous.overlaps(binding.action) || binding.overlaps(previous.action))
                && previous.chord == binding.chord
                && !matches!(
                    (
                        (previous.action.context, previous.action.action),
                        (binding.action.context, binding.action.action),
                    ),
                    (
                        (KeymapContext::Global, "find_transcript"),
                        (KeymapContext::Pager, "find")
                    ) | (
                        (KeymapContext::Pager, "find"),
                        (KeymapContext::Global, "find_transcript")
                    )
                )
            {
                return Err(format!(
                    "Ambiguous `{}` = `{}`: the same chord is already assigned to `{}`. \
Choose a unique chord and retry.",
                    binding.action.config_path(),
                    binding.spec,
                    previous.action.config_path(),
                ));
            }
        }
    }

    Ok(())
}

pub(super) fn validate_binding_shape(binding: &RuntimeChordBinding) -> Result<(), String> {
    let path = binding.action.config_path();
    let (prefix_key, prefix_modifiers) = binding.chord.prefix.parts();

    if matches!(prefix_key, KeyCode::Char(_))
        && crate::key_hint::is_altgr(prefix_modifiers)
        && !binding.action.context.allows_plain_chord_prefix()
    {
        return Err(format!(
            "Invalid `{path}` = `{}`: a ctrl-alt character prefix may be AltGr text input on \
Windows. Choose a different chord and retry.",
            binding.spec
        ));
    }

    if matches!(prefix_key, KeyCode::Char(_))
        && crate::key_hint::is_plain_text_key_event(KeyEvent::new(prefix_key, prefix_modifiers))
        && !binding.action.context.allows_plain_chord_prefix()
        && binding.action.context != KeymapContext::Agents
    {
        return Err(format!(
            "Invalid `{path}` = `{}`: a chord prefix outside Vim or the command center must use ctrl, \
alt, super, or a non-character key so ordinary text input is not intercepted.",
            binding.spec
        ));
    }

    Ok(())
}

pub(super) fn validate_reserved_strokes(binding: &RuntimeChordBinding) -> Result<(), String> {
    let path = binding.action.config_path();
    let strokes = [
        binding.chord.prefix.parts(),
        binding.chord.completion.parts(),
    ];

    if strokes.contains(&(KeyCode::Esc, KeyModifiers::NONE)) {
        return Err(format!(
            "Ambiguous `{path}` = `{}`: plain `esc` is reserved for cancelling a pending chord.",
            binding.spec
        ));
    }

    if binding.action.context == KeymapContext::Agents
        && binding.chord.prefix.parts() == (KeyCode::Backspace, KeyModifiers::NONE)
    {
        return Err(format!(
            "Invalid `{path}` = `{}`: `backspace` is reserved for editing task input.",
            binding.spec
        ));
    }

    #[cfg(unix)]
    if strokes.contains(&crate::key_hint::ctrl(KeyCode::Char('z')).parts()) {
        return Err(format!(
            "Ambiguous `{path}` = `{}`: `ctrl-z` is reserved for suspending the terminal on Unix. \
Choose a different chord and retry.",
            binding.spec
        ));
    }

    let reserved = match binding.action.context {
        KeymapContext::Pager => TRANSCRIPT_BACKTRACK_RESERVED_BINDINGS,
        KeymapContext::Global
        | KeymapContext::Chat
        | KeymapContext::Voice
        | KeymapContext::Composer
        | KeymapContext::Editor
        | KeymapContext::VimNormal
        | KeymapContext::VimOperator
        | KeymapContext::VimSearch
        | KeymapContext::VimTextObject => MAIN_RESERVED_BINDINGS,
        KeymapContext::List => LIST_RESERVED_BINDINGS,
        KeymapContext::Agents | KeymapContext::Approval => &LIST_RESERVED_BINDINGS[..1],
    };
    if let Some((reserved_action, _)) = reserved.iter().find(|(_, reserved)| {
        binding.chord.prefix.parts() == reserved.parts()
            || binding.chord.completion.parts() == reserved.parts()
                && (binding.action.context != KeymapContext::List
                    || reserved.parts() == ctrl(KeyCode::Char('c')).parts())
    }) {
        return Err(format!(
            "Ambiguous `{path}` = `{}`: the chord uses the key reserved by \
`{reserved_action}`. Choose a different chord and retry.",
            binding.spec
        ));
    }

    Ok(())
}
