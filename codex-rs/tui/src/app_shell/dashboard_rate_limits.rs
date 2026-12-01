use super::dashboard::format_i64;
use super::design::palette;
use crate::harness::Harness;
use crate::line_truncation::truncate_line_with_ellipsis_if_overflow;
use azel_claude_bridge::CLAUDE_LIMIT_ID;
use codex_app_server_protocol::CreditsSnapshot;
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
                Line::from(limit_label(limit).to_string()),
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

/// Credits and limit resets, one row per harness. Claude Code's extra usage
/// stands in for credits; only Codex accounts carry limit resets.
pub(super) fn credits_and_resets_lines(
    limits: &[RateLimitSnapshot],
    reset_credits: Option<i64>,
) -> Vec<Line<'static>> {
    let (claude, codex): (Vec<_>, Vec<_>) = limits
        .iter()
        .partition(|limit| limit.limit_id.as_deref() == Some(CLAUDE_LIMIT_ID));
    let codex_resets = match reset_credits {
        Some(reset_credits) => format_i64(reset_credits).into(),
        None => "unavailable".dim(),
    };
    let mut rows = vec![(
        Harness::Codex,
        credits_span(codex.iter().find_map(|limit| limit.credits.as_ref())),
        codex_resets,
    )];
    if let Some(claude) = claude.first() {
        rows.push((
            Harness::ClaudeCode,
            credits_span(claude.credits.as_ref()),
            "n/a".dim(),
        ));
    }
    let label_width = rows
        .iter()
        .map(|(harness, ..)| harness.label().len())
        .max()
        .unwrap_or_default();
    rows.into_iter()
        .map(|(harness, credits, resets)| {
            Line::from(vec![
                format!("{:<label_width$} ", harness.label()).into(),
                "credits ".dim(),
                credits,
                " | ".dim(),
                "resets ".dim(),
                resets,
            ])
        })
        .collect()
}

/// The name a usage row shows: the limit's own name, else its harness.
fn limit_label(limit: &RateLimitSnapshot) -> &str {
    match (limit.limit_name.as_deref(), limit.limit_id.as_deref()) {
        (Some(name), _) => name,
        (None, Some(CODEX_LIMIT_ID)) => Harness::Codex.label(),
        (None, Some(id)) => id,
        (None, None) => "account",
    }
}

fn percent_label(used_percent: i32) -> String {
    format!(
        "{}%",
        used_percent.clamp(MIN_USED_PERCENT, MAX_USED_PERCENT)
    )
}

fn credits_span(credits: Option<&CreditsSnapshot>) -> Span<'static> {
    let Some(credits) = credits else {
        return "unavailable".dim();
    };
    if credits.unlimited {
        "unlimited".fg(palette::success())
    } else if let Some(balance) = &credits.balance {
        balance
            .parse::<f64>()
            .ok()
            .filter(|value| value.is_finite())
            .map_or_else(|| balance.clone(), |value| format!("{:.0}", value.round()))
            .into()
    } else if !credits.has_credits {
        "depleted".fg(palette::error())
    } else {
        "available".fg(palette::success())
    }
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
