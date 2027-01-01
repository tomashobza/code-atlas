use super::*;
use crate::{
    layout::metrics::{LINE_HEIGHT, line_top},
    model::AtlasReviewStep,
};

fn readable(s: &AtlasReviewStep) -> bool {
    s.reading.as_ref().is_some_and(|r| !r.is_empty())
}

fn why(steps: &[AtlasReviewStep], i: usize) -> String {
    let pos = crate::graph::review::positions(steps);
    let s = &steps[i];
    let calls: Vec<_> = s
        .calls
        .iter()
        .flatten()
        .filter_map(|id| pos.get(id.as_str()).copied())
        .filter(|&j| j != i)
        .collect();
    let users: Vec<_> = (0..steps.len())
        .filter(|&j| i != j && steps[j].calls.as_ref().is_some_and(|c| c.contains(&s.id)))
        .collect();
    let list = |v: &[usize]| {
        let mut names = v
            .iter()
            .take(3)
            .map(|&j| format!("{} ({})", steps[j].title, j + 1))
            .collect::<Vec<_>>()
            .join(", ");
        if v.len() > 3 {
            names.push_str(&format!(" +{} more", v.len() - 3))
        }
        names
    };
    let mut reason = match (calls.is_empty(), users.is_empty()) {
        (true, true) => "Stands alone - no calls to or from other changes".into(),
        (true, false) => format!("Read first - used by {}", list(&users)),
        (false, true) => format!("Read after {}", list(&calls)),
        _ => format!("Calls {} / used by {}", list(&calls), list(&users)),
    };
    if calls.iter().any(|&j| j > i) {
        reason.push_str(" / call cycle")
    }
    reason
}

impl Navigation {
    pub fn mode(&self) -> Option<Mode> {
        self.graph.as_ref().map(|g| g.mode)
    }
    pub fn is_reading(&self) -> bool {
        matches!(self.mode(), Some(Mode::Reading(_)))
    }
    pub fn next_step(&self, steps: &[AtlasReviewStep], forward: bool) -> Option<usize> {
        let valid = |&i: &usize| !self.is_reading() || readable(&steps[i]);
        if forward {
            (self.current.map_or(0, |i| i + 1)..steps.len()).find(valid)
        } else {
            (0..self.current?).rev().find(valid)
        }
    }
    pub fn step(&mut self, layout: &Layout, index: &AtlasIndex, forward: bool) {
        if let Some(i) = self.next_step(index.review.as_deref().unwrap_or_default(), forward) {
            self.open_step(layout, index, i, self.is_reading())
        }
    }
    fn select(&mut self, layout: &Layout, index: &AtlasIndex, i: usize) -> Option<Rect> {
        let steps = index.review.as_ref()?;
        let step = steps.get(i)?;
        let mut r = layout.files[*layout.file_by_path.get(&step.file)?].frame;
        r.top = line_top(r, step.start_line.max(1));
        r.size.height = (step.end_line.saturating_sub(step.start_line) + 1) as f64 * LINE_HEIGHT;
        self.current = Some(i);
        self.visited.insert(i);
        self.highlight = Some(r);
        self.reason = why(steps, i);
        Some(r)
    }
    pub fn open_step(&mut self, layout: &Layout, index: &AtlasIndex, i: usize, read: bool) {
        if read {
            if self.mode() == Some(Mode::Reading(i)) {
                return;
            }
            if let Some(g) = Graph::review(layout, index, Mode::Reading(i)) {
                self.select(layout, index, i);
                self.focus(g);
            }
            return;
        }
        let Some(r) = self.select(layout, index, i) else {
            return;
        };
        let fit = (self.size.height - 120.) / r.size.height;
        let scale = fit.clamp(0.45, 1.);
        let mut center = r.center();
        if r.size.width * scale > self.size.width {
            center.x = r.left + (self.size.width / 2. - 24.) / scale
        }
        center.y = if fit >= scale {
            center.y + 36. / scale
        } else {
            r.top + (96. - self.size.height / 2.) / scale
        };
        self.remember();
        self.restore(State {
            camera: Camera { center, scale },
            graph: None,
        });
    }
    pub fn toggle_read(&mut self, layout: &Layout, index: &AtlasIndex) {
        if self.is_reading() {
            self.exit();
            return;
        }
        let Some(steps) = &index.review else { return };
        if let Some(i) = self.current.or_else(|| steps.iter().position(readable)) {
            self.open_step(layout, index, i, true)
        }
    }
    pub fn toggle_map(&mut self, layout: &Layout, index: &AtlasIndex) {
        if self.mode() == Some(Mode::Map) {
            self.exit()
        } else if let Some(g) = Graph::review(layout, index, Mode::Map) {
            self.focus(g)
        }
    }
    pub fn drill(&mut self, layout: &Layout, index: &AtlasIndex, i: usize) {
        let Some(b) = self
            .graph
            .as_ref()
            .and_then(|g| g.blocks.get(i))
            .and_then(|b| b.snippet.as_ref())
        else {
            return;
        };
        if let Some(n) = index
            .review
            .iter()
            .flatten()
            .position(|s| s.file == b.file && s.title == b.title && readable(s))
        {
            self.open_step(layout, index, n, true)
        }
    }
    pub fn zoom_block(&mut self, i: usize) {
        let b = &self.graph.as_ref().unwrap().blocks[i];
        let scale = self.camera.scale.max(1.);
        let mut center = b.frame.center();
        if b.frame.size.width * scale > self.size.width {
            center.x = b.frame.left + (self.size.width / 2. - 24.) / scale
        }
        center.y = b.frame.top
            - 38.
            - (b.highlights[0].saturating_sub(b.visible.0) as f64 + 0.5) * LINE_HEIGHT;
        self.remember();
        self.animate(Camera { center, scale }, 0.3);
    }
    pub fn exit(&mut self) {
        if self.back.last().is_some_and(|s| s.graph.is_none()) {
            self.history(false)
        } else if self.graph.is_some() {
            self.remember();
            self.restore(State {
                camera: Camera::fit(self.bounds, self.size),
                graph: None,
            })
        }
    }
    pub fn review_history(&mut self, layout: &Layout, index: &AtlasIndex, forward: bool) {
        self.history(forward);
        if let Some(Mode::Reading(i)) = self.mode() {
            self.select(layout, index, i);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    fn fixture() -> (AtlasIndex, Layout, Navigation) {
        let step = |id: &str, role: &str, title: &str, calls: &[&str]| {
            json!({
                "id":id,"file":"a.ts","startLine":1,"endLine":2,"title":id,"added":1,"removed":1,"callers":0,"calls":calls,
                "reading":[{"role":"focus","title":id,"file":"a.ts","firstLine":1,"highlightLine":1,"anchorLine":1,"lines":["x"],"diff":"+"},
                    {"role":role,"title":title,"file":"a.ts","firstLine":50,"highlightLine":64,"anchorLine":1,"lines":vec!["y";30],"diff":""}]
            })
        };
        let index:AtlasIndex=serde_json::from_value(json!({"files":[{"path":"a.ts","lines":["x","y"],"symbols":[],"diff":"+-"}],"calls":[],
        "review":[step("foo","caller","bar",&["bar"]),{"id":"loose","file":"a.ts","title":"loose","startLine":1,"endLine":1,"added":1,"removed":0,"callers":0},step("bar","use","foo",&["foo"])]})).unwrap();
        let layout = Layout::build(&index);
        let nav = Navigation::new(
            layout.bounds,
            Size {
                width: 900.,
                height: 600.,
            },
        );
        (index, layout, nav)
    }
    #[test]
    fn change_map_cycles_and_loose_steps() {
        let (index, l, mut n) = fixture();
        n.step(&l, &index, true);
        assert!(n.reason.contains("cycle"));
        assert!(n.highlight.is_some());
        n.toggle_map(&l, &index);
        let g = n.graph.as_ref().unwrap();
        assert_eq!(g.edges, [(0, 2)]);
        assert!(g.blocks[2].frame.left > g.blocks[0].frame.right());
        assert!(g.blocks[1].frame.top < g.blocks[0].frame.bottom());
        n.step(&l, &index, true);
        assert_eq!(n.current, Some(1));
        assert!(n.graph.is_none());
        n.toggle_read(&l, &index);
        assert!(n.graph.is_none());
    }
    #[test]
    fn reading_folds_drills_and_skips_loose_steps() {
        let (index, l, mut n) = fixture();
        n.toggle_read(&l, &index);
        assert_eq!(n.mode(), Some(Mode::Reading(0)));
        assert_eq!(n.graph.as_ref().unwrap().edges, [(1, 0)]);
        n.fold(&l, &index, Some(1));
        assert_eq!(n.graph.as_ref().unwrap().blocks[1].visible, (50, 79));
        n.drill(&l, &index, 1);
        assert_eq!(n.mode(), Some(Mode::Reading(2)));
        assert_eq!(n.graph.as_ref().unwrap().edges, [(0, 1)]);
        n.review_history(&l, &index, false);
        assert_eq!(n.current, Some(0));
        n.step(&l, &index, true);
        assert_eq!(n.current, Some(2));
        n.step(&l, &index, true);
        assert_eq!(n.current, Some(2));
        n.exit();
        assert!(n.graph.is_none());
    }
}
