pub mod hud;
mod labels;
mod sheets;
use crate::navigation::{ArrivalTarget, Navigation};
mod pipeline;
mod scene;
mod syntax;

use crate::hit::{Hit, LabelHit, Target};
use crate::layout::geometry::Point;
use crate::{
    camera::Camera,
    layout::{
        Layout,
        geometry::{Rect, Size},
    },
    model::AtlasIndex,
};
use std::collections::HashMap;
use wgpu::util::DeviceExt;

const BASE: u32 = 0;
const STRIP: u32 = 1;
const DETAIL: u32 = 2;
const LABEL: u32 = 3;
const CHUNK: usize = 128;

#[derive(Clone, Copy, bytemuck::Pod, bytemuck::Zeroable)]
#[repr(C)]
struct Quad {
    rect: [f32; 4],
    color: [u8; 4],
    glyph: u32,
    layer: u32,
}

impl Quad {
    fn new(x: f64, y: f64, w: f64, h: f64, color: u32) -> Self {
        let [_, r, g, b] = color.to_be_bytes();
        Self {
            rect: [x as f32, y as f32, w as f32, h as f32],
            color: [r, g, b, 255],
            glyph: 0,
            layer: BASE,
        }
    }
    fn alpha(mut self, alpha: f64) -> Self {
        self.color[3] = (alpha * 255.0).round() as u8;
        self
    }
    fn glyph(mut self, ch: char) -> Self {
        self.glyph = if ch.is_ascii_graphic() {
            ch as u32
        } else {
            127
        };
        self
    }
}

struct Batch {
    buffer: wgpu::Buffer,
    count: u32,
}

impl Batch {
    fn upload(device: &wgpu::Device, quads: &[Quad]) -> Self {
        let buffer = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("Map rectangles"),
            contents: bytemuck::cast_slice(quads),
            usage: wgpu::BufferUsages::VERTEX,
        });
        Self {
            buffer,
            count: quads.len() as u32,
        }
    }
    fn draw(&self, pass: &mut wgpu::RenderPass) {
        if self.count > 0 {
            pass.set_vertex_buffer(0, self.buffer.slice(..));
            pass.draw(0..4, 0..self.count);
        }
    }
}

fn smooth(low: f64, high: f64, value: f64) -> f64 {
    let t = ((value - low) / (high - low)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

pub struct View<'a> {
    nav: Option<&'a Navigation>,
    camera: &'a Camera,
    size: Size,
    world: Rect,
    files: Vec<usize>,
    layout: &'a Layout,
    index: &'a AtlasIndex,
}

impl<'a> View<'a> {
    pub fn navigation(
        nav: &'a Navigation,
        size: Size,
        layout: &'a Layout,
        index: &'a AtlasIndex,
    ) -> Self {
        let camera = nav.transition.as_ref().map_or(&nav.camera, |t| &t.map);
        let mut view = Self::new(camera, size, layout, index);
        view.nav = Some(nav);
        view
    }

    pub fn new(camera: &'a Camera, size: Size, layout: &'a Layout, index: &'a AtlasIndex) -> Self {
        let width = size.width / camera.scale;
        let height = size.height / camera.scale;
        let world = Rect {
            left: camera.center.x - width / 2.0,
            top: camera.center.y + height / 2.0,
            size: Size { width, height },
        };
        let mut files = layout.file_grid.query(world);
        files.retain(|&i| {
            let f = layout.files[i].frame;
            f.right() > world.left
                && f.left < world.right()
                && f.top > world.bottom()
                && f.bottom() < world.top
        });
        if files.len() > 48 {
            files.sort_by_cached_key(|&i| {
                let p = layout.files[i].frame.center();
                ((p.x - camera.center.x).powi(2) + (p.y - camera.center.y).powi(2)).to_bits()
            });
        }
        Self {
            nav: None,
            camera,
            size,
            world,
            files,
            layout,
            index,
        }
    }
}

pub struct Renderer {
    pub hud: hud::Hud,
    pub hits: Vec<LabelHit>,
    pub hover: Option<Hit>,
    pub selected: Option<Target>,
    pub hovered_block: Option<usize>,
    pipeline: pipeline::Pipeline,
    labels: labels::Labels,
    base: Vec<Batch>,
    strips: Vec<Batch>,
    calls: Vec<Batch>,
    chunks: HashMap<(usize, usize), (u64, Batch)>,
    frame: u64,
}

impl Renderer {
    pub fn new(
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        format: wgpu::TextureFormat,
        layout: &Layout,
        index: &AtlasIndex,
    ) -> anyhow::Result<Self> {
        let pipeline = pipeline::Pipeline::new(device, queue, format)?;
        let mut renderer = Self {
            hud: Default::default(),
            hits: vec![],
            hover: None,
            selected: None,
            hovered_block: None,
            pipeline,
            labels: labels::Labels::new(layout, index),
            base: vec![],
            strips: vec![],
            calls: vec![],
            chunks: HashMap::new(),
            frame: 0,
        };
        renderer.build_scene(device, layout, index);
        Ok(renderer)
    }

    pub fn draw(
        &mut self,
        pass: &mut wgpu::RenderPass,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        view: View<'_>,
    ) -> bool {
        let camera = view.camera;
        let size = view.size;
        let fade = smooth(0.20, 0.36, camera.scale);
        let params = [
            camera.center.x,
            camera.center.y,
            size.width,
            size.height,
            camera.scale,
            fade,
        ]
        .map(|v| v as f32);
        queue.write_buffer(&self.pipeline.uniform, 0, bytemuck::cast_slice(&params));
        self.pipeline.bind(pass);
        if let Some(nav) = view.nav {
            if let Some(graph) = &nav.graph {
                if nav.transition.is_none() {
                    self.hits.clear();
                    let mut quads =
                        sheets::build(&view, graph, nav.camera, None, self.hovered_block);
                    self.overlay(&view, &mut quads);
                    if !quads.is_empty() {
                        Batch::upload(device, &quads).draw(pass);
                    }
                    return false;
                }
            }
        }
        for batch in &self.base {
            batch.draw(pass);
        }
        if fade < 0.995 {
            for batch in &self.strips {
                batch.draw(pass);
            }
        }
        let mut pending = false;
        if fade > 0.005 {
            for batch in &self.calls {
                batch.draw(pass);
            }
            pending = self.draw_chunks(device, pass, &view);
        }
        let mut labels = Vec::new();
        if let Some(r) = view.nav.and_then(|n| n.highlight) {
            outline(&mut labels, &view, r, 0xfac74d);
        }
        if let Some(target) = self.selected {
            outline(&mut labels, &view, target.frame(view.layout), 0xfac74d);
        }
        if let Some(hit) = self.hover {
            outline(&mut labels, &view, hit.frame, 0x65cefa);
        }
        if let Some((ArrivalTarget::Source(line), opacity)) = view.nav.and_then(Navigation::arrival)
        {
            let Point { x, y } = view.camera.screen(
                Point {
                    x: line.left,
                    y: line.top,
                },
                size,
            );
            arrival_line(
                &mut labels,
                x,
                y,
                line.size.width * camera.scale,
                line.size.height * camera.scale,
                opacity,
            );
        }
        labels.extend(self.labels.build(&view, &mut self.hits));
        if let Some(t) = view.nav.and_then(|nav| nav.transition.as_ref()) {
            labels.extend(sheets::build(&view, &t.graph, t.camera, Some(t), None));
        }
        self.overlay(&view, &mut labels);
        if !labels.is_empty() {
            Batch::upload(device, &labels).draw(pass);
        }
        pending
    }

    fn draw_chunks(
        &mut self,
        device: &wgpu::Device,
        pass: &mut wgpu::RenderPass,
        view: &View,
    ) -> bool {
        use crate::layout::metrics::{LINE_HEIGHT, line_top};
        self.frame += 1;
        let mut built = 0;
        let mut visible = 0;
        let mut pending = false;
        'files: for &i in &view.files {
            let file = &view.layout.files[i];
            let lines = &view.index.files[file.source].lines;
            let top = line_top(file.frame, 1);
            let first = ((top - view.world.top) / LINE_HEIGHT).floor() as usize;
            let end =
                (((top - view.world.bottom()) / LINE_HEIGHT).ceil() as usize).min(lines.len());
            if first >= end {
                continue;
            }
            for chunk in first / CHUNK..end.div_ceil(CHUNK) {
                if visible == 120 {
                    break 'files;
                }
                visible += 1;
                let entry = self.chunks.entry((i, chunk));
                if matches!(entry, std::collections::hash_map::Entry::Vacant(_)) {
                    if built == 6 {
                        pending = true;
                        continue;
                    }
                    built += 1;
                }
                let (used, batch) = entry.or_insert_with(|| {
                    (
                        self.frame,
                        scene::glyph_chunk(device, file.frame, lines, chunk),
                    )
                });
                *used = self.frame;
                batch.draw(pass);
            }
        }
        let mut bytes = self
            .chunks
            .values()
            .map(|(_, b)| b.buffer.size())
            .sum::<u64>();
        if bytes > 128 << 20 || self.chunks.len() > 360 {
            let mut old: Vec<_> = self
                .chunks
                .iter()
                .filter(|(_, (used, _))| *used != self.frame)
                .map(|(&key, (used, _))| (*used, key))
                .collect();
            old.sort_unstable();
            for (_, key) in old {
                if bytes <= 128 << 20 && self.chunks.len() <= 360 {
                    break;
                }
                bytes -= self.chunks.remove(&key).unwrap().1.buffer.size();
            }
        }
        pending
    }
}

#[cfg(test)]
mod tests;

fn outline(quads: &mut Vec<Quad>, view: &View, r: Rect, color: u32) {
    let Point { x, y } = view.camera.screen(
        Point {
            x: r.left,
            y: r.top,
        },
        view.size,
    );
    let width = r.size.width * view.camera.scale;
    let height = r.size.height * view.camera.scale;
    for mut edge in [
        Quad::new(x, y, width, 1.5, color),
        Quad::new(x, y + height - 1.5, width, 1.5, color),
        Quad::new(x, y, 1.5, height, color),
        Quad::new(x + width - 1.5, y, 1.5, height, color),
    ] {
        edge.layer = LABEL;
        quads.push(edge);
    }
}

fn arrival_line(quads: &mut Vec<Quad>, x: f64, y: f64, width: f64, height: f64, opacity: f64) {
    let gold = 0xffd166;
    let y = y - (5.0 - height).max(0.0) / 2.0;
    let height = height.max(5.0);
    for mut quad in [
        Quad::new(x, y, width, height, gold).alpha(0.24 * opacity),
        Quad::new(x, y, width, 1.5, gold).alpha(opacity),
        Quad::new(x, y + height - 1.5, width, 1.5, gold).alpha(opacity),
    ] {
        quad.layer = LABEL;
        quads.push(quad);
    }
}
