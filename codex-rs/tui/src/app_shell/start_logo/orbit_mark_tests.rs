use super::*;
use pretty_assertions::assert_eq;

fn lines(mark: &OrbitMark) -> String {
    (0..usize::from(mark.height()))
        .map(|row| {
            (0..usize::from(mark.width()))
                .map(|column| mark.glyph(column, row).unwrap_or(' '))
                .collect::<String>()
                .trim_end()
                .to_owned()
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn large_mark(frame: usize) -> String {
    lines(&OrbitMark::fitting(/*width*/ 22, /*height*/ 9, frame).expect("large mark fits"))
}

#[test]
fn planet_circles_the_tilted_orbit_once_per_revolution() {
    // Equal time steps: the planet covers far more of the screen along the long sides of the
    // orbit than around its ends.
    let frames = (0..FRAMES_PER_ORBIT)
        .step_by(FRAMES_PER_ORBIT / 10)
        .map(|frame| format!("frame {frame}\n{}", large_mark(frame)))
        .collect::<Vec<_>>()
        .join("\n\n");
    insta::assert_snapshot!("orbit_frames", frames);
    assert_eq!(large_mark(FRAMES_PER_ORBIT), large_mark(0));
}

#[test]
fn panes_smaller_than_the_smallest_mark_draw_nothing() {
    assert!(OrbitMark::fitting(/*width*/ 7, /*height*/ 9, /*frame*/ 0).is_none());
    assert!(OrbitMark::fitting(/*width*/ 22, /*height*/ 2, /*frame*/ 0).is_none());
}
