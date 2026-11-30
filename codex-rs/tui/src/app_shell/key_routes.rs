//! Mapping key events to dashboard routes and approval actions.

use super::approval::ApprovalAction;
use super::approval::ApprovalSelectionDirection;
use super::approval::PendingApproval;
use super::navigation::DashboardRoute;
use crate::key_hint;
use crossterm::event::KeyCode;
use crossterm::event::KeyEvent;
use crossterm::event::KeyEventKind;
use crossterm::event::KeyModifiers;

pub(super) fn dashboard_route_from_key(key: KeyEvent) -> Option<DashboardRoute> {
    if !matches!(key.kind, KeyEventKind::Press | KeyEventKind::Repeat) {
        return None;
    }

    if let KeyCode::F(number) = key.code
        && key.modifiers.is_empty()
        && let Some(index) = number.checked_sub(1)
    {
        return DashboardRoute::ALL.get(usize::from(index)).copied();
    }
    if key_hint::ctrl(KeyCode::Char(' ')).is_press(key) {
        return Some(DashboardRoute::Agents);
    }

    None
}

pub(super) fn is_unmodified_action_key(key: KeyEvent) -> bool {
    is_unmodified_key_event(key)
        && (is_unmodified_key_press(key)
            || key.kind == KeyEventKind::Repeat
                && matches!(
                    key.code,
                    KeyCode::Up
                        | KeyCode::Down
                        | KeyCode::Left
                        | KeyCode::Right
                        | KeyCode::Home
                        | KeyCode::End
                        | KeyCode::PageUp
                        | KeyCode::PageDown
                ))
}

pub(super) fn is_unmodified_key_event(key: KeyEvent) -> bool {
    key.modifiers == KeyModifiers::NONE
        && matches!(key.kind, KeyEventKind::Press | KeyEventKind::Repeat)
}

pub(super) fn is_unmodified_key_press(key: KeyEvent) -> bool {
    key.modifiers == KeyModifiers::NONE && key.kind == KeyEventKind::Press
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum DashboardRouteStep {
    Previous,
    Next,
}

pub(super) fn is_composer_newline_key(key: KeyEvent) -> bool {
    key.code == KeyCode::Enter
        && key
            .modifiers
            .intersects(KeyModifiers::SHIFT | KeyModifiers::ALT)
}

pub(super) fn dashboard_route_step_from_key(
    key: KeyEvent,
    allow_word_motion_fallback: bool,
) -> Option<DashboardRouteStep> {
    if !matches!(key.kind, KeyEventKind::Press | KeyEventKind::Repeat) {
        return None;
    }

    if key.modifiers.contains(KeyModifiers::ALT) {
        match key.code {
            KeyCode::Left => return Some(DashboardRouteStep::Previous),
            KeyCode::Right => return Some(DashboardRouteStep::Next),
            _ => {}
        }
    }
    dashboard_route_word_motion_fallback(key, allow_word_motion_fallback)
}

pub(super) fn dashboard_route_word_motion_fallback(
    key: KeyEvent,
    allow_word_motion_fallback: bool,
) -> Option<DashboardRouteStep> {
    if !allow_word_motion_fallback {
        return None;
    }

    match key {
        KeyEvent {
            code: KeyCode::Char('b'),
            modifiers: KeyModifiers::ALT,
            kind: KeyEventKind::Press | KeyEventKind::Repeat,
            ..
        } => Some(DashboardRouteStep::Previous),
        KeyEvent {
            code: KeyCode::Char('f'),
            modifiers: KeyModifiers::ALT,
            kind: KeyEventKind::Press | KeyEventKind::Repeat,
            ..
        } => Some(DashboardRouteStep::Next),
        _ => None,
    }
}

pub(super) fn approval_action_from_key(
    pending: &PendingApproval,
    key: KeyEvent,
) -> Option<ApprovalAction> {
    if !key.modifiers.is_empty() && key.modifiers != KeyModifiers::SHIFT {
        return None;
    }
    match key.code {
        KeyCode::Enter => Some(ApprovalAction::Choose(pending.selected_option())),
        KeyCode::Char('a' | 'A' | 'y' | 'Y') => Some(ApprovalAction::Choose(0)),
        KeyCode::Esc | KeyCode::Char('d' | 'D' | 'n' | 'N') => {
            pending.denial_index().map(ApprovalAction::Choose)
        }
        KeyCode::Up => Some(ApprovalAction::Select(ApprovalSelectionDirection::Previous)),
        KeyCode::Down => Some(ApprovalAction::Select(ApprovalSelectionDirection::Next)),
        KeyCode::Char('k' | 'K') => Some(ApprovalAction::ScrollUp),
        KeyCode::Char('j' | 'J') => Some(ApprovalAction::ScrollDown),
        KeyCode::PageUp => Some(ApprovalAction::PageUp),
        KeyCode::PageDown => Some(ApprovalAction::PageDown),
        KeyCode::Char(ch) => ch
            .to_digit(10)
            .and_then(|digit| usize::try_from(digit).ok())
            .and_then(|index| index.checked_sub(1))
            .filter(|index| *index < pending.option_count())
            .map(ApprovalAction::Choose),
        _ => None,
    }
}
