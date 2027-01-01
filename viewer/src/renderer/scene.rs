use super::{BASE, Batch, CHUNK, DETAIL, Quad, Renderer, STRIP, syntax};
use crate::{
    layout::{Layout, TokenKind, geometry::Rect, layer::Layer, metrics::*},
    model::AtlasIndex,
};

pub fn accent(layer: Layer, path: &str) -> u32 {
    match layer {
        Layer::Tests => 0xad70fa,
        Layer::Stories => 0xf06bad,
        Layer::Fixtures => 0xe0a84d,
        Layer::Source => match path
            .rsplit('.')
            .next()
            .unwrap_or("")
            .to_ascii_lowercase()
            .as_str()
        {
            "ts" | "tsx" => 0x3d94f5,
            "js" | "jsx" => 0xf2cc47,
            _ => 0x70a8f0,
        },
    }
}
pub fn kind_color(kind: &str) -> u32 {
    match kind {
        "function" | "func" => 0x59a6ff,
        "method" => 0x78c7fc,
        "class" => 0xd1a8ff,
        "struct" => 0x40ba59,
        "enum" | "protocol" | "interface" | "trait" => 0xf08c40,
        _ => 0x94a6bd,
    }
}

struct Builder<'a> {
    device: &'a wgpu::Device,
    batches: &'a mut Vec<Batch>,
    layer: u32,
    quads: Vec<Quad>,
}

impl<'a> Builder<'a> {
    fn new(device: &'a wgpu::Device, batches: &'a mut Vec<Batch>, layer: u32) -> Self {
        Self {
            device,
            batches,
            layer,
            quads: Vec::new(),
        }
    }
    fn push(&mut self, mut q: Quad) {
        q.layer = self.layer;
        self.quads.push(q);
        if self.quads.len() == 16000 {
            self.flush();
        }
    }
    fn flush(&mut self) {
        if !self.quads.is_empty() {
            self.batches.push(Batch::upload(self.device, &self.quads));
            self.quads.clear();
        }
    }
    fn border(&mut self, r: Rect, t: f64, color: u32) {
        let size = r.size;
        for y in [r.top, r.bottom() + t] {
            self.push(Quad::new(r.left, y, size.width, t, color));
        }
        for x in [r.left, r.right() - t] {
            self.push(Quad::new(x, r.top - t, t, size.height - 2.0 * t, color));
        }
    }
    fn diff(&mut self, r: Rect, marks: &str) {
        let mut line = 1;
        for run in marks.as_bytes().chunk_by(|a, b| a == b) {
            let top = line_top(r, line);
            let height = run.len() as f64 * LINE_HEIGHT;
            line += run.len();
            // The Swift diff palette already uses linear RGB. These are sRGB equivalents.
            let (color, alpha) = match run[0] {
                b'+' => (0x7cdda2, 0.05),
                b'-' => (0xf89595, 0.05),
                b'c' => (0xadcbfd, 0.02),
                b'~' => (0x303845, 0.55),
                _ => continue,
            };
            self.push(Quad::new(r.left + 1.0, top, r.size.width - 2.0, height, color).alpha(alpha));
            if run[0] != b'~' {
                self.push(Quad::new(r.left, top, 3.0, height, color));
            }
        }
    }
}

impl Renderer {
    pub(super) fn build_scene(
        &mut self,
        device: &wgpu::Device,
        layout: &Layout,
        index: &AtlasIndex,
    ) {
        let mut base = Builder::new(device, &mut self.base, BASE);
        let mut strips = Builder::new(device, &mut self.strips, STRIP);
        let mut calls = Builder::new(device, &mut self.calls, DETAIL);
        for dir in &layout.directories {
            let r = dir.frame;
            base.push(Quad::new(
                r.left,
                r.top,
                r.size.width,
                dir.header.size.height,
                0x151f2e,
            ));
            base.border(r, 3.0, 0x3d5c85);
        }
        for file in &layout.files {
            let source = &index.files[file.source];
            let r = file.frame;
            base.push(Quad::new(
                r.left,
                r.top,
                r.size.width,
                r.size.height,
                0x171e29,
            ));
            base.push(Quad::new(r.left, r.top, r.size.width, HEADER, 0x212a39));
            base.push(Quad::new(
                r.left,
                r.top,
                4.0,
                r.size.height,
                accent(file.layer, &source.path),
            ));
            base.border(r, 1.8, 0x38475e);
            base.push(Quad::new(
                r.left + 1.0,
                r.top - HEADER + 1.0,
                r.size.width - 2.0,
                1.0,
                0x38475e,
            ));
            for (sym, info) in file.symbols.iter().zip(&source.symbols) {
                base.push(
                    Quad::new(
                        r.left + 3.0,
                        sym.frame.top,
                        3.5,
                        sym.frame.size.height,
                        kind_color(&info.kind),
                    )
                    .alpha(0.72),
                );
            }
            if let Some(marks) = &source.diff {
                base.diff(r, marks);
            }
            for call in file
                .tokens
                .values()
                .flatten()
                .filter(|t| t.kind == TokenKind::Call)
            {
                let span = call.frame;
                calls.push(
                    Quad::new(
                        span.left,
                        span.bottom() + 2.5,
                        span.size.width,
                        1.5,
                        0x38bdf7,
                    )
                    .alpha(0.85),
                );
            }
            for (i, line) in source.lines.iter().enumerate() {
                syntax::strips(line, |start, end, color| {
                    strips.push(Quad::new(
                        r.left + LEFT_INSET + start as f64 * CHAR_WIDTH,
                        line_top(r, i + 1) - LINE_HEIGHT * 0.26,
                        (end - start) as f64 * CHAR_WIDTH,
                        LINE_HEIGHT * 0.48,
                        color,
                    ));
                });
            }
        }
        base.flush();
        strips.flush();
        calls.flush();
    }
}

pub fn glyph_chunk(device: &wgpu::Device, r: Rect, lines: &[String], chunk: usize) -> Batch {
    let mut quads = Vec::new();
    for (i, line) in lines.iter().enumerate().skip(chunk * CHUNK).take(CHUNK) {
        syntax::glyphs(line, |col, ch, color| {
            let x = r.left + LEFT_INSET + col as f64 * CHAR_WIDTH;
            let mut glyph =
                Quad::new(x - 0.4, line_top(r, i + 1) + 0.25, 8.0, 16.0, color).glyph(ch);
            glyph.layer = DETAIL;
            quads.push(glyph);
        });
    }
    Batch::upload(device, &quads)
}
