use super::*;
use anyhow::{Context, Result, ensure};
use serde::Deserialize;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Flow {
    Row,
    Snake,
    Lanes,
}

#[derive(Deserialize)]
struct Hop {
    file: String,
    worker: String,
    name: String,
    via: String,
    start: usize,
    end: usize,
    line: usize,
}

pub fn path() -> Option<String> {
    std::env::var("ATLAS_FLOW").ok().filter(|s| {
        let v = s.trim();
        !v.is_empty() && v != "0" && !v.eq_ignore_ascii_case("false")
    })
}

impl Graph {
    pub fn flow(layout: &Layout, index: &AtlasIndex, mode: Flow, path: &str) -> Result<Self> {
        let bytes = std::fs::read(path).with_context(|| format!("Cannot open {path}"))?;
        Self::route(
            layout,
            index,
            mode,
            serde_json::from_slice(&bytes).context("Invalid route JSON")?,
        )
    }
    fn route(layout: &Layout, index: &AtlasIndex, mode: Flow, hops: Vec<Hop>) -> Result<Self> {
        ensure!(!hops.is_empty(), "Empty route");
        let mut blocks = Vec::with_capacity(hops.len());
        for (i, h) in hops.into_iter().enumerate() {
            let file = *layout.file_by_path.get(&h.file).with_context(|| {
                format!("Hop {} needs an indexed, visible file ({})", i + 1, h.file)
            })?;
            let src = &index.files[layout.files[file].source];
            ensure!(
                !h.file.is_empty()
                    && h.start >= 1
                    && h.start <= h.line
                    && h.line <= h.end
                    && h.end <= src.lines.len(),
                "Invalid span for hop {} in {}",
                i + 1,
                h.file
            );
            let range = source::window(h.start, h.end, h.line, 400);
            let mut b = Block::new(file, &h.name, &h.via, range, h.line, 14);
            b.worker = Some(h.worker);
            blocks.push(b);
        }
        let mut g = Self {
            mode: Mode::Flow(mode),
            focus_id: format!("atlas:flow:{mode:?}").to_lowercase(),
            edges: (1..blocks.len()).map(|i| (i - 1, i)).collect(),
            blocks,
            bounds: Rect::default(),
            left_count: 0,
        };
        g.pack(layout, index);
        Ok(g)
    }

    pub(super) fn pack_flow(&mut self, mode: Flow) {
        const X: f64 = 140.;
        const Y: f64 = 60.;
        match mode {
            Flow::Row => {
                let mut x = 0.;
                for b in &mut self.blocks {
                    b.frame.left = x;
                    b.frame.top = 0.;
                    x = b.frame.right() + X;
                }
            }
            Flow::Snake => {
                let col = |i: usize| if i % 6 < 3 { i % 3 } else { 2 - i % 3 };
                let mut widths = [0f64; 3];
                for (i, b) in self.blocks.iter().enumerate() {
                    widths[col(i)] = widths[col(i)].max(b.frame.size.width);
                }
                let mut top = 0.;
                let mut height = 0f64;
                for (i, b) in self.blocks.iter_mut().enumerate() {
                    if i > 0 && i % 3 == 0 {
                        top -= height + Y;
                        height = 0.;
                    }
                    b.frame.left = widths[..col(i)].iter().map(|w| w + X).sum();
                    b.frame.top = top;
                    height = height.max(b.frame.size.height);
                }
            }
            Flow::Lanes => {
                // Preserve first appearance order, including workers that recur later.
                let mut ids = HashMap::new();
                let mut columns: Vec<Vec<usize>> = vec![];
                for (i, b) in self.blocks.iter().enumerate() {
                    let lane = ids.entry(&b.worker).or_insert_with(|| {
                        columns.push(vec![]);
                        columns.len() - 1
                    });
                    columns[*lane].push(i);
                }
                let mut x = 0.;
                for column in columns {
                    let width = column
                        .iter()
                        .map(|&i| self.blocks[i].frame.size.width)
                        .fold(0., f64::max);
                    let mut top = 0.;
                    for i in column {
                        let frame = &mut self.blocks[i].frame;
                        frame.left = x;
                        frame.top = top;
                        frame.size.width = width;
                        top = frame.bottom() - Y;
                    }
                    x += width + X;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture() -> (Layout, AtlasIndex) {
        let index:AtlasIndex=serde_json::from_value(serde_json::json!({"files":[{"path":"x.ts","lines":vec!["x";500],"symbols":[]}],"calls":[]})).unwrap();
        (Layout::build(&index), index)
    }
    fn hop(worker: &str) -> Hop {
        Hop {
            worker: worker.into(),
            file: "x.ts".into(),
            name: "request".into(),
            via: "RPC".into(),
            start: 1,
            end: 500,
            line: 250,
        }
    }

    #[test]
    fn rejects_invalid_routes_without_partial_graph() {
        let (l, index) = fixture();
        assert!(Graph::route(&l, &index, Flow::Row, vec![]).is_err());
        for h in [
            Hop {
                file: "missing.ts".into(),
                ..hop("b")
            },
            Hop {
                start: 0,
                ..hop("b")
            },
            Hop {
                end: 501,
                ..hop("b")
            },
            Hop {
                start: 251,
                ..hop("b")
            },
            Hop {
                end: 249,
                ..hop("b")
            },
        ] {
            assert!(Graph::route(&l, &index, Flow::Row, vec![hop("a"), h]).is_err());
        }
    }

    #[test]
    fn layouts_preserve_route_order_and_fold_around_line() {
        let (l, index) = fixture();
        let route = |mode| {
            Graph::route(&l, &index, mode, ["z", "a", "b", "a", "z"].map(hop).into()).unwrap()
        };
        let mut g = route(Flow::Lanes);
        assert_eq!(g.edges, [(0, 1), (1, 2), (2, 3), (3, 4)]);
        let frame = |i: usize| g.blocks[i].frame;
        assert_eq!(frame(0).left, frame(4).left);
        assert_eq!(frame(1).left, frame(3).left);
        assert_eq!(frame(1).left - frame(0).right(), 140.);
        assert_eq!(frame(0).bottom() - frame(4).top, 60.);
        assert_eq!(g.blocks[0].visible, (244, 257));
        g.toggle(&l, &index, Some(0));
        assert_eq!(g.blocks[0].visible, (51, 450));
        let snake = route(Flow::Snake);
        let b = &snake.blocks;
        assert_eq!(b[2].frame.left, b[3].frame.left);
        assert!(b[3].frame.top < b[2].frame.bottom());
        assert!(b[4].frame.left < b[3].frame.left);
        assert!(
            route(Flow::Row)
                .blocks
                .windows(2)
                .all(|p| p[1].frame.left - p[0].frame.right() == 140.)
        );
    }
}
