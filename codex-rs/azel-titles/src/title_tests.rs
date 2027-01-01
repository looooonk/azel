use super::*;
use pretty_assertions::assert_eq;

#[test]
fn language_comes_from_prose_or_the_desktop_detector() {
    let english =
        "Follow `AGENTS.md`. Pursue a resolution to the reconstruction conjecture. Aim high.";
    assert_eq!(TitlePrompt::new(english, None).language, Some(Lang::Eng));
    assert_eq!(TitlePrompt::new("API", None).language, None);
    assert_eq!(TitlePrompt::new(english, Some("und")).language, None);
    assert_eq!(
        TitlePrompt::new("版本", Some("zho")).language,
        Some(Lang::Cmn)
    );
    assert_eq!(
        TitlePrompt::new("OAuth", Some("nld")).language,
        Some(Lang::Nld)
    );
}

#[test]
fn shared_scripts_and_mixed_technical_terms_are_ambiguous() {
    for (code, title) in [
        ("fra", "Compilation lente en Rust"),
        ("jpn", "再構成予想"),
        ("jpn", "GitHub の設定"),
        ("kor", "GitHub OAuth 인증"),
        ("kor", "GitHub OAuth"),
        ("und", "攻克重构猜想的关键缺口"),
    ] {
        assert!(!TitlePrompt::new("GitHub OAuth", Some(code)).script_mismatch(title));
    }
}

#[tokio::test]
async fn retries_a_clear_mismatch_once_and_respects_cancellation() {
    let request = TitlePrompt::new("Reconstruction conjecture", Some("eng"));
    let mut attempts = Vec::new();
    let title = request
        .generate(|_, prompt| {
            attempts.push(prompt);
            std::future::ready(Some(
                if attempts.len() == 1 {
                    "攻克重构猜想的关键缺口"
                } else {
                    "Reconstruction conjecture"
                }
                .to_string(),
            ))
        })
        .await;
    assert_eq!(title.as_deref(), Some("Reconstruction conjecture"));
    assert_eq!(attempts.len(), 2);
    assert!(attempts[0].contains("in English"));
    assert!(attempts[1].contains("native script"));

    let mut calls = 0;
    let result = request
        .generate(|_, _| {
            calls += 1;
            std::future::ready(Some("再構成予想".to_string()))
        })
        .await;
    assert_eq!((calls, result), (2, None));

    let result = request
        .generate(|_, _| {
            calls += 1;
            std::future::ready(None)
        })
        .await;
    assert_eq!((calls, result), (3, None));
}

#[tokio::test]
async fn corrects_overlong_titles_without_ever_saving_a_truncated_word() {
    let request = TitlePrompt::new("Analiza la demostración", Some("spa"));
    let long = "Laguna en conjetura de reconstrucción";
    let title = request
        .generate(|attempt, prompt| {
            let candidate = if attempt == 0 {
                long
            } else {
                assert!(prompt.contains("in Spanish"));
                assert!(prompt.contains("one or two words"));
                "Reconstrucción"
            };
            std::future::ready(Some(candidate.to_string()))
        })
        .await;
    assert_eq!(title.as_deref(), Some("Reconstrucción"));
    assert_eq!(
        request
            .generate(|_, _| std::future::ready(Some(long.to_string())))
            .await,
        None
    );
}
