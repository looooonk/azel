use super::ShellState;
use super::design::palette;
use super::design::pane_content_rect;
use super::permission_modes::PermissionMode;
use crate::harness::Harness;
use crate::line_truncation::truncate_line_with_ellipsis_if_overflow;
use codex_protocol::config_types::SERVICE_TIER_DEFAULT_REQUEST_VALUE;
use codex_protocol::config_types::ServiceTier;
use codex_protocol::openai_models::ModelPreset;
use codex_protocol::openai_models::ReasoningEffort;
use ratatui::buffer::Buffer;
use ratatui::layout::Position;
use ratatui::layout::Rect;
use ratatui::style::Color;
use ratatui::style::Stylize;
use ratatui::text::Line;
use ratatui::widgets::Paragraph;
use ratatui::widgets::Widget;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum ComposerControl {
    Permissions,
    Harness,
    Model,
    ReasoningEffort,
    ServiceTier,
}

struct Button {
    control: ComposerControl,
    area: Rect,
    label: Line<'static>,
    color: Color,
}

pub(super) struct ComposerToolbar {
    buttons: Vec<Button>,
}

pub(super) fn service_tier_caption(id: Option<&str>, name: &str) -> String {
    let icon = match id {
        None | Some("" | SERVICE_TIER_DEFAULT_REQUEST_VALUE) => "◷",
        Some("priority" | "fast") => "↯",
        Some("ultrafast") => "⇈",
        Some("flex") => "≈",
        Some(_) => "◆",
    };
    format!("{icon} {name}")
}

/// A model's name as the shell shows it. The catalog spells most GPT names
/// `GPT-6.2-Sol` but some `GPT-6.1 Terra`; show them all in the second form.
pub(super) fn model_caption(preset: &ModelPreset) -> String {
    let name = preset.display_name.trim();
    if name.is_empty() {
        return preset.model.clone();
    }
    match name
        .strip_prefix("GPT-")
        .and_then(|rest| rest.split_once('-'))
        .filter(|(_, variant)| !variant.is_empty())
    {
        Some((version, variant)) => format!("GPT-{version} {variant}"),
        None => name.to_string(),
    }
}

/// An effort level as the toolbar shows it: the wire value, capitalized.
fn effort_caption(effort: &str) -> String {
    let mut chars = effort.chars();
    chars.next().map_or_else(String::new, |first| {
        first.to_uppercase().chain(chars).collect()
    })
}

/// Columns the model name keeps before the harness name gives way.
const MIN_MODEL_WIDTH: usize = 10;

pub(super) fn toolbar_rows(content: Rect) -> u16 {
    if content.width < 48 && content.height >= 3 {
        2
    } else {
        content.height.min(1)
    }
}

impl ComposerToolbar {
    pub(super) fn new(shell: &ShellState, input: Rect) -> Self {
        let content = pane_content_rect(input);
        let row = Rect::new(
            content.x,
            content.bottom().saturating_sub(1),
            content.width,
            content.height.min(1),
        );
        let compact = row.width < 58;
        let stacked = toolbar_rows(content) == 2;
        let preset = shell
            .available_models
            .iter()
            .find(|preset| preset.model == shell.model);
        let harness = shell.harness();
        let effort = shell
            .reasoning_effort
            .as_ref()
            .or_else(|| preset.map(|preset| &preset.default_reasoning_effort))
            .map(|effort| match (harness, effort) {
                (Harness::ClaudeCode, ReasoningEffort::Ultra) => {
                    effort_caption(azel_claude_bridge::ULTRACODE_EFFORT)
                }
                _ => effort_caption(effort.as_str()),
            })
            .unwrap_or_else(|| "Default".to_owned());
        let service_tier = shell.service_tier.as_deref();
        let speed = match service_tier {
            None | Some("" | SERVICE_TIER_DEFAULT_REQUEST_VALUE) => "Default",
            Some(id) if ServiceTier::from_request_value(id) == Some(ServiceTier::Fast) => "Fast",
            Some(id) => preset
                .and_then(|preset| preset.service_tiers.iter().find(|tier| tier.id == id))
                .map(|tier| tier.name.as_str())
                .filter(|name| !name.is_empty())
                .unwrap_or(id),
        };
        let speed = service_tier_caption(service_tier, speed);
        let (permission, dangerous) = match shell.bridged {
            Some(settings) => (
                settings.permission_mode.caption().to_string(),
                settings.permission_mode.is_dangerous(),
            ),
            None => (
                shell.permission_caption().to_string(),
                shell.permission_mode() == Some(PermissionMode::FullAccess),
            ),
        };
        let permissions_color = if dangerous {
            palette::error()
        } else {
            palette::purple()
        };
        let harness_locked = shell.harness_locked();
        let harness_label = if compact {
            harness.icon().to_string()
        } else {
            format!("{} {}", harness.icon(), harness.label())
        };
        let harness_color = if harness_locked {
            palette::muted()
        } else {
            super::sessions::harness_color(harness)
        };
        let model = preset.map_or_else(|| shell.model.clone(), model_caption);
        let mut buttons = [
            (
                ComposerControl::Permissions,
                permission,
                18,
                permissions_color,
            ),
            (ComposerControl::Harness, harness_label, 13, harness_color),
            (ComposerControl::Model, model, 20, palette::text()),
            (
                ComposerControl::ReasoningEffort,
                effort,
                12,
                palette::purple(),
            ),
            (ComposerControl::ServiceTier, speed, 14, palette::purple()),
        ]
        .into_iter()
        // Antigravity offers no service tiers. The control is last, so the
        // positions of the others stay fixed.
        .filter(|(control, ..)| {
            *control != ComposerControl::ServiceTier || harness != Harness::Antigravity
        })
        .map(|(control, value, limit, color)| Button {
            control,
            area: Rect::default(),
            label: truncate_line_with_ellipsis_if_overflow(value.into(), limit),
            color,
        })
        .collect::<Vec<_>>();
        // Keep every dropdown reachable. Give the model name the remaining space.
        let suffix = match (compact, stacked) {
            (true, false) => "▾",
            (true, true) => " ▾",
            (false, _) => " ▾ ",
        };
        let decoration = suffix.chars().count() + usize::from(!compact);
        let first = usize::from(stacked);
        let count = buttons.len() - first;
        let padding = count * decoration + count - 1;
        let nominal_budget = usize::from(row.width).saturating_sub(padding);
        let mut widths: Vec<usize> = buttons.iter().map(|button| button.label.width()).collect();
        let other_width = widths[first..].iter().sum::<usize>() - widths[2];
        let mut model_width = nominal_budget.saturating_sub(other_width);
        if !compact && model_width < widths[2].min(MIN_MODEL_WIDTH) {
            // Prefer a recognizable model caption over the harness name.
            buttons[1].label = Line::from(harness.icon());
            let icon_width = buttons[1].label.width();
            model_width += widths[1].saturating_sub(icon_width);
            widths[1] = icon_width;
        }
        widths[2] = widths[2].min(model_width);
        let lock_savings = if harness_locked {
            suffix.chars().count() - usize::from(!compact)
        } else {
            0
        };
        let budget = usize::from(row.width).saturating_sub(padding - lock_savings);
        // Shorten the widest captions until every painted and clickable rectangle fits.
        while widths[first..].iter().sum::<usize>() > budget {
            let Some(width) = widths[first..].iter_mut().max() else {
                break;
            };
            *width -= 1;
        }
        for (button, width) in buttons.iter_mut().zip(widths) {
            button.label =
                truncate_line_with_ellipsis_if_overflow(std::mem::take(&mut button.label), width);
        }
        let mut right = row.right();
        for button in buttons.iter_mut().rev() {
            if !compact {
                button.label.spans.insert(0, " ".into());
            }
            // A locked harness is shown without a dropdown arrow.
            let locked = button.control == ComposerControl::Harness && harness_locked;
            let locked_suffix = if compact { "" } else { " " };
            button.label.spans.push(if locked {
                locked_suffix.into()
            } else {
                suffix.into()
            });
            let width = button.label.width() as u16;
            let x = if button.control == ComposerControl::Permissions {
                row.x
            } else {
                right.saturating_sub(width)
            };
            let mut button_row = row;
            if stacked && button.control == ComposerControl::Permissions {
                button_row.y -= 1;
            }
            button.area =
                Rect::new(x, button_row.y, width, button_row.height).intersection(button_row);
            right = x.saturating_sub(1);
        }
        Self { buttons }
    }

    pub(super) fn button_area(&self, control: ComposerControl) -> Rect {
        self.buttons
            .iter()
            .find(|button| button.control == control)
            .map_or(Rect::default(), |button| button.area)
    }

    pub(super) fn control_at(&self, position: Position) -> Option<ComposerControl> {
        self.buttons
            .iter()
            .rev()
            .find(|button| button.area.contains(position))
            .map(|button| button.control)
    }

    pub(super) fn render(self, pointer: Option<Position>, buf: &mut Buffer) {
        for button in self.buttons {
            let hovered = pointer.is_some_and(|position| button.area.contains(position));
            Paragraph::new(button.label)
                .fg(button.color)
                .bg(if hovered {
                    palette::border()
                } else {
                    palette::elevated()
                })
                .render(button.area, buf);
        }
    }
}
