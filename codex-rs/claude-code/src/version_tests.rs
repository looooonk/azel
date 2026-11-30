use super::*;
use pretty_assertions::assert_eq;

fn version(text: &str) -> ClaudeCodeVersion {
    ClaudeCodeVersion(Version::parse(text).expect("valid test version"))
}

#[test]
fn parses_the_version_command_output() {
    assert_eq!(
        ClaudeCodeVersion::parse_version_output("2.1.332 (Claude Code)\n"),
        Ok(version("2.1.332"))
    );
}

#[test]
fn rejects_output_without_a_version() {
    assert_eq!(
        ClaudeCodeVersion::parse_version_output("claude: command not found\nmore"),
        Err("claude: command not found".to_string())
    );
    assert_eq!(
        ClaudeCodeVersion::parse_version_output(""),
        Err(String::new())
    );
}

#[test]
fn classifies_releases_against_the_supported_range() {
    let supported = supported_versions();
    assert_eq!(supported.minimum.compatibility(), Compatibility::Supported);
    assert_eq!(supported.tested.compatibility(), Compatibility::Supported);

    let older = ClaudeCodeVersion(Version {
        patch: MINIMUM.patch - 1,
        ..MINIMUM
    });
    assert_eq!(
        older.compatibility(),
        Compatibility::TooOld {
            minimum: supported.minimum
        }
    );

    let newer = ClaudeCodeVersion(Version {
        patch: TESTED.patch + 1,
        ..TESTED
    });
    assert_eq!(
        newer.compatibility(),
        Compatibility::Untested {
            tested: supported.tested
        }
    );
}

#[test]
fn a_prerelease_of_the_minimum_is_too_old() {
    let prerelease = version(&format!("{MINIMUM}-beta.1"));
    assert_eq!(
        prerelease.compatibility(),
        Compatibility::TooOld {
            minimum: supported_versions().minimum
        }
    );
}
