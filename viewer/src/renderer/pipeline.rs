use anyhow::{Error, Result};
use wgpu::util::DeviceExt;

fn atlas(device: &wgpu::Device, queue: &wgpu::Queue) -> Result<wgpu::TextureView> {
    let font = fontdue::Font::from_bytes(
        include_bytes!("../../assets/JetBrainsMono-Regular.ttf") as &[u8],
        Default::default(),
    )
    .map_err(Error::msg)?;
    // Four texels per logical unit, with padding around each glyph for filtering.
    let mut pixels = vec![0u8; 512 * 512];
    for slot in 33..=127 {
        let ch = if slot == 127 {
            '□'
        } else {
            slot as u8 as char
        };
        let (metrics, bitmap) = font.rasterize(ch, 48.0);
        let x = (slot % 16) * 32;
        let y = (slot / 16) * 64;
        let left = 2 + metrics.xmin;
        let top = 50 - metrics.ymin - metrics.height as i32;
        for row in 0..metrics.height {
            for col in 0..metrics.width {
                let dx = left + col as i32;
                let dy = top + row as i32;
                if (0..32).contains(&dx) && (0..64).contains(&dy) {
                    pixels[(y + dy as usize) * 512 + x + dx as usize] =
                        bitmap[row * metrics.width + col];
                }
            }
        }
    }
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("JetBrains Mono"),
        size: wgpu::Extent3d {
            width: 512,
            height: 512,
            depth_or_array_layers: 1,
        },
        mip_level_count: 4,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::R8Unorm,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        view_formats: &[],
    });
    let mut side = 512;
    for mip_level in 0..4 {
        queue.write_texture(
            wgpu::TexelCopyTextureInfo {
                mip_level,
                ..texture.as_image_copy()
            },
            &pixels,
            wgpu::TexelCopyBufferLayout {
                bytes_per_row: Some(side as u32),
                ..Default::default()
            },
            wgpu::Extent3d {
                width: side as u32,
                height: side as u32,
                depth_or_array_layers: 1,
            },
        );
        for y in 0..side / 2 {
            for x in 0..side / 2 {
                let i = 2 * (y * side + x);
                let sum = [i, i + 1, i + side, i + side + 1]
                    .into_iter()
                    .map(|j| pixels[j] as u16)
                    .sum::<u16>();
                pixels[y * (side / 2) + x] = (sum / 4) as u8;
            }
        }
        side /= 2;
    }
    Ok(texture.create_view(&Default::default()))
}

pub struct Pipeline {
    pipeline: wgpu::RenderPipeline,
    group: wgpu::BindGroup,
    pub uniform: wgpu::Buffer,
}

impl Pipeline {
    pub fn new(
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        format: wgpu::TextureFormat,
    ) -> Result<Self> {
        let shader = device.create_shader_module(wgpu::include_wgsl!("map.wgsl"));
        let pipeline=device.create_render_pipeline(&wgpu::RenderPipelineDescriptor{
            label:Some("Atlas"), layout:None,
            vertex:wgpu::VertexState{module:&shader,entry_point:Some("vertex"),compilation_options:Default::default(),
                buffers:&[wgpu::VertexBufferLayout{array_stride:size_of::<super::Quad>() as u64, step_mode:wgpu::VertexStepMode::Instance,
                attributes:&wgpu::vertex_attr_array![0=>Float32x4,1=>Unorm8x4,2=>Uint32,3=>Uint32]}]},
            fragment:Some(wgpu::FragmentState{module:&shader,entry_point:Some("fragment"),compilation_options:Default::default(),
                targets:&[Some(wgpu::ColorTargetState{format,blend:Some(wgpu::BlendState::ALPHA_BLENDING),write_mask:wgpu::ColorWrites::ALL})]}),
            primitive:wgpu::PrimitiveState{topology:wgpu::PrimitiveTopology::TriangleStrip,..Default::default()},
            depth_stencil:None,multisample:Default::default(),multiview:None,cache:None
        });
        let uniform = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("Camera"),
            contents: &[0; 32],
            usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
        });
        let view = atlas(device, queue)?;
        let sampler = device.create_sampler(&wgpu::SamplerDescriptor {
            mag_filter: wgpu::FilterMode::Linear,
            min_filter: wgpu::FilterMode::Linear,
            mipmap_filter: wgpu::FilterMode::Linear,
            ..Default::default()
        });
        let group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: None,
            layout: &pipeline.get_bind_group_layout(0),
            entries: &[
                wgpu::BindGroupEntry {
                    binding: 0,
                    resource: uniform.as_entire_binding(),
                },
                wgpu::BindGroupEntry {
                    binding: 1,
                    resource: wgpu::BindingResource::TextureView(&view),
                },
                wgpu::BindGroupEntry {
                    binding: 2,
                    resource: wgpu::BindingResource::Sampler(&sampler),
                },
            ],
        });
        Ok(Self {
            pipeline,
            group,
            uniform,
        })
    }
    pub fn bind(&self, pass: &mut wgpu::RenderPass) {
        pass.set_pipeline(&self.pipeline);
        pass.set_bind_group(0, &self.group, &[]);
    }
}
