use super::*;
use serde_json::json;

#[test]
#[ignore = "requires a wgpu adapter"]
fn map_renders_strips_transition_and_glyphs() {
    let instance = wgpu::Instance::new(&wgpu::InstanceDescriptor::from_env_or_default());
    let adapter = pollster::block_on(instance.request_adapter(&Default::default())).unwrap();
    let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor {
        required_limits: wgpu::Limits::downlevel_defaults(),
        ..Default::default()
    }))
    .unwrap();
    let index: AtlasIndex = serde_json::from_value(json!({
        "files":[{"path":"sample.ts","lines":vec!["export const x = 12;";40],"symbols":[]}],
        "calls":[]
    }))
    .unwrap();
    let layout = Layout::build(&index);
    let format = wgpu::TextureFormat::Rgba8UnormSrgb;
    let mut renderer = Renderer::new(&device, &queue, format, &layout, &index).unwrap();
    let size = wgpu::Extent3d {
        width: 512,
        height: 512,
        depth_or_array_layers: 1,
    };
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: None,
        size,
        format,
        dimension: wgpu::TextureDimension::D2,
        mip_level_count: 1,
        sample_count: 1,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
        view_formats: &[],
    });
    let target = texture.create_view(&Default::default());
    let buffer = device.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: 512 * 512 * 4,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    for scale in [0.18, 0.28, 1.0] {
        let camera = Camera {
            center: layout.files[0].frame.center(),
            scale,
        };
        let view = View::new(
            &camera,
            Size {
                width: 512.0,
                height: 512.0,
            },
            &layout,
            &index,
        );
        let mut encoder = device.create_command_encoder(&Default::default());
        let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: &target,
                resolve_target: None,
                depth_slice: None,
                ops: wgpu::Operations::default(),
            })],
            ..Default::default()
        });
        assert!(!renderer.draw(&mut pass, &device, &queue, view));
        drop(pass);
        encoder.copy_texture_to_buffer(
            texture.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &buffer,
                layout: wgpu::TexelCopyBufferLayout {
                    bytes_per_row: Some(2048),
                    ..Default::default()
                },
            },
            size,
        );
        queue.submit([encoder.finish()]);
        buffer
            .slice(..)
            .map_async(wgpu::MapMode::Read, |result| result.unwrap());
        device.poll(wgpu::PollType::Wait).unwrap();
        // Only keywords are coral. A clear surface, cards or labels alone must fail.
        let colored = buffer
            .slice(..)
            .get_mapped_range()
            .chunks_exact(4)
            .filter(|p| p[0] > 100 && p[0] as u16 > p[1] as u16 * 3 / 2)
            .count();
        assert!(colored > 50, "scale {scale}: {colored} keyword pixels");
        assert_eq!(renderer.chunks.is_empty(), scale <= 0.20);
        buffer.unmap();
    }
}
