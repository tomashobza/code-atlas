use super::{AtlasIndex, Block, Graph, Layout, Rect, source};
use crate::layout::{
    geometry::Size,
    metrics::{CHAR_WIDTH, LINE_HEIGHT},
};

fn height(items: &[Block]) -> f64 {
    items
        .iter()
        .map(|b| b.frame.size.height + 28.0)
        .sum::<f64>()
        - 28.0
}

fn columns(items: &mut [Block], mut edge: f64, left: bool) {
    if items.is_empty() {
        return;
    }
    let rows = if items.len() == 1 || (items.len() <= 12 && height(items) <= 1300.0) {
        items.len()
    } else if items.len() <= 24 {
        (1..items.len())
            .min_by_key(|&split| height(&items[..split]).max(height(&items[split..])) as usize)
            .unwrap()
    } else {
        items.len().div_ceil(items.len().div_ceil(12))
    };
    let mut remaining = items;
    let mut count = rows;
    while !remaining.is_empty() {
        let (col, rest) = remaining.split_at_mut(count.min(remaining.len()));
        let mut top = height(col) / 2.0;
        let mut width = 0.0_f64;
        for b in col {
            b.frame.left = if left {
                edge - b.frame.size.width
            } else {
                edge
            };
            b.frame.top = top;
            width = width.max(b.frame.size.width);
            top -= b.frame.size.height + 28.0;
        }
        edge += if left { -(width + 48.0) } else { width + 48.0 };
        remaining = rest;
        if remaining.len() <= 12 {
            count = remaining.len();
        }
    }
}

impl Graph {
    pub(super) fn pack(&mut self, layout: &Layout, index: &AtlasIndex) {
        for (i, b) in self.blocks.iter_mut().enumerate() {
            let (start, end) = b.full;
            b.visible = if b.expanded {
                b.full
            } else {
                source::window(start, end, b.highlights[0], b.limit)
            };
            let (first, last) = b.visible;
            let file = &index.files[layout.files[b.file].source];
            let (lines, offset) = b
                .snippet
                .as_ref()
                .map_or((&file.lines, 1), |s| (&s.lines, s.first_line));
            let longest = lines
                .get(first - offset..=last - offset)
                .unwrap_or_default()
                .iter()
                .map(|line| {
                    line.chars()
                        .take(160)
                        .map(|c| if c == '\t' { 2 } else { 1 })
                        .sum::<usize>()
                        .min(160)
                })
                .max()
                .unwrap_or_default();
            let digits = last.to_string().len().max(2);
            let width = (46.0 + (digits + 1 + longest) as f64 * CHAR_WIDTH)
                .ceil()
                .clamp(
                    if i == 0 && b.worker.is_none() {
                        360.0
                    } else {
                        320.0
                    },
                    1240.0,
                );
            b.frame.size = Size {
                width,
                height: (52.0 + (last - first + 1) as f64 * LINE_HEIGHT).ceil(),
            };
        }
        match self.mode {
            super::Mode::Flow(mode) => self.pack_flow(mode),
            super::Mode::Map => self.pack_map(index),
            super::Mode::Reading(_) => self.pack_reading(),
            super::Mode::Symbol => {
                let (focus, rest) = self.blocks.split_first_mut().unwrap();
                focus.frame.left = -focus.frame.size.width / 2.0;
                focus.frame.top = focus.frame.size.height / 2.0;
                let (left, right) = rest.split_at_mut(self.left_count);
                columns(left, focus.frame.left - 180.0, true);
                columns(right, focus.frame.right() + 180.0, false);
            }
        }
        let mut left = 0.0_f64;
        let mut right = 0.0_f64;
        let mut top = 0.0_f64;
        let mut bottom = 0.0_f64;
        for b in &self.blocks {
            left = left.min(b.frame.left);
            right = right.max(b.frame.right());
            top = top.max(b.frame.top);
            bottom = bottom.min(b.frame.bottom());
        }
        self.bounds = Rect {
            left: left - 64.0,
            top: top + 64.0,
            size: Size {
                width: right - left + 128.0,
                height: top - bottom + 128.0,
            },
        };
    }
}
