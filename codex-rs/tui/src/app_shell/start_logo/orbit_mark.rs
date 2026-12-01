//! Azel's orbit mark drawn in braille dots.
//!
//! The mark is a circular orbit seen at a tilt, so it appears as an ellipse. Seen at that tilt, a
//! planet moving at a steady angular speed already covers less screen distance around the ends of
//! the ellipse than along its long sides. The planet also eases its angular speed down at the ends
//! and up along the sides to deepen that slowdown.

use std::f32::consts::TAU;

/// Semi-minor axis of the projected orbit, in units of its semi-major axis.
const MINOR_AXIS: f32 = 0.443;
/// How far the major axis rises toward the right, in degrees.
const TILT_DEGREES: f32 = 35.0;
/// The planet's angle in the README logo, measured from the orbit's upper-right end.
const PLANET_START_DEGREES: f32 = 41.4;
/// Logo frames per revolution. Frames advance every 40 ms, so one revolution takes 4.4 seconds.
const FRAMES_PER_ORBIT: usize = 110;
/// How far the planet's angular speed swings from its mean: it falls to `1 - EASING` times the
/// mean at the ends of the orbit and rises to `1 + EASING` times along the long sides.
const EASING: f32 = 0.5;

/// Braille dot bits by row within a cell, then by column.
const DOT_BITS: [[u8; 2]; 4] = [[0x01, 0x08], [0x02, 0x10], [0x04, 0x20], [0x40, 0x80]];

/// One size of the mark. Widths and heights are in cells, everything else in braille dots, which
/// are close to square in common terminal fonts.
struct Size {
    width: u16,
    height: u16,
    /// Half the thickness of the orbit line.
    stroke: f32,
    planet_radius: f32,
    /// Space between the planet and each cut end of the orbit.
    clearance: f32,
}

/// Largest first. The large mark keeps the README proportions; the smaller ones enlarge the
/// planet and its gap so the planet stays distinct from the line.
const SIZES: [Size; 3] = [
    Size {
        width: 22,
        height: 9,
        stroke: 1.0,
        planet_radius: 3.35,
        clearance: 1.4,
    },
    Size {
        width: 12,
        height: 5,
        stroke: 0.7,
        planet_radius: 2.2,
        clearance: 2.0,
    },
    Size {
        width: 8,
        height: 3,
        stroke: 0.55,
        planet_radius: 1.6,
        clearance: 1.6,
    },
];

/// One frame of the mark as braille cells.
pub(super) struct OrbitMark {
    width: u16,
    height: u16,
    cells: Vec<u8>,
}

impl OrbitMark {
    /// Draws the largest mark that fits in `width` × `height` cells, with the planet where it is
    /// at animation `frame`. Frame 0 matches the README logo.
    ///
    /// Returns `None` when even the smallest mark does not fit.
    pub(super) fn fitting(width: u16, height: u16, frame: usize) -> Option<Self> {
        let size = SIZES
            .iter()
            .find(|size| size.width <= width && size.height <= height)?;
        Some(Self::draw(size, planet_angle(frame)))
    }

    pub(super) fn width(&self) -> u16 {
        self.width
    }

    pub(super) fn height(&self) -> u16 {
        self.height
    }

    /// Returns the glyph at a cell of the mark, or `None` when the cell is blank.
    pub(super) fn glyph(&self, column: usize, row: usize) -> Option<char> {
        let bits = *self.cells.get(row * usize::from(self.width) + column)?;
        if bits == 0 {
            return None;
        }
        char::from_u32(0x2800 | u32::from(bits))
    }

    /// Lights each dot whose centre lies on the planet or on the orbit line outside the planet's
    /// gap. Positions are measured along the orbit's axes in units of its semi-major axis, and
    /// multiplied by `scale` to compare against sizes in dots.
    fn draw(size: &Size, planet_angle: f32) -> Self {
        let (sin_tilt, cos_tilt) = TILT_DEGREES.to_radians().sin_cos();
        let dots_wide = 2 * size.width;
        let dots_tall = 4 * size.height;
        let center_x = f32::from(dots_wide) / 2.0;
        let center_y = f32::from(dots_tall) / 2.0;
        // Leave room for the planet to overhang the orbit wherever it is.
        let scale = ((center_x - size.planet_radius) / cos_tilt.hypot(MINOR_AXIS * sin_tilt))
            .min((center_y - size.planet_radius) / sin_tilt.hypot(MINOR_AXIS * cos_tilt));
        let planet = (planet_angle.cos(), MINOR_AXIS * planet_angle.sin());
        let gap = size.planet_radius + size.clearance;
        let distance_to_planet = |u: f32, v: f32| (u - planet.0).hypot(v - planet.1) * scale;

        let mut cells = vec![0; usize::from(size.width) * usize::from(size.height)];
        for dot_y in 0..dots_tall {
            for dot_x in 0..dots_wide {
                let x = (f32::from(dot_x) + 0.5 - center_x) / scale;
                let y = (center_y - f32::from(dot_y) - 0.5) / scale;
                let u = x * cos_tilt + y * sin_tilt;
                let v = y * cos_tilt - x * sin_tilt;
                let lit = distance_to_planet(u, v) <= size.planet_radius
                    || orbit_point_near(u, v, size.stroke / scale)
                        .is_some_and(|(u, v)| distance_to_planet(u, v) > gap);
                if lit {
                    let cell =
                        usize::from(dot_y / 4) * usize::from(size.width) + usize::from(dot_x / 2);
                    cells[cell] |= DOT_BITS[usize::from(dot_y % 4)][usize::from(dot_x % 2)];
                }
            }
        }
        Self {
            width: size.width,
            height: size.height,
            cells,
        }
    }
}

/// Returns the planet's angle from the orbit's upper-right end at `frame`.
///
/// The phase advances uniformly, and easing it by `sin 2φ` slows the planet at phases 0 and π,
/// which are the ends of the orbit.
fn planet_angle(frame: usize) -> f32 {
    let start = PLANET_START_DEGREES.to_radians();
    // Find the phase that eases to the README pose. The easing's slope stays within
    // 1 ± EASING, so this fixed-point iteration converges.
    let start_phase = (0..12).fold(start, |phase, _| start + EASING / 2.0 * (2.0 * phase).sin());
    let phase = start_phase + TAU * (frame % FRAMES_PER_ORBIT) as f32 / FRAMES_PER_ORBIT as f32;
    phase - EASING / 2.0 * (2.0 * phase).sin()
}

/// Returns the point on the orbit nearest `(u, v)` when it lies within `reach`.
///
/// Uses a first-order estimate from the ellipse's implicit equation, which stays accurate within a
/// stroke width of the curve. Cutting the gap by this point rather than by the dot itself keeps
/// the orbit's cut ends square to the line instead of leaving stray dots beside the planet.
fn orbit_point_near(u: f32, v: f32, reach: f32) -> Option<(f32, f32)> {
    let level = u * u + (v / MINOR_AXIS).powi(2) - 1.0;
    let gradient = (2.0 * u, 2.0 * v / MINOR_AXIS.powi(2));
    let gradient_squared = gradient.0 * gradient.0 + gradient.1 * gradient.1;
    // At the ellipse's centre the gradient vanishes and the distance is infinite.
    if level.abs() > reach * gradient_squared.sqrt() {
        return None;
    }
    let step = level / gradient_squared;
    Some((u - step * gradient.0, v - step * gradient.1))
}

#[cfg(test)]
#[path = "orbit_mark_tests.rs"]
mod tests;
