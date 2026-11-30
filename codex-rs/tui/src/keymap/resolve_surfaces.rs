//! Resolving the app, chat, and list keymaps from configuration.

use super::AppKeymap;
use super::ApprovalKeymap;
use super::ChatKeymap;
use super::ListKeymap;
use super::RuntimeKeymap;
use super::bindings::KeymapContext;
use super::chords::RuntimeChordKeymap;
use super::configured_bindings_to_preserve;
use super::configured_context_alias_is_used;
use super::configured_context_binding_is_used;
use super::configured_main_surface_alias_is_used;
use super::resolve_bindings;
use super::resolve_new_default_bindings;
use crate::key_hint;
use codex_config::types::TuiKeymap;
use crossterm::event::KeyCode;
use std::sync::Arc;

impl RuntimeKeymap {
    /// Resolves app-wide shortcuts, letting new defaults yield to explicit bindings.
    pub(super) fn resolve_app(
        keymap: &TuiKeymap,
        defaults: &Self,
        chords: &Arc<RuntimeChordKeymap>,
    ) -> Result<AppKeymap, String> {
        let side_toggle_default_is_shadowed = keymap.global.toggle_side_conversation.is_none()
            && ["ctrl-/", "ctrl-7"].into_iter().any(|alias| {
                configured_main_surface_alias_is_used(keymap, alias)
                    || configured_context_alias_is_used(&keymap.list, alias)
                    || configured_context_alias_is_used(&keymap.approval, alias)
            });

        // New activity defaults yield to existing custom keys and chord prefixes.
        let focus_activity_defaults: Vec<_> = defaults
            .app
            .focus_activity
            .iter()
            .copied()
            .filter(|binding| {
                !configured_context_binding_is_used(keymap, *binding)
                    && !chords.bindings.iter().any(|chord| {
                        chord.chord.prefix.normalized_parts() == binding.normalized_parts()
                    })
            })
            .collect();
        // New defaults must not invalidate an existing custom binding or chord prefix.
        let open_warnings_defaults: Vec<_> = defaults
            .app
            .open_warnings
            .iter()
            .copied()
            .filter(|binding| {
                !configured_context_binding_is_used(keymap, *binding)
                    && !chords.bindings.iter().any(|chord| {
                        chord.chord.prefix.normalized_parts() == binding.normalized_parts()
                    })
            })
            .collect();

        let app = AppKeymap {
            open_agents: resolve_bindings(
                keymap.global.open_agents.as_ref(),
                &defaults.app.open_agents,
                "tui.keymap.global.open_agents",
            )?,
            open_transcript: resolve_bindings(
                keymap.global.open_transcript.as_ref(),
                &defaults.app.open_transcript,
                "tui.keymap.global.open_transcript",
            )?,
            find_transcript: resolve_bindings(
                keymap.global.find_transcript.as_ref(),
                &defaults.app.find_transcript,
                "tui.keymap.global.find_transcript",
            )?,
            select_transcript: resolve_bindings(
                keymap.global.select_transcript.as_ref(),
                &defaults.app.select_transcript,
                "tui.keymap.global.select_transcript",
            )?,
            focus_activity: resolve_bindings(
                keymap.global.focus_activity.as_ref(),
                &focus_activity_defaults,
                "tui.keymap.global.focus_activity",
            )?,
            open_warnings: open_warnings_defaults,
            open_external_editor: resolve_bindings(
                keymap.global.open_external_editor.as_ref(),
                &defaults.app.open_external_editor,
                "tui.keymap.global.open_external_editor",
            )?,
            copy: resolve_bindings(
                keymap.global.copy.as_ref(),
                &defaults.app.copy,
                "tui.keymap.global.copy",
            )?,
            clear_terminal: resolve_bindings(
                keymap.global.clear_terminal.as_ref(),
                &defaults.app.clear_terminal,
                "tui.keymap.global.clear_terminal",
            )?,
            toggle_vim_mode: resolve_bindings(
                keymap.global.toggle_vim_mode.as_ref(),
                &defaults.app.toggle_vim_mode,
                "tui.keymap.global.toggle_vim_mode",
            )?,
            toggle_fast_mode: resolve_bindings(
                keymap.global.toggle_fast_mode.as_ref(),
                &defaults.app.toggle_fast_mode,
                "tui.keymap.global.toggle_fast_mode",
            )?,
            toggle_raw_output: resolve_bindings(
                keymap.global.toggle_raw_output.as_ref(),
                &defaults.app.toggle_raw_output,
                "tui.keymap.global.toggle_raw_output",
            )?,
            toggle_side_conversation: if side_toggle_default_is_shadowed {
                Vec::new()
            } else {
                resolve_bindings(
                    keymap.global.toggle_side_conversation.as_ref(),
                    &defaults.app.toggle_side_conversation,
                    "tui.keymap.global.toggle_side_conversation",
                )?
            },
        };
        Ok(app)
    }

    /// Resolves chat shortcuts, letting voice and question defaults yield to explicit bindings.
    pub(super) fn resolve_chat(
        keymap: &TuiKeymap,
        defaults: &Self,
        chords: &Arc<RuntimeChordKeymap>,
    ) -> Result<ChatKeymap, String> {
        // Voice mute yields to existing shortcuts and chord prefixes.
        let voice_mute_default_is_shadowed = keymap.chat.toggle_voice_mute.is_none()
            && (configured_main_surface_alias_is_used(keymap, "f9")
                || configured_context_alias_is_used(&keymap.vim_search, "f9")
                || chords.bindings.iter().any(|binding| {
                    binding.action.context.overlaps(KeymapContext::Voice)
                        && binding.chord.prefix.parts() == key_hint::plain(KeyCode::F(9)).parts()
                }));

        // Voice yields to explicitly configured shortcuts and chord prefixes.
        let voice_toggle_default_is_shadowed = keymap.chat.toggle_voice.is_none()
            && (configured_main_surface_alias_is_used(keymap, "f8")
                || configured_context_alias_is_used(&keymap.vim_search, "f8")
                || chords.bindings.iter().any(|binding| {
                    binding.action.context.overlaps(KeymapContext::Chat)
                        && binding.chord.prefix.parts() == key_hint::plain(KeyCode::F(8)).parts()
                }));

        let mut chat = ChatKeymap {
            open_presets: resolve_local!(keymap, defaults, chat, open_presets),
            toggle_voice: if voice_toggle_default_is_shadowed {
                Vec::new()
            } else {
                resolve_bindings(
                    keymap.chat.toggle_voice.as_ref(),
                    &defaults.chat.toggle_voice,
                    "tui.keymap.chat.toggle_voice",
                )?
            },
            toggle_voice_mute: if voice_mute_default_is_shadowed {
                Vec::new()
            } else {
                resolve_bindings(
                    keymap.chat.toggle_voice_mute.as_ref(),
                    &defaults.chat.toggle_voice_mute,
                    "tui.keymap.chat.toggle_voice_mute",
                )?
            },
            chord_hints: Arc::clone(&chords),
            interrupt_turn: resolve_bindings(
                keymap.chat.interrupt_turn.as_ref(),
                &defaults.chat.interrupt_turn,
                "tui.keymap.chat.interrupt_turn",
            )?,
            decrease_reasoning_effort: resolve_bindings(
                keymap.chat.decrease_reasoning_effort.as_ref(),
                &defaults.chat.decrease_reasoning_effort,
                "tui.keymap.chat.decrease_reasoning_effort",
            )?,
            increase_reasoning_effort: resolve_bindings(
                keymap.chat.increase_reasoning_effort.as_ref(),
                &defaults.chat.increase_reasoning_effort,
                "tui.keymap.chat.increase_reasoning_effort",
            )?,
            previous_permission_mode: resolve_local!(
                keymap,
                defaults,
                chat,
                previous_permission_mode
            ),
            next_permission_mode: resolve_local!(keymap, defaults, chat, next_permission_mode),
            edit_queued_message: resolve_bindings(
                keymap.chat.edit_queued_message.as_ref(),
                &defaults.chat.edit_queued_message,
                "tui.keymap.chat.edit_queued_message",
            )?,
            prompt_stack_back: resolve_local!(keymap, defaults, chat, prompt_stack_back),
            skip_question: resolve_local!(keymap, defaults, chat, skip_question),
        };

        // New question shortcuts yield individually to existing explicit bindings.
        for (configured, bindings, aliases) in [
            (
                keymap.chat.prompt_stack_back.as_ref(),
                &mut chat.prompt_stack_back,
                vec![
                    ("alt-down", key_hint::alt(KeyCode::Down)),
                    ("shift-right", key_hint::shift(KeyCode::Right)),
                ],
            ),
            (
                keymap.chat.skip_question.as_ref(),
                &mut chat.skip_question,
                vec![("ctrl-]", key_hint::ctrl(KeyCode::Char(']')))],
            ),
        ] {
            if configured.is_none() {
                bindings.retain(|binding| {
                    !aliases.iter().any(|(alias, candidate)| {
                        binding == candidate
                            && (configured_main_surface_alias_is_used(keymap, alias)
                                || configured_context_alias_is_used(&keymap.list, alias)
                                || configured_context_alias_is_used(&keymap.vim_search, alias))
                    }) && !chords.bindings.iter().any(|chord| {
                        chord.action.context.overlaps(KeymapContext::Chat)
                            && binding.normalized_parts() == chord.chord.prefix.normalized_parts()
                    })
                });
            }
        }

        // Reasoning arrow aliases are fallback defaults: existing explicit
        // bindings on the same input path keep the keys, while explicit
        // reasoning bindings remain authoritative.
        if keymap.chat.decrease_reasoning_effort.is_none()
            && configured_main_surface_alias_is_used(keymap, "shift-down")
        {
            chat.decrease_reasoning_effort
                .retain(|binding| *binding != key_hint::shift(KeyCode::Down));
        }
        if keymap.chat.increase_reasoning_effort.is_none()
            && configured_main_surface_alias_is_used(keymap, "shift-up")
        {
            chat.increase_reasoning_effort
                .retain(|binding| *binding != key_hint::shift(KeyCode::Up));
        }
        Ok(chat)
    }

    /// Resolves list shortcuts, which share keys with the app and approval surfaces.
    pub(super) fn resolve_list(
        keymap: &TuiKeymap,
        defaults: &Self,
        chords: &Arc<RuntimeChordKeymap>,
        app: &AppKeymap,
        approval: &ApprovalKeymap,
    ) -> Result<ListKeymap, String> {
        let list_move_up = resolve_local!(keymap, defaults, list, move_up);
        let list_move_down = resolve_local!(keymap, defaults, list, move_down);
        let list_accept = resolve_local!(keymap, defaults, list, accept);
        let list_cancel = resolve_local!(keymap, defaults, list, cancel);
        let configured_bindings_to_preserve = configured_bindings_to_preserve([
            (
                keymap.global.open_agents.as_ref(),
                app.open_agents.as_slice(),
            ),
            (
                keymap.global.open_transcript.as_ref(),
                app.open_transcript.as_slice(),
            ),
            (
                keymap.global.find_transcript.as_ref(),
                app.find_transcript.as_slice(),
            ),
            (
                keymap.global.select_transcript.as_ref(),
                app.select_transcript.as_slice(),
            ),
            (
                keymap.global.focus_activity.as_ref(),
                app.focus_activity.as_slice(),
            ),
            (
                keymap.global.open_external_editor.as_ref(),
                app.open_external_editor.as_slice(),
            ),
            (keymap.global.copy.as_ref(), app.copy.as_slice()),
            (
                keymap.global.clear_terminal.as_ref(),
                app.clear_terminal.as_slice(),
            ),
            (
                keymap.global.toggle_vim_mode.as_ref(),
                app.toggle_vim_mode.as_slice(),
            ),
            (
                keymap.global.toggle_fast_mode.as_ref(),
                app.toggle_fast_mode.as_slice(),
            ),
            (
                keymap.global.toggle_raw_output.as_ref(),
                app.toggle_raw_output.as_slice(),
            ),
            (
                keymap.global.toggle_side_conversation.as_ref(),
                app.toggle_side_conversation.as_slice(),
            ),
            (keymap.list.move_up.as_ref(), list_move_up.as_slice()),
            (keymap.list.move_down.as_ref(), list_move_down.as_slice()),
            (keymap.list.accept.as_ref(), list_accept.as_slice()),
            (keymap.list.cancel.as_ref(), list_cancel.as_slice()),
            (
                keymap.approval.open_fullscreen.as_ref(),
                approval.open_fullscreen.as_slice(),
            ),
            (
                keymap.approval.open_thread.as_ref(),
                approval.open_thread.as_slice(),
            ),
            (
                keymap.approval.approve.as_ref(),
                approval.approve.as_slice(),
            ),
            (
                keymap.approval.approve_for_session.as_ref(),
                approval.approve_for_session.as_slice(),
            ),
            (
                keymap.approval.approve_for_prefix.as_ref(),
                approval.approve_for_prefix.as_slice(),
            ),
            (keymap.approval.deny.as_ref(), approval.deny.as_slice()),
            (
                keymap.approval.decline.as_ref(),
                approval.decline.as_slice(),
            ),
            (keymap.approval.cancel.as_ref(), approval.cancel.as_slice()),
        ]);

        let list = ListKeymap {
            move_up: list_move_up,
            move_down: list_move_down,
            move_left: resolve_new_default_bindings(
                keymap.list.move_left.as_ref(),
                &defaults.list.move_left,
                &configured_bindings_to_preserve,
                "tui.keymap.list.move_left",
            )?,
            move_right: resolve_new_default_bindings(
                keymap.list.move_right.as_ref(),
                &defaults.list.move_right,
                &configured_bindings_to_preserve,
                "tui.keymap.list.move_right",
            )?,
            page_up: resolve_new_default_bindings(
                keymap.list.page_up.as_ref(),
                &defaults.list.page_up,
                &configured_bindings_to_preserve,
                "tui.keymap.list.page_up",
            )?,
            page_down: resolve_new_default_bindings(
                keymap.list.page_down.as_ref(),
                &defaults.list.page_down,
                &configured_bindings_to_preserve,
                "tui.keymap.list.page_down",
            )?,
            jump_top: resolve_new_default_bindings(
                keymap.list.jump_top.as_ref(),
                &defaults.list.jump_top,
                &configured_bindings_to_preserve,
                "tui.keymap.list.jump_top",
            )?,
            jump_bottom: resolve_new_default_bindings(
                keymap.list.jump_bottom.as_ref(),
                &defaults.list.jump_bottom,
                &configured_bindings_to_preserve,
                "tui.keymap.list.jump_bottom",
            )?,
            accept: list_accept,
            cancel: list_cancel,
            chord_hints: Arc::clone(&chords),
        };
        Ok(list)
    }
}
