use super::geometry::{Rect, Size};

// Fixed 12-unit JetBrains Mono cells, independent of display scaling.
pub const CHAR_WIDTH: f64 = 7.2;
pub const LINE_HEIGHT: f64 = 15.5;
pub const HEADER: f64 = 28.0;
pub const PADDING: f64 = 10.0;
pub const LEFT_INSET: f64 = 14.0;
pub const MAX_COLUMNS: usize = 96;
const TAB_WIDTH: usize = 2;

pub fn file_size(lines: &[String]) -> Size {
    let columns = lines
        .iter()
        .map(|line| {
            let mut width = 0;
            for ch in line.chars() {
                width += if ch == '\t' { TAB_WIDTH } else { 1 };
                if width >= MAX_COLUMNS {
                    return MAX_COLUMNS;
                }
            }
            width
        })
        .max()
        .unwrap_or(0);
    Size {
        width: (LEFT_INSET + columns.max(24) as f64 * CHAR_WIDTH + PADDING)
            .clamp(180.0, 710.0)
            .ceil(),
        height: (HEADER + PADDING * 2.0 + lines.len().max(1) as f64 * LINE_HEIGHT).ceil(),
    }
}

pub fn line_top(frame: Rect, line: usize) -> f64 {
    frame.top - HEADER - PADDING - (line - 1) as f64 * LINE_HEIGHT
}

// Index columns count UTF-16 code units. A tab occupies two display cells.
pub fn token_rect(frame: Rect, text: &str, line: usize, start: usize, end: usize) -> Rect {
    let mut units = text.encode_utf16();
    let mut width = |count| {
        units
            .by_ref()
            .take(count)
            .map(|unit| if unit == 9 { TAB_WIDTH } else { 1 })
            .sum::<usize>()
    };
    let left = frame.left + LEFT_INSET + width(start) as f64 * CHAR_WIDTH;
    let desired = width(end.saturating_sub(start)) as f64 * CHAR_WIDTH;
    Rect {
        left,
        top: line_top(frame, line),
        size: Size {
            width: desired.min(frame.right() - PADDING - left).max(CHAR_WIDTH),
            height: LINE_HEIGHT,
        },
    }
}
