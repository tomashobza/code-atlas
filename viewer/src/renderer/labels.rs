use super::{
    LABEL, Quad, View,
    scene::{accent, kind_color},
    smooth,
};
use crate::hit::{LabelHit, Target};
use crate::{
    layout::{
        Layout,
        geometry::{Rect, Size},
        layer::Layer,
    },
    model::AtlasIndex,
};
use std::collections::HashSet;

struct RankedFile {
    priority: f64,
    symbols: Vec<usize>,
}
pub struct Labels {
    directories: Vec<(bool, f64)>,
    files: Vec<RankedFile>,
}

fn is_type(kind: &str) -> bool {
    matches!(
        kind,
        "class" | "struct" | "enum" | "protocol" | "interface" | "trait" | "type" | "typealias"
    )
}

fn short(text: &str, limit: usize) -> String {
    if text.chars().count() <= limit {
        return text.into();
    }
    format!("{}...", text.chars().take(limit - 3).collect::<String>())
}

fn path_label(path: &str, limit: usize) -> String {
    if path == "." {
        return "root".into();
    }
    let skip = path.chars().count().saturating_sub(limit);
    if skip == 0 {
        return path.into();
    }
    format!("...{}", path.chars().skip(skip + 3).collect::<String>())
}

impl Labels {
    // Rank once per layout so panning doesn't change which names win collisions.
    pub fn new(layout: &Layout, index: &AtlasIndex) -> Self {
        let mut directories: Vec<_> = layout
            .directories
            .iter()
            .map(|d| {
                let path = d.name.to_ascii_lowercase();
                let weight = match Layer::classify(&format!("{}/_", d.name)) {
                    Layer::Tests => 0.48,
                    Layer::Stories | Layer::Fixtures => 0.52,
                    _ if path
                        .split('/')
                        .any(|p| matches!(p, "migrations" | "examples")) =>
                    {
                        0.52
                    }
                    _ if path.ends_with("/src") => 1.45,
                    _ if path.contains("/src/") => 1.15,
                    _ => 1.0,
                };
                let area = d.frame.size.width * d.frame.size.height / 100000.0;
                let score = d.file_count as f64 * 2.4
                    + d.symbol_count as f64 * 0.65
                    + (d.total_lines.max(1) as f64).sqrt() * 0.5;
                (
                    weight >= 1.0 && d.file_count >= 3,
                    score * (1.0 + (area.max(1.0) + 1.0).log2() * 0.16) * weight,
                )
            })
            .collect();
        let mut scores: Vec<_> = directories.iter().map(|entry| entry.1).collect();
        scores.sort_by(|a, b| b.total_cmp(a));
        for (landmark, score) in &mut directories {
            *landmark &= *score >= scores.get(15).copied().unwrap_or_default();
        }
        let mut calls = vec![0; layout.files.len()];
        for call in &index.calls {
            if let Some(&i) = layout.file_by_path.get(&call.file) {
                calls[i] += 1;
            }
        }
        let files = layout
            .files
            .iter()
            .enumerate()
            .map(|(i, f)| {
                let source = &index.files[f.source];
                let weight = if f.layer == Layer::Source { 1.0 } else { 0.78 };
                let priority = (source.symbols.len() as f64 * 14.0
                    + calls[i] as f64 * 6.0
                    + (source.lines.len().max(1) as f64).sqrt() * 4.0)
                    * weight;
                let mut ranked: Vec<_> = source
                    .symbols
                    .iter()
                    .enumerate()
                    .filter_map(|(j, s)| {
                        let name = s.name.trim();
                        if matches!(name, "" | "default" | "<anonymous>") {
                            return None;
                        }
                        let boost = match s.kind.as_str() {
                            "function" | "func" => 28.0,
                            "method" => 22.0,
                            k if is_type(k) => 56.0,
                            _ => return None,
                        };
                        let penalty = if name == "constructor" || name.starts_with('_') {
                            0.65
                        } else {
                            1.0
                        };
                        let lines = s.end_line.saturating_sub(s.start_line) as f64 + 1.0;
                        Some((j, (boost + lines.sqrt() * 6.5) * penalty))
                    })
                    .collect();
                ranked.sort_by(|a, b| b.1.total_cmp(&a.1));
                let mut seen = HashSet::new();
                let symbols = ranked
                    .into_iter()
                    .map(|(j, _)| j)
                    .filter(|&j| seen.insert(source.symbols[j].start_line))
                    .collect();
                RankedFile { priority, symbols }
            })
            .collect();
        Self { directories, files }
    }

    pub fn build(&self, v: &View, hits: &mut Vec<LabelHit>) -> Vec<Quad> {
        hits.clear();
        let mut overlay = Overlay {
            size: v.size,
            hits,
            placed: vec![],
            quads: vec![],
        };
        let scale = v.camera.scale;
        let focus = self.focus(v);
        if let Some((i, symbol)) = focus {
            let file = &v.layout.files[i];
            let source = &v.index.files[file.source];
            let (x, y) = screen(v, file.frame);
            if file.frame.size.width * scale >= 60.0 {
                let mut text = path_label(&source.path, 48);
                if let Some(j) = symbol {
                    text.push_str(&format!(" > {}", short(&source.symbols[j].name, 34)));
                }
                let text = short(&text, ((v.size.width - 52.0) / 7.2) as usize);
                let x = x.clamp(14.0, (v.size.width - width(&text, 12.0) - 14.0).max(14.0));
                overlay.badge(
                    (x, (y - 28.0).max(12.0)),
                    &text,
                    12.0,
                    accent(file.layer, &source.path),
                    smooth(0.16, 0.22, scale),
                    (
                        symbol.map_or(Target::File(i), |j| Target::Symbol(i, j)),
                        true,
                    ),
                );
            }
        }
        if scale < 0.24 {
            self.folders(v, &mut overlay);
        }
        let mut files = v.files.clone();
        files.sort_by(|&a, &b| self.files[b].priority.total_cmp(&self.files[a].priority));
        let mut count = 0;
        for &i in &files {
            if count >= 44 || scale >= 0.92 {
                break;
            }
            let f = &v.layout.files[i];
            let w = f.frame.size.width * scale;
            if w < 26.0 || f.frame.size.height * scale < 16.0 {
                continue;
            }
            let path = &v.index.files[f.source].path;
            let tag = match f.layer {
                Layer::Source => "",
                Layer::Tests => "  TEST",
                Layer::Fixtures => "  FIXTURE",
                Layer::Stories => "  STORY",
            };
            let text = format!(
                "{}{tag}",
                short(path.rsplit('/').next().unwrap_or(path), 26)
            );
            let alpha = (0.58 + 0.42 * smooth(26.0, 48.0, w)) * (1.0 - smooth(0.72, 0.92, scale));
            if overlay.badge(
                screen(v, f.frame),
                &text,
                11.0,
                accent(f.layer, path),
                alpha,
                (Target::File(i), false),
            ) {
                count += 1;
            }
        }
        if (0.085..0.70).contains(&scale) {
            if let Some((i, _)) = focus {
                files.sort_by_key(|&j| j != i);
            }
            let mut count = 0;
            for i in files {
                let f = &v.layout.files[i];
                let w = f.frame.size.width * scale;
                if w < 48.0 {
                    continue;
                }
                let alpha = (0.45 + 0.55 * smooth(0.085, 0.14, scale))
                    * (0.55 + 0.45 * smooth(48.0, 74.0, w))
                    * (1.0 - smooth(0.50, 0.70, scale));
                let focused = focus.filter(|(id, _)| *id == i).and_then(|(_, j)| j);
                let mut tried = 0;
                for j in focused.into_iter().chain(
                    self.files[i]
                        .symbols
                        .iter()
                        .copied()
                        .filter(|j| Some(*j) != focused),
                ) {
                    if tried >= 14 || count >= 64 {
                        break;
                    }
                    let r = f.symbols[j].frame;
                    if r.top < v.world.bottom() || r.bottom() > v.world.top {
                        continue;
                    }
                    let s = &v.index.files[f.source].symbols[j];
                    let ty = is_type(&s.kind);
                    if Some(j) != focused
                        && !ty
                        && scale < 0.28
                        && (s.end_line.saturating_sub(s.start_line) < 3
                            || r.size.height * scale < 7.0)
                    {
                        continue;
                    }
                    tried += 1;
                    let (x, y) = screen(v, r);
                    if overlay.badge(
                        (x + 5.0, y + 1.0),
                        &short(&s.name, 24),
                        if ty { 11.0 } else { 10.5 },
                        kind_color(&s.kind),
                        alpha,
                        (Target::Symbol(i, j), false),
                    ) {
                        count += 1;
                    }
                }
            }
        }
        if scale >= 0.24 {
            self.folders(v, &mut overlay);
        }
        overlay.quads
    }

    fn focus(&self, v: &View) -> Option<(usize, Option<usize>)> {
        if v.camera.scale < 0.16 {
            return None;
        }
        let c = v.camera.center;
        let (_, i) = v
            .files
            .iter()
            .filter_map(|&i| {
                let r = v.layout.files[i].frame;
                let dx = c.x - c.x.clamp(r.left, r.right());
                let dy = c.y - c.y.clamp(r.bottom(), r.top);
                (dx.abs() <= v.world.size.width / 4.0 && dy.abs() <= v.world.size.height / 4.0)
                    .then_some((dx * dx + dy * dy, i))
            })
            .min_by(|a, b| a.0.total_cmp(&b.0))?;
        let file = &v.layout.files[i];
        let symbol = self.files[i]
            .symbols
            .iter()
            .copied()
            .filter(|&j| {
                let r = file.symbols[j].frame;
                r.bottom() <= c.y && c.y <= r.top
            })
            .min_by_key(|&j| (file.symbols[j].frame.size.height as usize, j));
        Some((i, symbol))
    }

    fn folders(&self, v: &View, overlay: &mut Overlay) {
        let s = v.camera.scale;
        if s >= 0.68 {
            return;
        }
        let mut dirs = v.layout.directory_grid.query(v.world);
        dirs.sort_by(|&a, &b| {
            self.directories[b]
                .partial_cmp(&self.directories[a])
                .unwrap()
        });
        let mut count = 0;
        for i in dirs {
            if count >= 28 {
                break;
            }
            let d = &v.layout.directories[i];
            let landmark = self.directories[i].0;
            let w = d.frame.size.width * s;
            let h = d.frame.size.height * s;
            if s < 0.055 && !landmark && w.max(h) < 28.0 {
                continue;
            }
            let size = if landmark { 13.0 } else { 12.0 };
            let text = format!("   {}  {}", path_label(&d.name, 30), d.file_count);
            let label_width = width(&text, size);
            let (x, y) = screen(v, d.frame);
            let blend = smooth(60.0, 150.0, h).max(smooth(0.055, 0.095, s));
            let x = x
                + (w - label_width)
                    * 0.5
                    * (1.0 - smooth(label_width + 24.0, label_width + 90.0, w));
            if x + label_width < 0.0 || x > v.size.width {
                continue;
            }
            let x = x.clamp(4.0, (v.size.width - label_width - 4.0).max(4.0));
            let y = y + ((h * 0.24).min(16.0) - 12.0) * (1.0 - blend) - 21.0 * blend;
            let alpha = if landmark {
                1.0
            } else {
                0.72 + 0.28 * smooth(16.0, 46.0, w.max(h))
            };
            if overlay.badge(
                (x, y),
                &text,
                size,
                0x83baff,
                alpha * (1.0 - smooth(0.44, 0.68, s)),
                (Target::Directory(i), false),
            ) {
                count += 1;
            }
        }
    }
}

fn screen(v: &View, r: Rect) -> (f64, f64) {
    (
        (r.left - v.world.left) * v.camera.scale,
        (v.world.top - r.top) * v.camera.scale,
    )
}
fn width(text: &str, font: f64) -> f64 {
    text.chars().count() as f64 * font * 0.6 + 18.0
}

struct Overlay<'a> {
    hits: &'a mut Vec<LabelHit>,
    size: Size,
    placed: Vec<[f64; 4]>,
    quads: Vec<Quad>,
}

impl Overlay<'_> {
    fn badge(
        &mut self,
        position: (f64, f64),
        text: &str,
        font: f64,
        color: u32,
        alpha: f64,
        (target, sticky): (Target, bool),
    ) -> bool {
        let (x, y) = (position.0.round(), position.1.round());
        let w = width(text, font);
        let h = font + 11.0;
        if alpha <= 0.04
            || self.placed.len() >= 104
            || x + w <= 0.0
            || y + h <= 0.0
            || x >= self.size.width
            || y >= self.size.height
        {
            return false;
        }
        if self.placed.iter().any(|&[left, top, right, bottom]| {
            x < right + 9.0 && x + w > left - 9.0 && y < bottom + 5.0 && y + h > top - 5.0
        }) {
            return false;
        }
        let bounds = [x, y, x + w, y + h];
        self.placed.push(bounds);
        if alpha > 0.12 {
            self.hits.push(LabelHit {
                bounds,
                target,
                sticky,
            });
        }
        let mut push = |mut q: Quad| {
            q.layer = LABEL;
            self.quads.push(q.alpha(alpha));
        };
        push(Quad::new(x, y, w, h, 0x39506c));
        push(Quad::new(x + 1.0, y + 1.0, w - 2.0, h - 2.0, 0x182439));
        if matches!(target, Target::Directory(_)) {
            push(Quad::new(x + 9.0, y + 7.0, 6.0, 3.0, color));
            push(Quad::new(x + 9.0, y + 9.0, 13.0, 8.0, color));
        } else {
            push(Quad::new(x, y, 3.0, h, color));
        }
        let scale = font / 12.0;
        for (i, ch) in text.chars().enumerate() {
            if ch != ' ' {
                push(
                    Quad::new(
                        x + 9.0 + i as f64 * font * 0.6,
                        y + h / 2.0 - 8.0 * scale,
                        8.0 * scale,
                        16.0 * scale,
                        0xe4efff,
                    )
                    .glyph(ch),
                );
            }
        }
        true
    }
}
