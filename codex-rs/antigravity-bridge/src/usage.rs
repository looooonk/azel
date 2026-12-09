//! Presents Antigravity's quota in the shape of a Codex rate-limit snapshot,
//! so the dashboards show every harness's limits the same way.
//!
//! Antigravity meters groups of models separately, each with its own
//! five-hour and weekly limits. Azel runs only the Gemini models,
//! orchestrators included, so it reports only their group's limits: its
//! shorter window as the primary window and its longer one as the secondary.

use azel_antigravity::QuotaBucket;
use azel_antigravity::QuotaReport;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::RateLimitWindow;

/// The limit ID of Antigravity's limits.
pub const ANTIGRAVITY_LIMIT_ID: &str = "antigravity";

/// The name the dashboards show for Antigravity's limits.
const ANTIGRAVITY_LIMIT_NAME: &str = "Antigravity";

/// How the name of the Gemini models' group, `Gemini Models`, begins.
const GEMINI_GROUP_PREFIX: &str = "gemini";

const MINUTES_PER_DAY: i64 = 24 * 60;
const MINUTES_PER_WEEK: i64 = 7 * MINUTES_PER_DAY;

/// The Gemini models' limits, unless the report has none to show.
pub(crate) fn rate_limit_snapshot(report: &QuotaReport) -> Option<RateLimitSnapshot> {
    let group = report
        .groups
        .iter()
        .find(|group| is_gemini_group(&group.name))?;
    let mut windows: Vec<RateLimitWindow> = group.buckets.iter().filter_map(window).collect();
    // Shortest first; a window of unknown length goes last.
    windows.sort_by_key(|window| window.window_duration_mins.unwrap_or(i64::MAX));
    let mut windows = windows.into_iter();
    let primary = windows.next()?;
    Some(RateLimitSnapshot {
        limit_id: Some(ANTIGRAVITY_LIMIT_ID.to_string()),
        limit_name: Some(ANTIGRAVITY_LIMIT_NAME.to_string()),
        normal_model_slug: None,
        primary: Some(primary),
        secondary: windows.next(),
        credits: None,
        individual_limit: None,
        spend_control_reached: None,
        plan_type: None,
        rate_limit_reached_type: None,
    })
}

fn is_gemini_group(name: &str) -> bool {
    name.trim()
        .get(..GEMINI_GROUP_PREFIX.len())
        .is_some_and(|prefix| prefix.eq_ignore_ascii_case(GEMINI_GROUP_PREFIX))
}

/// A limit as a window, unless it does not apply or is counted in units,
/// which a percentage cannot show.
fn window(bucket: &QuotaBucket) -> Option<RateLimitWindow> {
    if bucket.disabled {
        return None;
    }
    let remaining = bucket.remaining_fraction.filter(|left| left.is_finite())?;
    Some(RateLimitWindow {
        used_percent: percent((1.0 - remaining) * 100.0),
        window_duration_mins: bucket.window.as_deref().and_then(window_minutes),
        resets_at: bucket.reset_time.as_deref().and_then(reset_at),
    })
}

/// The length of a window Antigravity names, such as `5h` or `weekly`.
fn window_minutes(window: &str) -> Option<i64> {
    let window = window.trim().to_ascii_lowercase();
    match window.as_str() {
        "daily" => Some(MINUTES_PER_DAY),
        "weekly" => Some(MINUTES_PER_WEEK),
        _ => {
            let unit = window.chars().last()?;
            let minutes = match unit {
                'm' => 1,
                'h' => 60,
                'd' => MINUTES_PER_DAY,
                'w' => MINUTES_PER_WEEK,
                _ => return None,
            };
            let count: i64 = window[..window.len() - unit.len_utf8()].parse().ok()?;
            count.checked_mul(minutes).filter(|total| *total > 0)
        }
    }
}

/// When a window resets. Antigravity sends no time, or the Unix epoch, while
/// no window is running.
fn reset_at(stamp: &str) -> Option<i64> {
    chrono::DateTime::parse_from_rfc3339(stamp)
        .ok()
        .map(|stamp| stamp.timestamp())
        .filter(|seconds| *seconds > 0)
}

fn percent(value: f64) -> i32 {
    // Clamped, so the conversion cannot overflow.
    value.round().clamp(0.0, 100.0) as i32
}

#[cfg(test)]
#[path = "usage_tests.rs"]
mod tests;
