use super::geometry::{Point, Rect, Size};

pub const DIR_HEADER: f64 = 46.0;
const DIR_PAD: f64 = 34.0;
const GAP_X: f64 = 38.0;
const GAP_Y: f64 = 42.0;
const DIR_GAP: f64 = 96.0;

pub fn masonry(sizes: &[Size], single_directory: bool) -> (Size, Vec<Rect>) {
    let count = sizes.len() as f64;
    let columns = if single_directory {
        (count * 1.8).sqrt().ceil().min(14.0)
    } else {
        count.sqrt().ceil().min(6.0)
    } as usize;
    let mut heights = vec![0.0_f64; columns];
    let mut widths = vec![0.0_f64; columns];
    let mut placements = Vec::with_capacity(sizes.len());
    for &size in sizes {
        let mut column = 0;
        for i in 1..columns {
            if heights[i] < heights[column] {
                column = i;
            }
        }
        let top = -(DIR_HEADER + DIR_PAD + heights[column]);
        placements.push((column, top, size));
        heights[column] += size.height + GAP_Y;
        widths[column] = widths[column].max(size.width);
    }
    let mut left = DIR_PAD;
    let mut offsets = Vec::with_capacity(columns);
    for width in widths {
        offsets.push(left);
        left += width + GAP_X;
    }
    let depth = heights.into_iter().fold(0.0, f64::max);
    let directory = Size {
        width: left - GAP_X + DIR_PAD,
        height: DIR_HEADER + 2.0 * DIR_PAD + depth - GAP_Y,
    };
    let files = placements
        .into_iter()
        .map(|(column, top, size)| Rect {
            left: offsets[column],
            top,
            size,
        })
        .collect();
    (directory, files)
}

#[derive(Clone, Copy)]
struct Segment {
    x: f64,
    depth: f64,
}

pub struct Skyline {
    width: f64,
    // Each segment runs to the next start position or the right edge.
    segments: Vec<Segment>,
}

impl Skyline {
    pub fn new(sizes: impl Iterator<Item = Size>) -> Self {
        let mut area = 0.0;
        let mut width = 1400.0_f64;
        for size in sizes {
            width = width.max(size.width + DIR_GAP);
            area += (size.width + DIR_GAP) * (size.height + DIR_GAP);
        }
        Self {
            width: width.max((area * 2.2).sqrt()),
            segments: vec![Segment { x: 0.0, depth: 0.0 }],
        }
    }

    pub fn place(&mut self, size: Size) -> Point {
        let width = size.width + DIR_GAP;
        // x=0 always fits. Prefer the leftmost placement at equal depth.
        let mut best = Segment {
            x: 0.0,
            depth: f64::INFINITY,
        };
        for (i, start) in self.segments.iter().enumerate() {
            let end = start.x + width;
            if end > self.width + 0.5 {
                break;
            }
            let depth = self.segments[i..]
                .iter()
                .take_while(|s| s.x < end - 0.5)
                .map(|s| s.depth)
                .fold(0.0, f64::max);
            if depth < best.depth - 0.5 {
                best = Segment { x: start.x, depth };
            }
        }
        let end = best.x + width;
        let first = self.segments.partition_point(|s| s.x < best.x);
        let after = self.segments.partition_point(|s| s.x < end);
        let old_depth = self.segments[after - 1].depth;
        let raised = Segment {
            x: best.x,
            depth: best.depth + size.height + DIR_GAP,
        };
        self.segments.splice(first..after, [raised]);
        if end < self.width && self.segments.get(first + 1).is_none_or(|s| s.x > end) {
            self.segments.insert(
                first + 1,
                Segment {
                    x: end,
                    depth: old_depth,
                },
            );
        }
        self.segments
            .dedup_by(|a, b| (a.depth - b.depth).abs() < 0.5);
        Point {
            x: best.x,
            y: -best.depth,
        }
    }
}
