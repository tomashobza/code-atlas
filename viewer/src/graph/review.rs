use super::*;
use crate::model::AtlasReviewStep;

impl Graph {
    pub fn review(layout: &Layout, index: &AtlasIndex, mode: Mode) -> Option<Self> {
        let steps = index.review.as_ref()?;
        let mut g = Self {
            mode,
            focus_id: String::new(),
            blocks: vec![],
            edges: vec![],
            bounds: Rect::default(),
            left_count: 0,
        };
        match mode {
            Mode::Symbol | Mode::Flow(_) => return None,
            Mode::Map => {
                for step in steps {
                    let i = *layout.file_by_path.get(&step.file)?;
                    let file = &index.files[layout.files[i].source];
                    let start = step.start_line.max(1);
                    let end = step.end_line.min(file.lines.len()).max(start);
                    let first = (start..=end)
                        .find(|n| {
                            matches!(
                                file.diff.as_ref().and_then(|d| d.as_bytes().get(n - 1)),
                                Some(b'+' | b'-')
                            )
                        })
                        .unwrap_or(start);
                    let from = if end - start < 12 {
                        start
                    } else {
                        first.saturating_sub(2).max(start)
                    };
                    let badge = format!("{} +{} -{}", g.blocks.len() + 1, step.added, step.removed);
                    g.blocks.push(Block::new(
                        i,
                        &step.title,
                        &badge,
                        (from, end.min(from + 11)),
                        first,
                        12,
                    ));
                }
            }
            Mode::Reading(n) => {
                let step = steps.get(n)?;
                g.focus_id = step.id.clone();
                let fallback = *layout.file_by_path.get(&step.file)?;
                for item in step.reading.as_ref()? {
                    let i = layout
                        .file_by_path
                        .get(&item.file)
                        .copied()
                        .unwrap_or(fallback);
                    let first = item.first_line;
                    let last = first + item.lines.len().saturating_sub(1);
                    let mut b = Block::new(
                        i,
                        &item.title,
                        &item.role,
                        (first, last),
                        item.highlight_line.clamp(first, last),
                        if item.role == "focus" {
                            item.lines.len().max(1)
                        } else {
                            22
                        },
                    );
                    b.snippet = Some(item.clone());
                    g.blocks.push(b);
                }
            }
        }
        if g.blocks.is_empty() {
            return None;
        }
        g.pack(layout, index);
        Some(g)
    }

    pub(super) fn pack_reading(&mut self) {
        let mut cols: [Vec<usize>; 3] = Default::default();
        for (i, b) in self.blocks.iter().enumerate() {
            cols[match b.badge.as_str() {
                "focus" => 1,
                "use" | "returns" => 2,
                _ => 0,
            }]
            .push(i);
        }
        let Some(&focus) = cols[1].first() else {
            return;
        };
        let edge = self.blocks[focus].frame.size.width / 2. + 135.;
        for (c, col) in cols.iter().enumerate() {
            let mut top = (col
                .iter()
                .map(|&i| self.blocks[i].frame.size.height + 92.)
                .sum::<f64>()
                - 92.)
                / 2.;
            for &i in col {
                let r = &mut self.blocks[i].frame;
                r.left = match c {
                    0 => -edge - r.size.width,
                    1 => -r.size.width / 2.,
                    _ => edge,
                };
                r.top = top;
                top = r.bottom() - 92.;
            }
        }
        self.edges.clear();
        for (i, b) in self.blocks.iter().enumerate() {
            let item = b.snippet.as_ref().unwrap();
            let (a, z, line) = match item.role.as_str() {
                "caller" => (i, focus, item.highlight_line),
                "use" => (focus, i, item.anchor_line),
                "returns" if i > 0 => (i - 1, i, item.anchor_line),
                _ => continue,
            };
            let (first, last) = self.blocks[a].visible;
            if (first..=last).contains(&line) {
                self.edges.push((a, z))
            }
        }
    }

    pub(super) fn pack_map(&mut self, index: &AtlasIndex) {
        let steps = index.review.as_ref().unwrap();
        let pos = positions(steps);
        let mut connected = vec![false; steps.len()];
        let mut depth = vec![0; steps.len()];
        self.edges.clear();
        for (i, s) in steps.iter().enumerate() {
            for &j in s
                .calls
                .iter()
                .flatten()
                .filter_map(|id| pos.get(id.as_str()))
            {
                if i == j {
                    continue;
                }
                connected[i] = true;
                connected[j] = true;
                if j < i {
                    depth[i] = depth[i].max(depth[j] + 1);
                    self.edges.push((j, i));
                }
            }
        }
        let mut columns = BTreeMap::<usize, Vec<usize>>::new();
        let mut groups = Vec::<Vec<usize>>::new();
        for i in 0..steps.len() {
            if connected[i] {
                columns.entry(depth[i]).or_default().push(i)
            } else if let Some(group) = groups
                .last_mut()
                .filter(|g| steps[g[0]].file == steps[i].file)
            {
                group.push(i)
            } else {
                groups.push(vec![i])
            }
        }
        let mut x = 0.;
        let mut low = 0f64;
        for col in columns.values() {
            let (w, h) = measure(&self.blocks, col);
            place(&mut self.blocks, col, x, h / 2.);
            low = low.min(-h / 2.);
            x += w + 220.;
        }
        let width = (x - 220.).max(2400.);
        let mut top = if columns.is_empty() { 0. } else { low - 160. };
        let mut height = 0f64;
        x = 0.;
        for group in groups {
            let (w, h) = measure(&self.blocks, &group);
            if x > 0. && x + w > width {
                top -= height + 120.;
                height = 0.;
                x = 0.;
            }
            place(&mut self.blocks, &group, x, top);
            x += w + 80.;
            height = height.max(h);
        }
    }
}

fn measure(blocks: &[Block], col: &[usize]) -> (f64, f64) {
    col.iter().fold((0., -36.), |(w, h), &i| {
        let s = blocks[i].frame.size;
        (w.max(s.width), h + s.height + 36.)
    })
}
fn place(blocks: &mut [Block], col: &[usize], x: f64, mut top: f64) {
    for &i in col {
        let r = &mut blocks[i].frame;
        r.left = x;
        r.top = top;
        top = r.bottom() - 36.;
    }
}
pub(crate) fn positions(steps: &[AtlasReviewStep]) -> HashMap<&str, usize> {
    let mut pos = HashMap::new();
    for (i, s) in steps.iter().enumerate() {
        pos.entry(s.id.as_str()).or_insert(i);
    }
    pos
}
