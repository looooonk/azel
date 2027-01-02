//! Decides which shell animations need frames.

use crate::app_shell::DashboardRoute;
use crate::app_shell::ShellState;
use crate::app_shell::selector::SelectorState;

/// The animations visible on one pass of the event loop.
///
/// The loop runs its animation clocks only for these, so an idle shell schedules no frames.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub(super) struct AnimationDemand {
    pub(super) activity: bool,
    pub(super) logo: bool,
    pub(super) rainbow: bool,
    /// The slower status spinner, which also turns the session rows and the start logo.
    pub(super) status: bool,
}

impl AnimationDemand {
    /// Finds the animations `shell` shows. `shell_visible` is false while the terminal is too small
    /// to show the shell, and `focused` tells whether the terminal window has focus.
    pub(super) fn of(shell: &ShellState, shell_visible: bool, focused: bool) -> Self {
        if !shell_visible {
            return Self::default();
        }
        let logo = focused && shell.start_logo_animates();
        let session_rows = focused
            && shell.animations
            && shell.dashboard_visible
            && shell.dashboard_route == DashboardRoute::Sessions
            && (shell.session_working()
                || shell.hidden_sessions().any(ShellState::session_working));
        Self {
            activity: shell.animations && shell.shimmer_enabled && shell.active_turn_id.is_some(),
            logo,
            rainbow: shell.animations
                && shell
                    .selector
                    .as_ref()
                    .is_some_and(SelectorState::shows_rainbow),
            status: session_rows || shell.status_spinner_active() || logo,
        }
    }

    /// Whether any animation driven by the faster effects clock is visible.
    pub(super) fn has_effects(self) -> bool {
        self.activity || self.logo || self.rainbow
    }

    /// Advances the effects that keep their own frame counter. Activity shimmer follows wall time.
    pub(super) fn advance_effects(self, shell: &mut ShellState) {
        if self.rainbow
            && let Some(selector) = shell.selector.as_mut()
        {
            selector.advance_rainbow();
        }
        if self.logo {
            shell.start_logo_frame = shell.start_logo_frame.wrapping_add(1);
        }
    }
}

#[cfg(test)]
#[path = "animation_tests.rs"]
mod tests;
