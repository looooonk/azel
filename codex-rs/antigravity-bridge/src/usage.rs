//! Presents Antigravity's quota in the shape of Codex rate-limit snapshots,
//! so the dashboards show every harness's limits the same way.
//!
//! Antigravity meters groups of models separately, each with its own
//! five-hour and weekly limits. Each group becomes one snapshot: its shorter
//! window is the primary window and its longer one the secondary.

use azel_antigravity::QuotaBucket;
use azel_antigravity::QuotaReport;
use codex_app_server_protocol::RateLimitSnapshot;
use codex_app_server_protocol::RateLimitWindow;

/// The limit ID of the first group Antigravity lists, its own Gemini models,
/// which the dashboards treat as Antigravity's main limits.
pub const ANTIGRAVITY_LIMIT_ID: &str = "antigravity";

/// How the limit IDs of the other groups begin, as in
/// `antigravity-claude-and-gpt`.
const GROUP_LIMIT_ID_PREFIX: &str = "antigravity-";

/// Antigravity's group names end with this word, as in `Gemini Models`. The
/// dashboards already say the limits are per model, so it is left out.
const GROUP_NAME_SUFFIX: &str = " models";

const MINUTES_PER_DAY: i64 = 24 * 60;
const MINUTES_PER_WEEK: i64 = 7 * MINUTES_PER_DAY;

/// Whether `limit_id` names one of Antigravity's groups.
pub fn is_antigravity_limit(limit_id: &str) -> bool {
    limit_id == ANTIGRAVITY_LIMIT_ID || limit_id.starts_with(GROUP_LIMIT_ID_PREFIX)
}

/// One snapshot per group with a limit to show, in Antigravity's order. The
/// first has the limit ID [`ANTIGRAVITY_LIMIT_ID`].
pub(crate) fn rate_limit_snapshots(report: &QuotaReport) -> Vec<RateLimitSnapshot> {
    let mut snapshots: Vec<RateLimitSnapshot> = Vec::new();
    for group in &report.groups {
        let mut windows: Vec<RateLimitWindow> = group.buckets.iter().filter_map(window).collect();
        // Shortest first; a window of unknown length goes last.
        windows.sort_by_key(|window| window.window_duration_mins.unwrap_or(i64::MAX));
        let mut windows = windows.into_iter();
        let Some(primary) = windows.next() else {
            continue;
        };
        let name = short_name(&group.name);
        let limit_id = limit_id(name, &snapshots);
        snapshots.push(RateLimitSnapshot {
            limit_id: Some(limit_id),
            limit_name: (!name.is_empty()).then(|| name.to_string()),
            normal_model_slug: None,
            primary: Some(primary),
            secondary: windows.next(),
            credits: None,
            individual_limit: None,
            spend_control_reached: None,
            plan_type: None,
            rate_limit_reached_type: None,
        });
    }
    snapshots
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

/// A group's name without the trailing `models`: `Gemini Models` becomes `Gemini`.
fn short_name(name: &str) -> &str {
    let name = name.trim();
    let Some(at) = name.len().checked_sub(GROUP_NAME_SUFFIX.len()) else {
        return name;
    };
    match (name.get(..at), name.get(at..)) {
        (Some(short), Some(suffix))
            if !short.trim().is_empty() && suffix.eq_ignore_ascii_case(GROUP_NAME_SUFFIX) =>
        {
            short.trim_end()
        }
        _ => name,
    }
}

/// The first group's limit ID is [`ANTIGRAVITY_LIMIT_ID`]; each other's comes
/// from its name, as in `antigravity-claude-and-gpt`, or from its position
/// when its name gives none or one already taken.
fn limit_id(name: &str, earlier: &[RateLimitSnapshot]) -> String {
    if earlier.is_empty() {
        return ANTIGRAVITY_LIMIT_ID.to_string();
    }
    let slug: String = name
        .chars()
        .map(|c| {
            if c.is_alphanumeric() {
                c.to_ascii_lowercase()
            } else {
                '-'
            }
        })
        .collect();
    let id = format!("{GROUP_LIMIT_ID_PREFIX}{slug}");
    let taken = earlier
        .iter()
        .any(|snapshot| snapshot.limit_id.as_deref() == Some(id.as_str()));
    if slug.is_empty() || taken {
        format!("{GROUP_LIMIT_ID_PREFIX}{}", earlier.len())
    } else {
        id
    }
}

fn percent(value: f64) -> i32 {
    // Clamped, so the conversion cannot overflow.
    value.round().clamp(0.0, 100.0) as i32
}

#[cfg(test)]
#[path = "usage_tests.rs"]
mod tests;
