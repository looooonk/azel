use super::design::palette;
use crate::harness::Harness;
use crate::line_truncation::truncate_line_with_ellipsis_if_overflow;
use azel_antigravity_bridge::is_antigravity_limit;
use azel_claude_bridge::CLAUDE_LIMIT_ID;
use azel_claude_bridge::is_claude_model_limit;
use codex_app_server_protocol::RateLimitSnapshot;
use ratatui::style::Color;
use ratatui::style::Stylize;
use ratatui::text::Line;
use ratatui::text::Span;
use unicode_width::UnicodeWidthStr;

const USAGE_BAR_SEGMENTS: usize = 10;
const PERCENT_SCALE: usize = 100;
const MIN_USED_PERCENT: i32 = 0;
const MAX_USED_PERCENT: i32 = 100;
const USAGE_BAR_SEGMENT: &str = "\u{2501}";
const SECONDS_PER_HOUR: i64 = 60 * 60;
/// The limit ID of the Codex subscription's own limits.
const CODEX_LIMIT_ID: &str = "codex";

pub(super) fn rate_limit_lines(
    limits: &[RateLimitSnapshot],
    width: usize,
    current_time_at: i64,
) -> Vec<Line<'static>> {
    let windows = || {
        limits.iter().flat_map(|limit| {
            [limit.primary.as_ref(), limit.secondary.as_ref()]
                .into_iter()
                .flatten()
                .map(move |window| (limit, window))
        })
    };
    // Each column lines up across rows: the `%` signs, the limit names, and
    // the reset countdowns.
    let percent_width = windows()
        .map(|(_, window)| percent_label(window.used_percent).len())
        .max()
        .unwrap_or_default();
    let time_width = windows()
        .map(|(_, window)| format_time_left(window.resets_at, current_time_at).len())
        .max()
        .unwrap_or_default();
    let label_width = windows()
        .map(|(limit, _)| limit_label(limit).width())
        .max()
        .unwrap_or_default()
        .min(
            width
                .saturating_sub(USAGE_BAR_SEGMENTS + percent_width + time_width + 3)
                .max(1),
        );

    limits
        .iter()
        .flat_map(|limit| {
            let label = truncate_line_with_ellipsis_if_overflow(
                Line::from(limit_label(limit)),
                label_width,
            )
            .to_string();
            let mut lines = [limit.primary.as_ref(), limit.secondary.as_ref()]
                .into_iter()
                .flatten()
                .map(|window| {
                    let used_percent = window
                        .used_percent
                        .clamp(MIN_USED_PERCENT, MAX_USED_PERCENT);
                    let usage_color = usage_color(used_percent);
                    let percent = percent_label(used_percent);
                    let mut spans = Vec::from(usage_bar_spans(used_percent, usage_color));
                    spans.extend([
                        " ".into(),
                        format!("{percent:>percent_width$}").fg(usage_color),
                        " ".into(),
                        format!("{label:<label_width$}").into(),
                        " ".into(),
                        format_time_left(window.resets_at, current_time_at).dim(),
                    ]);
                    Line::from(spans)
                })
                .collect::<Vec<_>>();

            if let Some(individual_limit) = &limit.individual_limit {
                lines.push(
                    vec![
                        "  ".into(),
                        format!("spend {}% left", individual_limit.remaining_percent).into(),
                    ]
                    .into(),
                );
            }
            lines
        })
        .collect()
}

/// The name a usage row shows after its harness's icon, as in the session
/// list: the limit's own name, else its harness's. Antigravity names its
/// limits after groups of models, such as `Claude and GPT`, and the icon tells
/// those from Claude Code's.
fn limit_label(limit: &RateLimitSnapshot) -> String {
    let id = limit.limit_id.as_deref();
    let harness = match id {
        Some(id) if id == CLAUDE_LIMIT_ID || is_claude_model_limit(id) => Harness::ClaudeCode,
        Some(id) if is_antigravity_limit(id) => Harness::Antigravity,
        _ => Harness::Codex,
    };
    let name = match (limit.limit_name.as_deref(), id) {
        (Some(name), _) => name,
        (None, Some(CODEX_LIMIT_ID)) => harness.label(),
        (None, _) if harness != Harness::Codex => harness.label(),
        (None, Some(id)) => id,
        (None, None) => "account",
    };
    format!("{} {name}", harness.icon())
}

fn percent_label(used_percent: i32) -> String {
    format!(
        "{}%",
        used_percent.clamp(MIN_USED_PERCENT, MAX_USED_PERCENT)
    )
}

fn usage_color(used_percent: i32) -> Color {
    if used_percent >= 90 {
        palette::error()
    } else if used_percent >= 75 {
        palette::purple()
    } else if used_percent >= 50 {
        palette::cyan()
    } else {
        palette::success()
    }
}

fn format_time_left(resets_at: Option<i64>, current_time_at: i64) -> String {
    let Some(resets_at) = resets_at else {
        return "unknown".to_string();
    };
    let remaining_seconds = resets_at.saturating_sub(current_time_at).max(0);
    let total_hours = remaining_seconds.saturating_add(SECONDS_PER_HOUR - 1) / SECONDS_PER_HOUR;
    let days = total_hours / 24;
    let hours = total_hours % 24;
    if days > 0 {
        format!("{days}d {hours}h")
    } else {
        format!("{hours}h")
    }
}

fn usage_bar_spans(used_percent: i32, usage_color: Color) -> [Span<'static>; 2] {
    let used_percent = used_percent.clamp(MIN_USED_PERCENT, MAX_USED_PERCENT);
    let filled_segments = (usize::try_from(used_percent).unwrap_or_default() * USAGE_BAR_SEGMENTS
        + PERCENT_SCALE / 2)
        / PERCENT_SCALE;
    let empty_segments = USAGE_BAR_SEGMENTS.saturating_sub(filled_segments);
    [
        USAGE_BAR_SEGMENT.repeat(filled_segments).fg(usage_color),
        USAGE_BAR_SEGMENT
            .repeat(empty_segments)
            .fg(palette::border()),
    ]
}

#[cfg(test)]
#[path = "dashboard_rate_limits_tests.rs"]
mod tests;
