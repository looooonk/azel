use super::*;
use pretty_assertions::assert_eq;

fn text(text: &str) -> UserInput {
    UserInput::Text {
        text: text.to_string(),
        text_elements: Vec::new(),
    }
}

#[test]
fn joins_text_mentions_and_skills() {
    let input = [
        text("Read "),
        UserInput::Mention {
            name: "fixture.txt".to_string(),
            path: "fixture.txt".to_string(),
        },
        text(" then run "),
        UserInput::Skill {
            name: "review".to_string(),
            path: "/skills/review/SKILL.md".into(),
        },
    ];
    assert_eq!(
        prompt_blocks(&input).unwrap(),
        vec![ContentBlock::Text {
            text: "Read @fixture.txt then run /review".to_string()
        }]
    );
}

#[test]
fn sends_images_as_image_blocks_after_the_text() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("shot.jpg");
    std::fs::write(&path, [1, 2, 3]).unwrap();
    let input = [
        UserInput::LocalImage { detail: None, path },
        text("what is this?"),
    ];
    assert_eq!(
        prompt_blocks(&input).unwrap(),
        vec![
            ContentBlock::Text {
                text: "what is this?".to_string()
            },
            ContentBlock::Image {
                data: "AQID".to_string(),
                mime_type: "image/jpeg".to_string(),
            },
        ]
    );
}

#[test]
fn says_what_antigravity_cannot_take() {
    let error = prompt_blocks(&[UserInput::LocalAudio {
        path: "/tmp/a.wav".into(),
    }])
    .unwrap_err();
    assert_eq!(
        error.to_string(),
        "Antigravity sessions do not accept audio"
    );
}
