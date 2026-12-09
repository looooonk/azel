use super::*;
use pretty_assertions::assert_eq;

const USAGE: &str = include_str!("../tests/fixtures/1.5.26/usage.json");

#[test]
fn reads_each_group_of_models_in_order() {
    let report = QuotaReport::parse(USAGE).unwrap();
    // Thousandths, so the comparison does not hinge on float parsing.
    let groups: Vec<_> = report
        .groups
        .iter()
        .map(|group| {
            let buckets: Vec<_> = group
                .buckets
                .iter()
                .map(|bucket| {
                    (
                        bucket.id.as_str(),
                        bucket.window.as_deref(),
                        bucket
                            .remaining_fraction
                            .map(|left| (left * 1000.0).round()),
                        bucket.reset_time.as_deref(),
                        bucket.disabled,
                    )
                })
                .collect();
            (group.name.as_str(), buckets)
        })
        .collect();
    assert_eq!(
        groups,
        vec![
            (
                "Gemini Models",
                vec![
                    (
                        "gemini-weekly",
                        Some("weekly"),
                        Some(998.0),
                        Some("2026-12-15T19:54:07Z"),
                        false,
                    ),
                    (
                        "gemini-5h",
                        Some("5h"),
                        Some(999.0),
                        Some("2026-12-09T20:32:00Z"),
                        false,
                    ),
                ],
            ),
            (
                "Claude and GPT models",
                vec![
                    ("3p-weekly", Some("weekly"), Some(1000.0), None, false),
                    ("3p-5h", Some("5h"), Some(1000.0), None, false),
                ],
            ),
        ]
    );
}

#[test]
fn reads_limits_counted_in_units_and_disabled_limits() {
    let report = QuotaReport::parse(
        r#"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"name":"Credits",
        "buckets":[{"id":"credits","remaining_amount":40,"disabled":true}]}]}}}"#,
    )
    .unwrap();
    assert_eq!(
        report.groups[0].buckets,
        vec![QuotaBucket {
            id: "credits".to_string(),
            window: None,
            remaining_fraction: None,
            reset_time: None,
            disabled: true,
        }]
    );
}

#[test]
fn reports_why_no_quota_came_back() {
    let message = |output: &str| QuotaReport::parse(output).unwrap_err().to_string();
    assert_eq!(
        message(
            r#"{"status":"ERROR","response":"usage is not available when signed in with an API key"}"#
        ),
        "Antigravity did not report your quota: \
         usage is not available when signed in with an API key"
    );
    assert_eq!(
        message(r#"{"status":"ERROR","response":""}"#),
        "Antigravity did not report your quota: ERROR"
    );
    assert_eq!(
        message("error: not signed in\n"),
        "Antigravity did not report your quota: error: not signed in"
    );
    assert_eq!(
        message(""),
        "Antigravity did not report your quota: agy usage printed nothing"
    );
}

#[cfg(unix)]
#[tokio::test]
async fn asks_the_installed_cli_for_its_quota() {
    use crate::test_support::write_executable;

    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("agy");
    let usage = dir.path().join("usage.json");
    std::fs::write(&usage, USAGE).unwrap();
    write_executable(
        &path,
        &format!(
            "#!/bin/sh\n\
             if [ \"$1\" = --version ]; then echo 1.5.26; exit 0; fi\n\
             if [ \"$1 $2\" = 'usage --json' ]; then cat '{}'; exit 0; fi\n\
             echo 'Start the Agent Client Protocol (ACP) stdio server'\n",
            usage.display()
        ),
    );
    let binary = AntigravityBinary::at_path(&path).await.unwrap();
    assert_eq!(
        binary.quota().await.unwrap(),
        QuotaReport::parse(USAGE).unwrap()
    );
}
