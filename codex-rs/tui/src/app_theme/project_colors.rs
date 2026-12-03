//! Named project colors shared by the dashboard and its swatch picker.
use crate::terminal_palette::best_color;
use azel_projects::Project;
use ratatui::style::Color;

pub(crate) const COLORS: [(&str, (u8, u8, u8), Color); 15] = [
    ("red", (242, 111, 117), Color::LightRed),
    ("orange", (245, 153, 78), Color::LightRed),
    ("amber", (232, 175, 74), Color::Yellow),
    ("yellow", (231, 212, 101), Color::LightYellow),
    ("lime", (174, 204, 98), Color::LightGreen),
    ("green", (105, 186, 122), Color::Green),
    ("mint", (123, 216, 172), Color::LightGreen),
    ("teal", (77, 184, 177), Color::Cyan),
    ("cyan", (111, 209, 231), Color::LightCyan),
    ("blue", (116, 165, 244), Color::LightBlue),
    ("indigo", (143, 147, 239), Color::Blue),
    ("purple", (180, 142, 240), Color::Magenta),
    ("magenta", (216, 126, 215), Color::LightMagenta),
    ("pink", (234, 144, 192), Color::LightMagenta),
    ("gray", (168, 175, 190), Color::Gray),
];

fn display_color(rgb: (u8, u8, u8), ansi: Color) -> Color {
    match best_color(rgb) {
        Color::Reset => ansi,
        color => color,
    }
}

pub(crate) fn swatch(index: usize) -> Color {
    let (_, rgb, ansi) = COLORS[index];
    display_color(rgb, ansi)
}

pub(crate) fn name(project: &Project) -> Option<&str> {
    let value = project
        .metadata
        .get("appearance.color")
        .or_else(|| project.metadata.get("color"))?;
    Some(match value.as_str() {
        "violet" => "purple",
        "grey" => "gray",
        value => value,
    })
}

pub(crate) fn color(project: &Project) -> Color {
    let value = name(project);
    if let Some(index) = COLORS.iter().position(|(name, ..)| Some(*name) == value) {
        return swatch(index);
    }
    // Older imports may use arbitrary terminal colors.
    match value.and_then(|s| s.parse().ok()) {
        Some(color @ Color::Rgb(r, g, b)) => display_color((r, g, b), color),
        Some(color) => color,
        None => super::palette().text,
    }
}
