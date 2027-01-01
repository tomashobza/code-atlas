mod finder;
pub use finder::{Finder, FinderScope, FinderTarget};

use super::{LABEL, Point, Quad, Renderer, View, sheets::text};
use crate::graph::Mode;
use crate::{hit::Target, model::AtlasFile};

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Action {
    Panel,
    Find,
    FinderRow(usize),
    Prev,
    Next,
    Back,
    Forward,
    Exit,
    Out,
    Fit,
    In,
    Toggle,
    Layer(usize),
    All,
}

#[derive(Default)]
pub struct Hud {
    pub finder: Option<Finder>,
    pub expanded: bool,
    pub hidden: [bool; 4],
    pub counts: [usize; 4],
    pub busy: bool,
    pub pointer: Option<Point>,
    buttons: Vec<([f64; 4], Action)>,
}

const WHITE: u32 = 0xeaf3ff;
const BLUE: u32 = 0x75ceff;
const MUTED: u32 = 0x9caec6;
const COLORS: [u32; 4] = [BLUE, 0xc3a3ff, 0xffc079, 0x68ddbc];
const LAYERS: [&str; 4] = ["Source", "Tests", "Fixtures", "Stories"];

fn clip(s: &str, n: usize) -> String {
    if s.chars().count() <= n {
        return s.into();
    }
    let end = n.saturating_sub(3) / 2;
    format!(
        "{}...{}",
        s.chars().take(end).collect::<String>(),
        s.chars().skip(s.chars().count() - end).collect::<String>()
    )
}
fn line(f: &AtlasFile, n: usize) -> usize {
    f.real_lines
        .as_ref()
        .and_then(|r| r.get(n.saturating_sub(1)))
        .copied()
        .filter(|&v| v > 0)
        .unwrap_or(n)
}

struct Card {
    kind: String,
    name: String,
    location: String,
    hint: &'static str,
    color: u32,
}

impl Renderer {
    fn card(&self, v: &View) -> Option<Card> {
        let file = |i: usize| &v.index.files[v.layout.files[i].source];
        if let Some(g) = &v.nav?.graph {
            let b = g.blocks.get(self.hovered_block?)?;
            if let Some(s) = &b.snippet {
                return Some(Card {
                    kind: s.role.clone(),
                    name: s.title.clone(),
                    location: format!("{}:{}", s.file, s.real_line.unwrap_or(s.highlight_line)),
                    hint: "Click to zoom to block",
                    color: BLUE,
                });
            }
            let f = file(b.file);
            return Some(Card {
                kind: b.worker.clone().unwrap_or_else(|| b.badge.clone()),
                name: b.name.clone(),
                location: format!(
                    "{}:{}-{}",
                    f.path,
                    line(f, b.visible.0),
                    line(f, b.visible.1)
                ),
                hint: if b.worker.is_some() {
                    "Click to zoom to block"
                } else if g.mode == Mode::Map {
                    "Click to review change"
                } else {
                    "Click to open in source"
                },
                color: BLUE,
            });
        }
        let h = self.hover?;
        Some(match h.target {
            Target::Directory(i) => {
                let d = &v.layout.directories[i];
                Card {
                    kind: "folder".into(),
                    name: d.name.clone(),
                    location: format!(
                        "{} files / {} symbols / {} lines",
                        d.file_count, d.symbol_count, d.total_lines
                    ),
                    hint: "Zoom in to inspect files",
                    color: MUTED,
                }
            }
            Target::File(i) => {
                let f = file(i);
                let layer = v.layout.files[i].layer as usize;
                Card {
                    kind: if layer == 0 {
                        "file".into()
                    } else {
                        LAYERS[layer].into()
                    },
                    name: f.path.rsplit('/').next()?.into(),
                    location: format!(
                        "{} / {} lines / {} symbols",
                        f.path,
                        f.lines.len(),
                        f.symbols.len()
                    ),
                    hint: "Click to zoom to file",
                    color: COLORS[layer],
                }
            }
            Target::Symbol(i, j) => {
                let f = file(i);
                let s = &f.symbols[j];
                let mut location = format!("{}:{}", f.path, line(f, s.start_line));
                if h.role.is_empty() && s.start_line != s.end_line {
                    location.push_str(&format!("-{}", line(f, s.end_line)))
                }
                Card {
                    kind: format!("{} {}", h.role, s.kind).trim().into(),
                    name: s.name.clone(),
                    location,
                    hint: if v.index.refs.is_some() {
                        "Click to inspect references"
                    } else if h.role.is_empty() {
                        "Click to open call graph"
                    } else {
                        "Click to jump to definition"
                    },
                    color: if h.role.is_empty() { BLUE } else { 0x71e3ba },
                }
            }
        })
    }

    pub(super) fn overlay(&mut self, v: &View, out: &mut Vec<Quad>) {
        let Some(nav) = v.nav else { return };
        let start = out.len();
        let card = if nav.moving() { None } else { self.card(v) };
        let hud = &mut self.hud;
        hud.buttons.clear();
        if let Some(finder) = &hud.finder {
            finder.draw(v, out, &mut hud.buttons);
            for quad in &mut out[start..] {
                quad.layer = LABEL;
            }
            return;
        }
        let filtered = hud.hidden.contains(&true);
        let title = nav.graph.as_ref().map(|g| {
            if let Mode::Flow(m) = g.mode {
                format!("Flow ({})", format!("{m:?}").to_lowercase())
            } else if g.mode == Mode::Map {
                "Review map".into()
            } else {
                clip(&g.blocks[0].name, 22)
            }
        });
        let w = if title.is_some() { 481. } else { 305. };
        let h = if hud.expanded { 350. } else { 40. };
        let panel = [12., 12., w, h];
        hud.panel(out, panel);
        let mut x = 20.;
        for (a, label, enabled, width) in [
            (Action::Back, "<", nav.can_back(), 30.),
            (Action::Forward, ">", nav.can_forward(), 30.),
            (
                Action::Exit,
                &format!("< {}", title.as_deref().unwrap_or("")),
                true,
                176.,
            ),
            (Action::Out, "-", true, 30.),
            (
                Action::Fit,
                &format!("{:.0}%", nav.camera.scale * 100.),
                true,
                66.,
            ),
            (Action::In, "+", true, 30.),
            (Action::Find, "Find", true, 47.),
            (
                Action::Toggle,
                if hud.expanded { "^" } else { "?" },
                true,
                32.,
            ),
        ] {
            if a == Action::Exit && title.is_none() {
                continue;
            }
            hud.button(out, [x, 19., width, 26.], a, label, enabled);
            x += width + 4.;
        }
        if filtered {
            out.push(Quad::new(x - 10., 18., 5., 5., BLUE))
        }
        if hud.busy {
            text(out, 22. + w, 25., 1., "Updating...", BLUE)
        }
        if hud.expanded {
            text(out, 27., 61., 1., "LAYERS", MUTED);
            if filtered {
                hud.button(out, [w - 82., 56., 82., 24.], Action::All, "Show all", true)
            }
            for i in 0..4 {
                let y = 85. + i as f64 * 26.;
                let r = [22., y, w - 20., 24.];
                hud.button(out, r, Action::Layer(i), "", true);
                text(
                    out,
                    29.,
                    y + 4.,
                    1.,
                    if hud.hidden[i] { "[ ]" } else { "[x]" },
                    COLORS[i],
                );
                text(out, 60., y + 4., 1., LAYERS[i], WHITE);
                text(
                    out,
                    w - 59.,
                    y + 4.,
                    1.,
                    &format!("{:>7}", hud.counts[i]),
                    MUTED,
                );
            }
            out.push(Quad::new(25., 196., w - 26., 1., 0x30435b));
            for (i, (name, key)) in [
                ("Pan", "Drag"),
                ("Pan vertically", "Shift+scroll"),
                ("Zoom", "Wheel / +/-"),
                if matches!(nav.mode(), Some(Mode::Flow(_))) {
                    ("Flow layout", "1 / 2 / 3")
                } else {
                    ("Fit / read", "0 / 1")
                },
                ("History", "Ctrl+O / I"),
                ("Fold one / all", "E / Shift+E"),
                if v.index.review.is_none() && crate::graph::flow::path().is_some() {
                    ("Toggle flow", "F")
                } else {
                    ("Exit graph", "Esc")
                },
                ("Toggle panel", "?"),
            ]
            .iter()
            .enumerate()
            {
                let y = 204. + i as f64 * 19.;
                text(out, 27., y, 1., name, WHITE);
                text(out, w - 90., y, 1., key, MUTED);
            }
        }
        if let Some(steps) = v.index.review.as_deref().filter(|s| !s.is_empty()) {
            let (x, y, width) = if v.size.width - w > 395. {
                (w + 20., 12., (v.size.width - w - 32.).min(690.))
            } else {
                (12., h + 18., v.size.width - 24.)
            };
            hud.panel(out, [x, y, width, 54.]);
            for (forward, label, a) in [(false, "P", Action::Prev), (true, "N", Action::Next)] {
                hud.button(
                    out,
                    [x + 7. + if forward { 31. } else { 0. }, y + 13., 27., 28.],
                    a,
                    label,
                    nav.next_step(steps, forward).is_some(),
                );
            }
            let (title, reason) = if let Some(i) = nav.current {
                let step = &steps[i];
                let mut title = format!(
                    "{} / {}  {}  +{} -{}",
                    i + 1,
                    steps.len(),
                    step.title,
                    step.added,
                    step.removed
                );
                if step.callers > 0 {
                    title.push_str(&format!("  {} outside uses", step.callers))
                }
                if nav.is_reading() {
                    if let Some(n) = step.omitted_evidence {
                        title.push_str(&format!("  {n} more blocks omitted"))
                    }
                } else if step.reading.as_ref().is_some_and(|r| !r.is_empty()) {
                    title.push_str("  R to read")
                }
                (title, nav.reason.as_str())
            } else {
                (
                    format!("{} changes  /  N next  /  M map", steps.len()),
                    if steps
                        .iter()
                        .any(|s| s.reading.as_ref().is_some_and(|r| !r.is_empty()))
                    {
                        "R read  /  G or double-click related change"
                    } else {
                        "P previous"
                    },
                )
            };
            let n = ((width - 85.) / 7.2) as usize;
            text(out, x + 75., y + 8., 1., &clip(&title, n), WHITE);
            text(out, x + 75., y + 30., 0.94, &clip(reason, n), MUTED);
        }
        if v.index.files.is_empty() {
            let x = ((v.size.width - 274.) / 2.).max(if hud.expanded { 278. } else { 0. });
            let y = v.size.height / 2. - 55.;
            hud.panel(out, [x, y, 274., 110.]);
            text(out, x + 20., y + 14., 1.1, "All files hidden", WHITE);
            text(
                out,
                x + 20.,
                y + 39.,
                1.,
                &format!(
                    "{} files hidden by layer filters.",
                    hud.counts.iter().sum::<usize>()
                ),
                MUTED,
            );
            hud.button(
                out,
                [x + 63., y + 68., 148., 28.],
                Action::All,
                "Show All Layers",
                true,
            );
        } else if let (Some(p), Some(c)) = (hud.pointer, card) {
            let kind = clip(&c.kind.to_uppercase(), 20);
            let name = clip(&c.name, 47 - kind.len().min(30));
            let loc = clip(&c.location, 49);
            let width = 26.
                + 7.2
                    * (kind.len() + name.len() + 2)
                        .max(loc.len())
                        .max(c.hint.len())
                        .min(49) as f64;
            let mut x = if p.x + width + 25. > v.size.width {
                p.x - width - 15.
            } else {
                p.x + 15.
            };
            let mut y = if p.y + 86. > v.size.height {
                p.y - 76.
            } else {
                p.y + 15.
            };
            x = x.clamp(10., (v.size.width - width - 10.).max(10.));
            if x < w + 18. && y < h + 18. {
                if h + 82. < v.size.height {
                    y = h + 20.
                } else {
                    x = w + 20.
                }
            }
            out.push(Quad::new(x, y, width, 61., 0x0d121c).alpha(0.97));
            out.push(Quad::new(x, y, 3., 61., c.color));
            text(out, x + 12., y + 5., 1., &kind, c.color);
            text(
                out,
                x + 24. + kind.len() as f64 * 7.2,
                y + 5.,
                1.,
                &name,
                WHITE,
            );
            text(out, x + 12., y + 23., 1., &loc, 0xadc4e0);
            text(out, x + 12., y + 41., 0.94, c.hint, MUTED);
        }
        for q in &mut out[start..] {
            q.layer = LABEL
        }
    }
}
fn contains([x, y, w, h]: [f64; 4], p: Point) -> bool {
    (x..x + w).contains(&p.x) && (y..y + h).contains(&p.y)
}
impl Hud {
    pub fn hit(&self, p: Point) -> Option<Action> {
        self.buttons
            .iter()
            .rev()
            .find(|(r, _)| contains(*r, p))
            .map(|(_, a)| *a)
    }
    fn panel(&mut self, out: &mut Vec<Quad>, r: [f64; 4]) {
        let [x, y, w, h] = r;
        self.buttons.push((r, Action::Panel));
        out.push(Quad::new(x, y, w, h, 0x41536d));
        out.push(Quad::new(x + 1., y + 1., w - 2., h - 2., 0x101927));
    }
    fn button(
        &mut self,
        out: &mut Vec<Quad>,
        r: [f64; 4],
        action: Action,
        label: &str,
        enabled: bool,
    ) {
        let [x, y, w, h] = r;
        if enabled {
            self.buttons.push((r, action))
        }
        let hot = enabled && self.pointer.is_some_and(|p| contains(r, p));
        out.push(Quad::new(x, y, w, h, if hot { 0x345171 } else { 0x1b2a3e }));
        text(
            out,
            x + (w - label.chars().count() as f64 * 7.2) / 2.,
            y + h / 2. - 8.,
            1.,
            label,
            if enabled { WHITE } else { 0x52667d },
        );
    }
}
