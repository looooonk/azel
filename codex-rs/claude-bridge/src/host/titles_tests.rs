use super::clean_title;
use pretty_assertions::assert_eq;

#[test]
fn only_bounded_plain_suggestions_are_accepted() {
    assert_eq!(clean_title(" \"Résumé\"\n"), Some("Résumé".to_string()));
    for bad in [" ", "two\nlines", "invisible\x1bcontrol", &"x".repeat(8193)] {
        assert_eq!(clean_title(bad), None);
    }
}
