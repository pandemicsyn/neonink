import Metal

/// A single triangle covers the sky. The ridge and stars stay in SwiftUI.
struct AuroraPipeline: Sendable {
    let state: any MTLRenderPipelineState
    let queue: any MTLCommandQueue

    /// Share the in-flight compilation as well as its result across windows and previews.
    private static let shared = Task { await compile() }

    static func prepare() async -> AuroraPipeline? {
        await shared.value
    }

    @concurrent
    private static func compile() async -> AuroraPipeline? {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? await device.makeLibrary(source: shader, options: nil) else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "skyVertex")
        descriptor.fragmentFunction = library.makeFunction(name: "skyFragment")
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let state = try? await device.makeRenderPipelineState(descriptor: descriptor) else { return nil }
        return AuroraPipeline(state: state, queue: queue)
    }

    struct Uniforms {
        var timeAndIntensity: SIMD2<Float>
        var green = SIMD3<Float>(30, 230, 151)
        var blue = SIMD3<Float>(12, 80, 119)
        var purple = SIMD3<Float>(115, 40, 152)
        var background = SIMD3<Float>(repeating: -1)
    }

    /// Metal port of site/src/scripts/aurora.frag.
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct Uniforms {
        float2 timeAndIntensity;
        float3 green, blue, purple, background;
    };

    struct Vertex {
        float4 position [[position]];
        float2 uv;
    };

    vertex Vertex skyVertex(uint id [[vertex_id]]) {
        float2 uv = float2((id << 1) & 2, id & 2);
        return {float4(uv * 2.0 - 1.0, 0.0, 1.0), uv};
    }

    float grain(float x) {
        float2 p = floor(x) + float2(0, 1);
        float2 n = fract(sin((p - 4096.0 * floor(p / 4096.0)) * 12.9898) * 43758.5453);
        return mix(n.x, n.y, smoothstep(0.0, 1.0, fract(x))) - 0.5;
    }

    float curtain(float x, float y, float layer, float seconds) {
        float t = seconds * (.34 + layer * .065);
        float drift = x + .055 * sin(t + x * 3. + layer);
        float edge = .44 + .13 * sin(4. * drift + layer * .5)
                         + .12 * cos(2. * x + layer + .28 * sin(t))
                         + .03 * sin(9. * x + layer + t)
                         + .012 * sin(23. * x - 1.3 * t + layer);
        float h = y - edge;
        float falloff = exp(-abs(h) * (h > 0. ? 30. : 7.));
        float strands = x * 330. + 3. * sin(5. * x + t) + h * 9. + layer * 97.;
        float rays = .26 * grain(strands) + .18 * grain(strands * .21 - t);
        return falloff * (.72 + .28 * sin(11. * x + layer - t) + rays);
    }

    fragment float4 skyFragment(Vertex v [[stage_in]], constant Uniforms &u [[buffer(0)]]) {
        float x = v.uv.x * 1400. / 480.;
        float y = 1. - v.uv.y;
        float seconds = u.timeAndIntensity.x;
        float3 sky = float3(6,8,34) + y * y * float3(75,42,120);
        float3 lights = curtain(x, y, 0., seconds) * u.green
                      + curtain(x, y, 1., seconds) * u.blue
                      + curtain(x, y, 2., seconds) * u.purple;
        if (u.background.x >= 0.) {
            // Reader colours are offsets from the paper so light themes can darken.
            return float4(saturate(u.background + lights * u.timeAndIntensity.y), 1.);
        }
        return float4((sky + lights) / 255., 1.);
    }
    """
}
