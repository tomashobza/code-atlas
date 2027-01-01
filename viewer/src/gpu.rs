use crate::{
    layout::{Layout, geometry::Size},
    model::AtlasIndex,
    navigation::Navigation,
    renderer::{Renderer, View},
};
use anyhow::{Context, Result};
use std::sync::Arc;
use winit::{dpi::PhysicalSize, window::Window};

pub struct Gpu {
    pub window: Arc<Window>,
    pub renderer: Renderer,
    surface: wgpu::Surface<'static>,
    device: wgpu::Device,
    queue: wgpu::Queue,
    config: wgpu::SurfaceConfiguration,
}

impl Gpu {
    pub fn builder(&self) -> impl FnOnce(&Layout, &AtlasIndex) -> Result<Renderer> + Send + use<> {
        let device = self.device.clone();
        let queue = self.queue.clone();
        let format = self.config.format;
        move |layout, index| Renderer::new(&device, &queue, format, layout, index)
    }
    pub async fn new(window: Arc<Window>, layout: &Layout, index: &AtlasIndex) -> Result<Self> {
        let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor::from_env_or_default());
        let surface = instance
            .create_surface(window.clone())
            .context("Cannot create graphics surface")?;
        let adapter = instance
            .request_adapter(&wgpu::RequestAdapterOptions {
                compatible_surface: Some(&surface),
                ..Default::default()
            })
            .await
            .context("No compatible Vulkan or OpenGL adapter found")?;
        let info = adapter.get_info();
        eprintln!("Code Atlas GPU: {} ({:?})", info.name, info.backend);
        let (device, queue) = adapter
            .request_device(&wgpu::DeviceDescriptor {
                required_limits: wgpu::Limits::downlevel_defaults()
                    .using_resolution(adapter.limits()),
                ..Default::default()
            })
            .await
            .context("Cannot initialize graphics device")?;
        let size = window.inner_size();
        let config = surface
            .get_default_config(&adapter, size.width, size.height)
            .context("Unsupported window surface")?;
        let renderer = Renderer::new(&device, &queue, config.format, layout, index)?;
        let mut gpu = Self {
            renderer,
            window,
            surface,
            device,
            queue,
            config,
        };
        gpu.resize(size);
        Ok(gpu)
    }

    pub fn resize(&mut self, size: PhysicalSize<u32>) {
        self.config.width = size.width;
        self.config.height = size.height;
        // A minimized window can have zero area, which wgpu cannot configure.
        if size.width > 0 && size.height > 0 {
            self.surface.configure(&self.device, &self.config);
            self.window.request_redraw();
        }
    }

    pub fn draw(&mut self, nav: &Navigation, layout: &Layout, index: &AtlasIndex) -> Result<()> {
        if self.config.width == 0 || self.config.height == 0 {
            return Ok(());
        }
        let frame = match self.surface.get_current_texture() {
            Ok(frame) => frame,
            Err(wgpu::SurfaceError::Lost | wgpu::SurfaceError::Outdated) => {
                self.resize(self.window.inner_size());
                return Ok(());
            }
            Err(wgpu::SurfaceError::Timeout) => {
                self.window.request_redraw();
                return Ok(());
            }
            Err(error) => return Err(error).context("Cannot acquire a frame"),
        };
        let view = frame.texture.create_view(&Default::default());
        let mut encoder = self.device.create_command_encoder(&Default::default());
        let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: &view,
                depth_slice: None,
                resolve_target: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(wgpu::Color {
                        r: 0.00335,
                        g: 0.0044,
                        b: 0.0067,
                        a: 1.0,
                    }),
                    store: wgpu::StoreOp::Store,
                },
            })],
            ..Default::default()
        });
        let dpi = self.window.scale_factor();
        let size = Size {
            width: self.config.width as f64 / dpi,
            height: self.config.height as f64 / dpi,
        };
        let pending = self.renderer.draw(
            &mut pass,
            &self.device,
            &self.queue,
            View::navigation(nav, size, layout, index),
        );
        drop(pass);
        if pending {
            self.window.request_redraw();
        }
        self.queue.submit([encoder.finish()]);
        self.window.pre_present_notify();
        frame.present();
        Ok(())
    }
}
