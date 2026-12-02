use super::*;
use pretty_assertions::assert_eq;

#[test]
fn requires_a_positive_reply_for_the_selected_graphics_protocol() {
    use crate::pets::ImageProtocol::Kitty;
    use crate::pets::ImageProtocol::Sixel;
    assert!(confirms_graphics(Kitty, b"\x1b_Gi=23741;OK\x1b\\"));
    assert!(!confirms_graphics(Kitty, b"\x1b_Gi=23740;OK\x1b\\"));
    assert!(!confirms_graphics(Kitty, b"\x1b_Gi=23741;EINVAL\x1b\\"));
    assert!(confirms_graphics(Sixel, b"\x1b[?62;4;22c"));
    assert!(!confirms_graphics(Sixel, b"\x1b[?64;14c"));
    assert!(!confirms_graphics(Sixel, b"\x1b[?1;4"));
}

#[test]
fn zellij_acknowledgements_select_the_protocol_exposed_by_the_pane() {
    use ImageProtocol::*;
    let candidates = candidates(Some(&Multiplexer::Zellij { version: None }));
    assert_eq!(acknowledged(candidates, b"\x1b[?62;52c"), None);
    assert_eq!(acknowledged(candidates, b"\x1b[?62;4;52c"), Some(Sixel));
    for replies in [
        b"\x1b_Gi=23741;OK\x1b\\\x1b[?62;52c".as_slice(),
        b"\x1b[?62;4;52c\x1b_Gi=23741;OK\x1b\\",
    ] {
        assert_eq!(acknowledged(candidates, replies), Some(Kitty));
    }
}
