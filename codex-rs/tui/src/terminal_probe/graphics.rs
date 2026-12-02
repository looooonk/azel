//! Equation images use the protocol acknowledged by the pane during startup.
use crate::pets::ImageProtocol;
use codex_terminal_detection::Multiplexer;

pub(super) fn candidates(multiplexer: Option<&Multiplexer>) -> &'static [ImageProtocol] {
    use ImageProtocol::*;
    match multiplexer {
        // Zellij negotiates graphics with the attached terminal and answers for the pane.
        Some(Multiplexer::Zellij { .. }) => &[Kitty, Sixel],
        Some(Multiplexer::Tmux { .. }) => &[],
        None => match crate::pets::detect_pet_image_support().protocol() {
            Some(Kitty | KittyLocalFile) => &[Kitty],
            Some(Sixel) => &[Sixel],
            None => &[],
        },
    }
}

pub(super) fn acknowledged(protocols: &[ImageProtocol], replies: &[u8]) -> Option<ImageProtocol> {
    protocols
        .iter()
        .copied()
        .find(|&protocol| confirms_graphics(protocol, replies))
}

fn confirms_graphics(protocol: ImageProtocol, replies: &[u8]) -> bool {
    match protocol {
        ImageProtocol::Kitty | ImageProtocol::KittyLocalFile => replies
            .windows(b"\x1b_Gi=23741;OK\x1b\\".len())
            .any(|s| s == b"\x1b_Gi=23741;OK\x1b\\"),
        ImageProtocol::Sixel => replies
            .windows(3)
            .enumerate()
            .filter(|(_, s)| *s == b"\x1b[?")
            .any(|(at, _)| {
                let rest = &replies[at + 3..];
                rest.iter().position(|&b| b == b'c').is_some_and(|end| {
                    rest[..end].iter().all(|b| b.is_ascii_digit() || *b == b';')
                        && rest[..end].split(|b| *b == b';').skip(1).any(|v| v == b"4")
                })
            }),
    }
}

#[cfg(test)]
#[path = "graphics_tests.rs"]
mod tests;
