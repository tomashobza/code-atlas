use super::{Camera, LABEL, Point, Quad, View, arrival_line, smooth, syntax};
use crate::{
    graph::{Block, Graph, Mode},
    layout::metrics::{CHAR_WIDTH, LINE_HEIGHT},
    navigation::{ArrivalTarget, Navigation, Transition},
};

struct Sheet {
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    scale: f64,
}

fn via_color(via: &str) -> u32 {
    match via.trim().to_ascii_lowercase().as_str() {
        "rpc" => 0x4df5ff,
        "scheduled" => 0xc795ff,
        _ => 0xadd1ef,
    }
}

fn curve(quads: &mut Vec<Quad>, from: &Sheet, to: &Sheet, offset: Option<f64>, via: Option<&str>) {
    let color = via.map_or(0x6bbbe7, via_color);
    let y = from.y + offset.map_or(from.h / 2., |d| d * from.scale);
    let bottom = to.y
        + if via.is_some() {
            14. * to.scale
        } else {
            to.h / 2.
        };
    if via.is_some() && from.x < to.x + to.w && to.x < from.x + from.w {
        let x = from.x + from.w;
        let end = to.x + to.w;
        let gutter = x.max(end) + 32. * from.scale;
        for mut segment in [
            Quad::new(x, y, gutter, y, color),
            Quad::new(gutter, y, gutter, bottom, color),
            Quad::new(gutter, bottom, end, bottom, color),
        ] {
            segment.layer = 4;
            quads.push(segment);
        }
        let mut tip = Quad::new(end + 11f64.min(gutter - end), bottom, end, bottom, color);
        tip.layer = 5;
        quads.push(tip);
        return;
    }
    let sign = if from.x < to.x { 1.0 } else { -1.0 };
    let x = if sign > 0.0 { from.x + from.w } else { from.x };
    let end = if sign > 0.0 { to.x } else { to.x + to.w };

    let mut previous = (x, y);
    for step in 1..=32 {
        let t = step as f64 / 32.0;
        let next = (
            x + (end - x) * (1.5 * t - 1.5 * t * t + t * t * t),
            y + (bottom - y) * smooth(0.0, 1.0, t),
        );
        let mut segment = Quad::new(previous.0, previous.1, next.0, next.1, color).alpha(0.8);
        segment.layer = 4;
        quads.push(segment);
        previous = next;
    }
    let mut arrow = Quad::new(
        end - 11.0 * sign,
        bottom,
        end,
        bottom,
        via.map_or(0x98daff, via_color),
    );
    arrow.layer = 5;
    quads.push(arrow);
}

pub(super) fn text(out: &mut Vec<Quad>, x: f64, y: f64, s: f64, value: &str, color: u32) {
    for (i, c) in value.chars().enumerate() {
        if c != ' ' {
            out.push(
                Quad::new(x + i as f64 * CHAR_WIDTH * s, y, 8.0 * s, 16.0 * s, color).glyph(c),
            );
        }
    }
}

impl Sheet {
    fn draw(&self, out: &mut Vec<Quad>, v: &View, b: &Block, focus: bool, hover: bool) {
        let Self {
            x,
            y,
            w,
            h,
            scale: s,
        } = *self;
        if x + w < 0.0 || x > v.size.width || y + h < 0.0 || y > v.size.height {
            return;
        }
        let file = &v.index.files[v.layout.files[b.file].source];
        let (path, lines, diff, offset) = b
            .snippet
            .as_ref()
            .map_or((&file.path, &file.lines, file.diff.as_ref(), 1), |s| {
                (&s.file, &s.lines, Some(&s.diff), s.first_line)
            });
        let number = |line: usize| {
            if b.snippet.is_some() {
                return line;
            }
            file.real_lines
                .as_ref()
                .and_then(|r| r.get(line - 1))
                .copied()
                .unwrap_or(line)
        };
        let accent = if b.worker.is_some() {
            via_color(&b.badge)
        } else if focus {
            0xffc64d
        } else if b.badge == "name match" {
            0xe3aa70
        } else {
            0x71c8fc
        };
        let border = if hover { 0xffffff } else { accent };
        let thickness = (1.6 * s).min(w / 4.0).min(h / 4.0);
        out.push(Quad::new(x, y, w, h, border));
        out.push(Quad::new(
            x + thickness,
            y + thickness,
            w - 2.0 * thickness,
            h - 2.0 * thickness,
            0x151d29,
        ));
        out.push(Quad::new(
            x + thickness,
            y + thickness,
            w - 2.0 * thickness,
            28.0 * s - thickness,
            if focus { 0x3c3225 } else { 0x233349 },
        ));
        let fold = b.tag_width();
        let badge = if b.expanded {
            "- collapse".into()
        } else {
            format!("+{} lines", b.hidden())
        };
        let location = format!(
            "{}:{}",
            path.rsplit('/').next().unwrap_or(""),
            match number(b.highlights[0]) {
                0 => b.highlights[0],
                n => n,
            }
        );
        let title = format!(
            "{}  {}  {}",
            b.name,
            location,
            b.snippet
                .as_ref()
                .and_then(|s| s.state_label.as_deref())
                .unwrap_or("")
        );
        let available = ((b.frame.size.width - fold - 22.0) / 6.0) as usize;
        let header = format!("{}  {}", b.badge, title);
        let label: String = header.chars().take(available).collect();
        if b.worker.is_none() {
            text(out, x + 9.0 * s, y + 7.0 * s, 0.82 * s, &label, accent);
        }
        if fold > 0.0 {
            out.push(Quad::new(
                x + w - fold * s,
                y + 3.0 * s,
                (fold - 4.0) * s,
                22.0 * s,
                0x334964,
            ));
            text(
                out,
                x + w - (fold - 7.0) * s,
                y + 7.0 * s,
                0.85 * s,
                &badge,
                0xe4efff,
            );
        }
        let (first, last) = b.visible;
        let digits = number(last).to_string().len().max(2);
        let left = x + (14.0 + (digits + 1) as f64 * CHAR_WIDTH) * s;
        let fade = smooth(0.2, 0.36, s);
        for line in first..=last {
            let top = y + (38.0 + (line - first) as f64 * LINE_HEIGHT) * s;
            if top + LINE_HEIGHT * s < 0.0 || top > v.size.height {
                continue;
            }
            let Some(code) = lines.get(line - offset) else {
                continue;
            };
            let mark = diff.and_then(|m| m.as_bytes().get(line - offset));
            let tint = match mark {
                Some(b'+') => Some(0x56e784),
                Some(b'-') => Some(0xff6262),
                Some(b'c') => Some(0x78aaff),
                Some(b'~') => Some(0x05080d),
                _ => None,
            };
            let highlight = b.highlights.contains(&line);
            if let Some(color) = tint {
                out.push(
                    Quad::new(
                        x + thickness,
                        top,
                        w - 2.0 * thickness,
                        LINE_HEIGHT * s,
                        color,
                    )
                    .alpha(0.10),
                );
            }
            if highlight {
                out.push(
                    Quad::new(
                        x + thickness,
                        top,
                        w - 2.0 * thickness,
                        LINE_HEIGHT * s,
                        accent,
                    )
                    .alpha(0.18),
                );
                out.push(Quad::new(x, top, 4.5 * s, LINE_HEIGHT * s, accent));
            }
            if fade > 0.0 {
                let n = number(line);
                if n > 0 {
                    text(
                        out,
                        x + 7.0 * s,
                        top,
                        0.88 * s,
                        &format!("{n:>digits$}"),
                        0x8597ae,
                    );
                }
                syntax::glyphs_limit(code, 160, |col, ch, color| {
                    out.push(
                        Quad::new(
                            left + (col as f64 * CHAR_WIDTH - 0.4) * s,
                            top - 0.25 * s,
                            8.0 * s,
                            16.0 * s,
                            color,
                        )
                        .glyph(ch)
                        .alpha(fade),
                    );
                });
            }
            if fade < 1.0 {
                syntax::strips_limit(code, 160, |a, z, color| {
                    out.push(
                        Quad::new(
                            left + a as f64 * CHAR_WIDTH * s,
                            top + LINE_HEIGHT * 0.26 * s,
                            (z - a) as f64 * CHAR_WIDTH * s,
                            LINE_HEIGHT * 0.48 * s,
                            color,
                        )
                        .alpha(1.0 - fade),
                    );
                });
            }
        }
        if s < 0.6 && b.worker.is_none() {
            let label = format!("{}  {}", b.name, b.badge);
            let name: String = label.chars().take(((w - 10.0) / 6.6) as usize).collect();
            out.push(Quad::new(x, y - 20.0, w, 20.0, 0x25354b));
            text(out, x + 4.0, y - 18.0, 0.9, &name, accent);
        }
    }
}

pub fn build(
    v: &View,
    graph: &Graph,
    camera: Camera,
    transition: Option<&Transition>,
    hover: Option<usize>,
) -> Vec<Quad> {
    let mut out = Vec::new();
    let amount = transition.map_or(1.0, |t| t.amount);
    if transition.is_some() {
        out.push(Quad::new(0.0, 0.0, v.size.width, v.size.height, 0x0b0e13).alpha(amount));
        out[0].layer = LABEL;
    }
    let sheets: Vec<_> = graph
        .blocks
        .iter()
        .map(|b| {
            let r = b.frame;
            let mut p = camera.screen(
                Point {
                    x: r.left,
                    y: r.top,
                },
                v.size,
            );
            let mut scale = camera.scale;
            if let Some(t) = transition.filter(|t| !t.reduced) {
                let mut start = b.origin(v.layout, b.visible.0);
                start.y += 38.0;
                let source = t.map.screen(start, v.size);
                p.x = source.x + (p.x - source.x) * amount;
                p.y = source.y + (p.y - source.y) * amount;
                scale = t.map.scale + (scale - t.map.scale) * amount;
            }
            Sheet {
                x: p.x,
                y: p.y,
                w: r.size.width * scale,
                h: r.size.height * scale,
                scale,
            }
        })
        .collect();
    let start = out.len();
    if amount > 0.5 {
        for &(from, to) in &graph.edges {
            let b = &graph.blocks[from];
            let offset = b.snippet.as_ref().map(|s| {
                let line = if s.role == "caller" {
                    s.highlight_line
                } else {
                    graph.blocks[to].snippet.as_ref().unwrap().anchor_line
                };
                38. + (line.saturating_sub(b.visible.0) as f64 + 0.5) * LINE_HEIGHT
            });
            let via = b.worker.as_ref().map(|_| graph.blocks[to].badge.as_str());
            let offset = if via.is_some() {
                Some(38. + (b.highlights[0] - b.visible.0) as f64 * LINE_HEIGHT + LINE_HEIGHT / 2.)
            } else {
                offset
            };
            curve(&mut out, &sheets[from], &sheets[to], offset, via);
        }
    }
    for (i, (sheet, block)) in sheets.iter().zip(&graph.blocks).enumerate() {
        let focus = match graph.mode {
            Mode::Flow(_) => false,
            Mode::Symbol => i == 0,
            Mode::Reading(_) => block.badge == "focus",
            Mode::Map => v.nav.is_some_and(|n| n.current == Some(i)),
        };
        sheet.draw(&mut out, v, block, focus, hover == Some(i));
        if graph.mode == Mode::Symbol && focus && transition.is_none() {
            if let Some((ArrivalTarget::Declaration, opacity)) = v.nav.and_then(Navigation::arrival)
            {
                let row = block.highlights[0] - block.visible.0;
                let top = sheet.y + (38.0 + row as f64 * LINE_HEIGHT) * sheet.scale;
                arrival_line(
                    &mut out,
                    sheet.x,
                    top,
                    sheet.w,
                    LINE_HEIGHT * sheet.scale,
                    opacity,
                );
            }
        }
        if graph.mode == Mode::Map && v.nav.is_some_and(|n| n.visited.contains(&i)) {
            text(
                &mut out,
                sheet.x + sheet.w - 35.,
                sheet.y + 3.,
                0.9,
                "seen",
                0x71e3ba,
            );
        }
    }
    if let Mode::Flow(mode) = graph.mode {
        flow_labels(&mut out, graph, &sheets, mode, v);
    }
    for quad in &mut out[start..] {
        if quad.layer == 0 {
            quad.layer = LABEL;
        }
        quad.color[3] = (quad.color[3] as f64 * amount) as u8;
    }
    out
}

fn flow_labels(
    out: &mut Vec<Quad>,
    graph: &Graph,
    sheets: &[Sheet],
    mode: crate::graph::flow::Flow,
    v: &View,
) {
    use crate::graph::flow::Flow;
    let mut groups = Vec::<(&str, usize, f64, f64)>::new();
    let mut workers = std::collections::HashMap::new();
    for (i, (b, s)) in graph.blocks.iter().zip(sheets).enumerate() {
        let worker = b.worker.as_deref().unwrap_or_default().trim();
        if !worker.is_empty() {
            let existing = if mode == Flow::Lanes {
                workers.get(worker).copied()
            } else {
                groups
                    .len()
                    .checked_sub(1)
                    .filter(|&j| groups[j].0 == worker)
            };
            if let Some(j) = existing {
                let g = &mut groups[j];
                g.1 += 1;
                g.2 = g.2.min(s.x);
                g.3 = g.3.min(s.y);
            } else {
                workers.insert(worker, groups.len());
                groups.push((worker, 1, s.x, s.y));
            }
        }
        if s.w < 28. || s.h < 10. {
            continue;
        }
        let short = b.name.rsplit('.').next().unwrap_or_default();
        let mut label = format!("{}. {}  {}", i + 1, short, b.badge);
        if s.scale >= 0.8 {
            let path = &v.index.files[v.layout.files[b.file].source].path;
            label.push_str(&format!(
                "  {}:{}",
                path.rsplit('/').next().unwrap_or_default(),
                b.highlights[0]
            ));
        }
        let width = (s.w - b.tag_width() * s.scale).max(0.);
        let label: String = label.chars().take(((width - 8.) / 7.2) as usize).collect();
        let height = (28. * s.scale).clamp(18., 30.);
        out.push(Quad::new(
            s.x + 1.,
            s.y + 1.,
            width - 2.,
            height - 2.,
            0x20344b,
        ));
        text(
            out,
            s.x + 5.,
            s.y + height / 2. - 8.,
            1.,
            &label,
            via_color(&b.badge),
        );
    }
    let mut placed = Vec::new();
    for (worker, count, x, y) in groups {
        let mut label: String = worker.chars().take(28).collect();
        if count > 1 {
            label.push_str(&format!("  {count}"))
        }
        let w = label.chars().count() as f64 * 7.2 + 16.;
        let top = y - 28.;
        if sheets
            .iter()
            .any(|s| x < s.x + s.w && x + w > s.x && top < s.y + s.h && top + 22. > s.y)
            || placed
                .iter()
                .any(|&(a, b, width)| x < a + width && x + w > a && top < b + 22. && top + 22. > b)
        {
            continue;
        }
        placed.push((x, top, w));
        out.push(Quad::new(x, top, w, 22., 0x29435e));
        text(out, x + 8., top + 3., 1., &label, 0xf0f6ff);
    }
}
