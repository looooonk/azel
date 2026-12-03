//! Project row controls share their geometry with pointer hit testing.
use super::design::palette;
use super::project_hub::Action;
use super::project_hub::ProjectHub;
use azel_projects::OrderChange;
use ratatui::style::Stylize;
use ratatui::text::Span;
use std::ops::Range;

const BUTTON_WIDTH: usize = 3;
pub(super) const WIDTH: usize = BUTTON_WIDTH * 3;

pub(super) fn reorder(hub: &ProjectHub, id: &str, change: OrderChange) -> Option<Action> {
    let edge = match change {
        OrderChange::Earlier => hub.groups.first(),
        OrderChange::Later => hub.groups.last(),
    };
    edge.filter(|g| g.project.id.0 != id)
        .map(|_| Action::Shift(id.to_owned(), change))
}

pub(super) fn spans(hub: &ProjectHub, id: &str) -> [Span<'static>; 3] {
    let arrow = |label: &'static str, change| {
        if reorder(hub, id, change).is_some() {
            label.fg(palette::muted())
        } else {
            label.fg(palette::border())
        }
    };
    [
        arrow(" ↑ ", OrderChange::Earlier),
        arrow(" ↓ ", OrderChange::Later),
        super::dashboard::MORE_BUTTON.fg(palette::muted()),
    ]
}

pub(super) fn hit(
    hub: &ProjectHub,
    id: &str,
    width: usize,
    column: usize,
) -> (Range<usize>, Option<Action>) {
    let start = width.saturating_sub(WIDTH);
    if column < start {
        return (0..start, Some(Action::Toggle(id.to_owned())));
    }
    let button = ((column - start) / BUTTON_WIDTH).min(2);
    let x = start + button * BUTTON_WIDTH;
    let action = match button {
        0 => reorder(hub, id, OrderChange::Earlier),
        1 => reorder(hub, id, OrderChange::Later),
        _ => Some(Action::Details(id.to_owned())),
    };
    (x..(x + BUTTON_WIDTH).min(width), action)
}
