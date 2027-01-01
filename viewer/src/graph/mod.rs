pub mod flow;
pub(crate) mod review;
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Mode {
    Flow(flow::Flow),
    Symbol,
    Map,
    Reading(usize),
}
mod packing;
mod source;

use crate::{
    layout::{
        Layout,
        geometry::{Point, Rect, Size},
        metrics::{LINE_HEIGHT, line_top},
    },
    model::{AtlasIndex, AtlasSymbol},
};
use std::collections::{BTreeMap, HashMap, HashSet};

#[derive(Clone)]
pub struct Block {
    pub worker: Option<String>,
    pub snippet: Option<crate::model::AtlasReadingBlock>,
    pub file: usize,
    pub name: String,
    pub badge: String,
    pub highlights: Vec<usize>,
    full: (usize, usize),
    pub visible: (usize, usize),
    limit: usize,
    pub expanded: bool,
    pub frame: Rect,
}

impl Block {
    fn new(
        file: usize,
        name: &str,
        badge: &str,
        range: (usize, usize),
        line: usize,
        limit: usize,
    ) -> Self {
        // Swift leaves a block open when folding would hide at most three lines.
        let count = range.1 - range.0 + 1;
        let limit = if count <= limit + 3 { count } else { limit };
        Self {
            file,
            name: name.into(),
            snippet: None,
            worker: None,
            badge: badge.into(),
            highlights: vec![line],
            full: range,
            visible: range,
            limit,
            expanded: false,
            frame: Rect::default(),
        }
    }
    pub fn hidden(&self) -> usize {
        (self.full.1 - self.full.0 + 1).saturating_sub(self.limit)
    }
    pub fn origin(&self, layout: &Layout, line: usize) -> Point {
        let r = layout.files[self.file].frame;
        Point {
            x: r.left,
            y: line_top(r, line),
        }
    }
    pub fn destination_line(&self, layout: &Layout) -> Rect {
        let file = layout.files[self.file].frame;
        Rect {
            top: line_top(file, self.highlights[0]),
            size: Size {
                height: LINE_HEIGHT,
                ..file.size
            },
            ..file
        }
    }
    pub fn tag_width(&self) -> f64 {
        if self.hidden() == 0 {
            0.0
        } else if self.expanded {
            92.0
        } else {
            108.0
        }
    }
}

#[derive(Clone)]
pub struct Graph {
    pub mode: Mode,
    pub focus_id: String,
    pub blocks: Vec<Block>,
    pub edges: Vec<(usize, usize)>,
    pub bounds: Rect,
    left_count: usize,
}

fn declaration(file: usize, s: &AtlasSymbol, count: usize, badge: &str, limit: usize) -> Block {
    let start = s.start_line.clamp(1, count.max(1));
    let end = s.end_line.clamp(start, count.max(start));
    let line = s.name_line.unwrap_or(start).clamp(start, end);
    let range = if line < start + 400 {
        (start, end.min(start + 399))
    } else {
        source::window(start, end, line, 400)
    };
    Block::new(file, &s.name, badge, range, line, limit)
}

impl Graph {
    pub fn build(layout: &Layout, index: &AtlasIndex, i: usize, j: usize) -> Self {
        let file = &index.files[layout.files[i].source];
        let focus = &file.symbols[j];
        let mut graph = Self {
            focus_id: focus.id.clone(),
            mode: Mode::Symbol,
            blocks: vec![declaration(
                i,
                focus,
                file.lines.len(),
                "focus",
                if index.refs.is_some() { 18 } else { 400 },
            )],
            edges: vec![],
            bounds: Rect::default(),
            left_count: 0,
        };
        if let Some(refs) = &index.refs {
            let mut seen = HashSet::new();
            let mut sites = Vec::new();
            for r in refs.iter().filter(|r| r.to == focus.id) {
                let Some(&f) = layout.file_by_path.get(&r.file) else {
                    continue;
                };
                let src = &index.files[layout.files[f].source];
                if r.line == 0
                    || r.line > src.lines.len()
                    || !seen.insert((f, r.line, r.column, r.end_column))
                {
                    continue;
                }
                let import = r.from.is_none() && source::import(&src.lines[r.line - 1]);
                let tier = if r.inferred == Some(true) {
                    4
                } else if r.from.is_some() {
                    u8::from(f == i)
                } else if import {
                    3
                } else {
                    2
                };
                sites.push((import, 0usize, tier, f, r));
            }
            // Rank within each file first, then interleave files before taking the display budget.
            sites.sort_by_key(|&(import, _, tier, _, r)| {
                (&r.file, import, tier, r.line, r.column, r.end_column)
            });
            let mut occurrences = HashMap::new();
            for (import, n, _, f, _) in &mut sites {
                let next = occurrences.entry((*f, *import)).or_insert(0);
                *n = *next;
                *next += 1;
            }
            sites.sort_by_key(|&(import, n, tier, _, r)| {
                (import, n, tier, &r.file, r.line, r.column, r.end_column)
            });
            let total = sites.len();
            let mut covered = 0;
            let mut grouped = HashMap::<_, usize>::new();
            for (_, _, _, f, r) in sites.into_iter().take(400) {
                let src = &index.files[layout.files[f].source];
                let owner = r
                    .from
                    .as_ref()
                    .and_then(|id| layout.symbol_by_id.get(id))
                    .filter(|(k, _)| *k == f)
                    .map(|&(_, j)| &src.symbols[j]);
                let range = match owner.filter(|s| source::contains(s, r.line)) {
                    Some(s) => source::window(
                        s.start_line.max(1),
                        s.end_line.min(src.lines.len()),
                        r.line,
                        400,
                    ),
                    None => source::context(src, r.line),
                };
                if let Some(&slot) = grouped.get(&(f, range)) {
                    let lines = &mut graph.blocks[slot].highlights;
                    if !lines.contains(&r.line) {
                        lines.push(r.line);
                    }
                } else {
                    if grouped.len() >= 12 {
                        continue;
                    }
                    let name = owner.map_or("top-level", |s| s.name.as_str());
                    let badge = if r.inferred == Some(true) {
                        "name match"
                    } else if r.from.is_none() {
                        "top-level"
                    } else {
                        "ref"
                    };
                    let slot = graph.blocks.len();
                    grouped.insert((f, range), slot);
                    graph.edges.push((slot, 0));
                    graph
                        .blocks
                        .push(Block::new(f, name, badge, range, r.line, 11));
                }
                covered += 1;
            }
            graph.blocks[0].badge = if covered < total {
                format!("focus  {covered} of {total} refs")
            } else if total == 1 {
                "focus  1 ref".into()
            } else {
                format!("focus  {total} refs")
            };
            graph.left_count = grouped.len();
        } else {
            // Older snapshots only carry directed calls.
            let mut neighbors = BTreeMap::<_, (bool, bool)>::new();
            for c in &index.calls {
                if c.from == c.to {
                    continue;
                }
                if c.to == focus.id {
                    neighbors.entry(&c.from).or_default().0 = true;
                }
                if c.from == focus.id {
                    neighbors.entry(&c.to).or_default().1 = true;
                }
            }
            for left in [true, false] {
                for (id, &(incoming, outgoing)) in &neighbors {
                    if incoming != left {
                        continue;
                    }
                    let Some(&(f, s)) = layout.symbol_by_id.get(*id) else {
                        continue;
                    };
                    let src = &index.files[layout.files[f].source];
                    let badge = match (incoming, outgoing) {
                        (true, true) => "mutual",
                        (true, false) => "caller",
                        _ => "callee",
                    };
                    let slot = graph.blocks.len();
                    graph
                        .blocks
                        .push(declaration(f, &src.symbols[s], src.lines.len(), badge, 400));
                    if incoming {
                        graph.edges.push((slot, 0));
                        graph.left_count += 1;
                    }
                    if outgoing {
                        graph.edges.push((0, slot));
                    }
                }
            }
        }
        graph.pack(layout, index);
        graph
    }

    pub fn at(&self, p: Point) -> Option<usize> {
        self.blocks.iter().position(|b| {
            p.x >= b.frame.left
                && p.x <= b.frame.right()
                && p.y <= b.frame.top
                && p.y >= b.frame.bottom()
        })
    }

    pub fn toggle(&mut self, layout: &Layout, index: &AtlasIndex, one: Option<usize>) -> Point {
        let anchor = one.unwrap_or(0);
        let before = self.blocks[anchor].frame;
        let expand = !self.blocks.iter().any(|b| b.expanded);
        for (i, b) in self.blocks.iter_mut().enumerate() {
            if b.hidden() == 0 {
                continue;
            }
            if one == Some(i) {
                b.expanded = !b.expanded;
            } else if one.is_none() {
                b.expanded = expand;
            }
        }
        self.pack(layout, index);
        let after = self.blocks[anchor].frame;
        Point {
            x: after.left - before.left,
            y: after.top - before.top,
        }
    }
}

#[cfg(test)]
mod tests;
