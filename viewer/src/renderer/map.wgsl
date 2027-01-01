struct View {
    center: vec2f,
    size: vec2f,
    scale: f32,
    fade: f32,
}
@group(0) @binding(0) var<uniform> view: View;
@group(0) @binding(1) var atlas: texture_2d<f32>;
@group(0) @binding(2) var filtering: sampler;

struct Vertex {
    @builtin(position) position: vec4f,
    @location(0) color: vec4f,
    @location(1) uv: vec2f,
}

@vertex fn vertex(@builtin(vertex_index) i: u32, @location(0) rect: vec4f,
    @location(1) color: vec4f, @location(2) glyph: u32, @location(3) layer: u32) -> Vertex {
    let corner = vec2f(f32(i & 1u), f32(i >> 1u));
    var offset = (rect.xy - view.center) * vec2f(1, -1);
    var pixel = (offset + corner * rect.zw) * view.scale + view.size * 0.5;
    var alpha = color.a;
    switch layer {
        case 1u: { alpha *= 1.0 - view.fade; }
        case 2u: { alpha *= view.fade; }
        case 3u: { pixel = rect.xy + corner * rect.zw; }
        // Screen-space segments and triangular arrow tips share the quad strip.
        case 4u, 5u: {
            let delta = rect.zw - rect.xy;
            let normal = normalize(vec2f(-delta.y, delta.x));
            let radius = select(1.25, 5.0 * (1.0-corner.x), layer == 5u);
            pixel = rect.xy + corner.x * delta + normal * radius * (corner.y*2.0-1.0);
        }
        default: {}
    }
    let position = vec4f((pixel / view.size - 0.5) * vec2f(2, -2), 0, 1);
    let cell = vec2f(f32(glyph % 16u), f32(glyph / 16u));
    let uv = (cell + corner) / vec2f(16, 8);
    let rgb = select(pow((color.rgb + 0.055) / 1.055, vec3f(2.4)), color.rgb/12.92, color.rgb <= vec3f(0.04045));
    return Vertex(position, vec4f(rgb, alpha), select(uv, vec2f(-1), glyph == 0u));
}

@fragment fn fragment(v: Vertex) -> @location(0) vec4f {
    let coverage = textureSampleBias(atlas, filtering, v.uv, -0.55).r;
    return vec4f(v.color.rgb, v.color.a * select(coverage, 1.0, v.uv.x < 0));
}
