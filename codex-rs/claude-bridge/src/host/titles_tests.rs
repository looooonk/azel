use super::clean_title;
use pretty_assertions::assert_eq;

#[test]
fn only_short_plain_titles_are_accepted() {
    assert_eq!(clean_title(" \"Résumé\"\n"), Some("Résumé".to_string()));
    for bad in [" ", "two\nlines", "invisible\x1bcontrol", &"x".repeat(37)] {
        assert_eq!(clean_title(bad), None);
    }
}
