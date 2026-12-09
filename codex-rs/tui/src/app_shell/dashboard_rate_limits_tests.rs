use super::*;
use pretty_assertions::assert_eq;

#[test]
fn usage_bar_rounds_to_nearest_segment_and_clamps_to_ten_segments() {
    let cases = [
        (-10, 0),
        (0, 0),
        (1, 0),
        (4, 0),
        (5, 1),
        (10, 1),
        (14, 1),
        (15, 2),
        (41, 4),
        (45, 5),
        (50, 5),
        (82, 8),
        (85, 9),
        (95, 10),
        (99, 10),
        (100, 10),
        (120, 10),
    ];

    assert_eq!(
        cases.map(|(used_percent, _)| usage_bar_spans(used_percent, palette::purple())),
        cases.map(|(_, filled_segments)| [
            USAGE_BAR_SEGMENT
                .repeat(filled_segments)
                .fg(palette::purple()),
            USAGE_BAR_SEGMENT
                .repeat(USAGE_BAR_SEGMENTS.saturating_sub(filled_segments))
                .fg(palette::border()),
        ]),
    );
}

#[test]
fn usage_bar_renders_exactly_ten_visible_chunks() {
    assert!((-10..=110).all(|used_percent| {
        Line::from(Vec::from(usage_bar_spans(used_percent, palette::purple()))).width()
            == USAGE_BAR_SEGMENTS
    }));
}

#[test]
fn usage_bar_styles_filled_and_empty_blocks() {
    assert_eq!(
        usage_bar_spans(/*used_percent*/ 82, palette::purple()),
        ["━━━━━━━━".fg(palette::purple()), "━━".fg(palette::border()),],
    );
}

#[test]
fn quota_bar_and_percentage_follow_usage_severity_thresholds() {
    let cases = [
        (49, palette::success()),
        (50, palette::cyan()),
        (74, palette::cyan()),
        (75, palette::purple()),
        (89, palette::purple()),
        (90, palette::error()),
    ];

    assert_eq!(
        cases.map(|(used_percent, _)| {
            let limit = RateLimitSnapshot {
                normal_model_slug: None,
                spend_control_reached: None,

                limit_id: Some("codex".to_string()),
                limit_name: Some("Codex".to_string()),
                primary: Some(codex_app_server_protocol::RateLimitWindow {
                    used_percent,
                    window_duration_mins: None,
                    resets_at: None,
                }),
                secondary: None,
                credits: None,
                individual_limit: None,
                plan_type: None,
                rate_limit_reached_type: None,
            };
            let line = rate_limit_lines(
                std::slice::from_ref(&limit),
                /*width*/ 100,
                /*current_time_at*/ 0,
            )
            .into_iter()
            .next()
            .expect("rate limit should render");
            let bar_color = line
                .spans
                .iter()
                .find(|span| span.content.contains('━'))
                .and_then(|span| span.style.fg);
            let percentage_color = line
                .spans
                .iter()
                .find(|span| span.content.contains('%'))
                .and_then(|span| span.style.fg);
            (bar_color, percentage_color)
        }),
        cases.map(|(_, expected_color)| (Some(expected_color), Some(expected_color))),
    );
}

#[test]
fn rows_put_bar_before_right_aligned_percentage_type_and_reset_countdown() {
    const CURRENT_TIME_AT: i64 = 1_900_000_000;
    let limit = RateLimitSnapshot {
        normal_model_slug: None,
        spend_control_reached: None,

        limit_id: Some("gpt-5.3-codex-spark".to_string()),
        limit_name: Some("GPT-5.3-Codex-Spark".to_string()),
        primary: Some(codex_app_server_protocol::RateLimitWindow {
            used_percent: 82,
            window_duration_mins: Some(300),
            resets_at: Some(CURRENT_TIME_AT + 3 * 24 * 60 * 60 + 5 * 60 * 60),
        }),
        secondary: Some(codex_app_server_protocol::RateLimitWindow {
            used_percent: 5,
            window_duration_mins: Some(10_080),
            resets_at: Some(CURRENT_TIME_AT + 5 * 60 * 60),
        }),
        credits: None,
        individual_limit: None,
        plan_type: None,
        rate_limit_reached_type: None,
    };

    assert_eq!(
        rate_limit_lines(
            std::slice::from_ref(&limit),
            /*width*/ 100,
            CURRENT_TIME_AT
        )
        .into_iter()
        .map(|line| line.to_string())
        .collect::<Vec<_>>(),
        vec![
            "━━━━━━━━━━ 82% ◆ GPT-5.3-Codex-Spark 3d 5h".to_string(),
            "━━━━━━━━━━  5% ◆ GPT-5.3-Codex-Spark 5h".to_string(),
        ],
    );
}

#[test]
fn single_digit_percentages_have_only_one_space_before_the_type() {
    let limit = RateLimitSnapshot {
        normal_model_slug: None,
        spend_control_reached: None,

        limit_id: Some("codex".to_string()),
        limit_name: None,
        primary: Some(codex_app_server_protocol::RateLimitWindow {
            used_percent: 5,
            window_duration_mins: None,
            resets_at: None,
        }),
        secondary: Some(codex_app_server_protocol::RateLimitWindow {
            used_percent: 8,
            window_duration_mins: None,
            resets_at: None,
        }),
        credits: None,
        individual_limit: None,
        plan_type: None,
        rate_limit_reached_type: None,
    };

    assert_eq!(
        rate_limit_lines(std::slice::from_ref(&limit), /*width*/ 100, 0)
            .into_iter()
            .map(|line| line.to_string())
            .collect::<Vec<_>>(),
        vec![
            "━━━━━━━━━━ 5% ◆ Codex unknown".to_string(),
            "━━━━━━━━━━ 8% ◆ Codex unknown".to_string(),
        ],
    );
}

#[test]
fn reset_countdown_rounds_up_partial_hours_and_handles_missing_or_elapsed_resets() {
    const CURRENT_TIME_AT: i64 = 1_900_000_000;
    const SEVEN_DAYS: i64 = 7 * 24 * 60 * 60;

    assert_eq!(
        [
            format_time_left(
                Some(CURRENT_TIME_AT + 3 * 24 * 60 * 60 + 5 * 60 * 60 + 59 * 60),
                CURRENT_TIME_AT,
            ),
            format_time_left(Some(CURRENT_TIME_AT + 59 * 60), CURRENT_TIME_AT),
            format_time_left(Some(CURRENT_TIME_AT + SEVEN_DAYS), CURRENT_TIME_AT),
            format_time_left(Some(CURRENT_TIME_AT + SEVEN_DAYS - 1), CURRENT_TIME_AT),
            format_time_left(Some(CURRENT_TIME_AT - 60), CURRENT_TIME_AT),
            format_time_left(None, CURRENT_TIME_AT),
        ],
        [
            "3d 6h".to_string(),
            "1h".to_string(),
            "7d 0h".to_string(),
            "7d 0h".to_string(),
            "0h".to_string(),
            "unknown".to_string(),
        ],
    );
}

#[test]
fn quota_details_render_on_a_separate_indented_line() {
    let limit = RateLimitSnapshot {
        normal_model_slug: None,
        spend_control_reached: None,

        limit_id: Some("codex".to_string()),
        limit_name: None,
        primary: Some(codex_app_server_protocol::RateLimitWindow {
            used_percent: 50,
            window_duration_mins: Some(60),
            resets_at: Some(1_900_003_600),
        }),
        secondary: None,
        credits: None,
        individual_limit: Some(codex_app_server_protocol::SpendControlLimitSnapshot {
            limit: "$100.00".to_string(),
            used: "$25.00".to_string(),
            remaining_percent: 75,
            resets_at: 1_900_000_000,
        }),
        plan_type: None,
        rate_limit_reached_type: None,
    };

    assert_eq!(
        rate_limit_lines(
            std::slice::from_ref(&limit),
            /*width*/ 100,
            /*current_time_at*/ 1_900_000_000
        )
        .into_iter()
        .map(|line| line.to_string())
        .collect::<Vec<_>>(),
        vec![
            "━━━━━━━━━━ 50% ◆ Codex 1h".to_string(),
            "  spend 75% left".to_string(),
        ],
    );
}

#[test]
fn both_subscriptions_share_percent_name_and_countdown_columns() {
    const CURRENT_TIME_AT: i64 = 1_900_000_000;
    let limit =
        |limit_id: &str, limit_name: Option<&str>, used_percent, hours: i64| RateLimitSnapshot {
            limit_id: Some(limit_id.to_string()),
            limit_name: limit_name.map(str::to_string),
            normal_model_slug: None,
            primary: Some(codex_app_server_protocol::RateLimitWindow {
                used_percent,
                window_duration_mins: None,
                resets_at: Some(CURRENT_TIME_AT + hours * 60 * 60),
            }),
            secondary: None,
            credits: None,
            individual_limit: None,
            spend_control_reached: None,
            plan_type: None,
            rate_limit_reached_type: None,
        };
    let limits = [
        limit("codex", None, 37, 138),
        limit(
            azel_claude_bridge::CLAUDE_LIMIT_ID,
            Some("Claude Code"),
            7,
            69,
        ),
    ];

    assert_eq!(
        rate_limit_lines(&limits, /*width*/ 52, CURRENT_TIME_AT)
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>(),
        vec![
            "━━━━━━━━━━ 37% ◆ Codex       5d 18h".to_string(),
            "━━━━━━━━━━  7% ✳ Claude Code 2d 21h".to_string(),
        ]
    );
}

#[test]
fn antigravity_groups_carry_its_icon_beside_the_other_subscriptions() {
    const CURRENT_TIME_AT: i64 = 1_900_000_000;
    let window = |used_percent, minutes, hours: Option<i64>| {
        Some(codex_app_server_protocol::RateLimitWindow {
            used_percent,
            window_duration_mins: Some(minutes),
            resets_at: hours.map(|hours| CURRENT_TIME_AT + hours * 60 * 60),
        })
    };
    let limit = |limit_id: &str, limit_name: Option<&str>, primary, secondary| RateLimitSnapshot {
        limit_id: Some(limit_id.to_string()),
        limit_name: limit_name.map(str::to_string),
        normal_model_slug: None,
        primary,
        secondary,
        credits: None,
        individual_limit: None,
        spend_control_reached: None,
        plan_type: None,
        rate_limit_reached_type: None,
    };
    let limits = [
        limit("codex", None, window(37, 10_080, Some(138)), None),
        limit(
            azel_claude_bridge::CLAUDE_LIMIT_ID,
            Some("Claude Code"),
            window(7, 10_080, Some(69)),
            None,
        ),
        limit(
            azel_antigravity_bridge::ANTIGRAVITY_LIMIT_ID,
            Some("Gemini"),
            window(12, 300, Some(4)),
            window(38, 10_080, Some(147)),
        ),
        limit(
            "antigravity-claude-and-gpt",
            Some("Claude and GPT"),
            window(0, 300, None),
            window(0, 10_080, None),
        ),
    ];

    assert_eq!(
        rate_limit_lines(&limits, /*width*/ 47, CURRENT_TIME_AT)
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>(),
        vec![
            "━━━━━━━━━━ 37% ◆ Codex          5d 18h".to_string(),
            "━━━━━━━━━━  7% ✳ Claude Code    2d 21h".to_string(),
            "━━━━━━━━━━ 12% ▲ Gemini         4h".to_string(),
            "━━━━━━━━━━ 38% ▲ Gemini         6d 3h".to_string(),
            "━━━━━━━━━━  0% ▲ Claude and GPT unknown".to_string(),
            "━━━━━━━━━━  0% ▲ Claude and GPT unknown".to_string(),
        ]
    );
}
