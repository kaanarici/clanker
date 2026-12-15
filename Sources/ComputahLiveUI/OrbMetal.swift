import AppKit
import MetalKit
import SwiftUI

/// Computah's orb drawn by a small Metal fragment shader: a round refracting lens with two
/// pigment pools that drift and twist with the voice, a frosted silver rim, an inner light band,
/// a lit upper-left shoulder and rim highlights that flare on syllables.
struct MetalOrbView: NSViewRepresentable {
    var voiceLevel: Float
    var isListening: Bool
    var reduceMotion: Bool

    func makeCoordinator() -> OrbRenderer? { OrbRenderer.make() }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: context.coordinator?.device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.layer?.isOpaque = false
        view.preferredFramesPerSecond = 120
        view.delegate = context.coordinator
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        context.coordinator?.voiceTarget = voiceLevel
        context.coordinator?.listenTarget = isListening ? 1 : 0
        context.coordinator?.reduceMotion = reduceMotion
    }

    static var isAvailable: Bool { OrbRenderer.shared != nil }
}

final class OrbRenderer: NSObject, MTKViewDelegate {
    static let shared: (MTLDevice, MTLRenderPipelineState)? = {
        guard let device = MTLCreateSystemDefaultDevice(),
              let library = try? device.makeLibrary(source: shaderSource, options: nil) else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "orbVertex")
        desc.fragmentFunction = library.makeFunction(name: "orbFragment")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else { return nil }
        return (device, pipeline)
    }()

    let device: MTLDevice
    private let pipeline: MTLRenderPipelineState
    private let queue: MTLCommandQueue

    var voiceTarget: Float = 0
    var listenTarget: Float = 0
    var reduceMotion = false

    private var speech: Float = 0
    private var listen: Float = 0
    private var phase: Float = 0
    private var lastTime = CACurrentMediaTime()

    /// One frame of the voice envelope and drift. A calm swell, not a flicker: room noise below the
    /// floor counts as silence; it rises over ~0.12 s on a syllable and settles over ~0.45 s between
    /// words. Speech only changes how fast the light drifts, never where it is, so it can't jump.
    nonisolated static func step(speech: Float, phase: Float, level: Float, dt: Float, still: Bool) -> (speech: Float, phase: Float) {
        let floor: Float = 0.12
        let raw = max(0, min(1, level))
        let target = raw < floor ? 0 : (raw - floor) / (1 - floor)
        let tau: Float = target > speech ? 0.12 : 0.45
        let s = speech + (target - speech) * (1 - exp(-dt / tau))
        return (s, still ? phase : phase + dt * (0.45 + 0.9 * s))
    }

    static func make() -> OrbRenderer? {
        guard let (device, pipeline) = shared, let queue = device.makeCommandQueue() else { return nil }
        return OrbRenderer(device: device, pipeline: pipeline, queue: queue)
    }

    private init(device: MTLDevice, pipeline: MTLRenderPipelineState, queue: MTLCommandQueue) {
        self.device = device
        self.pipeline = pipeline
        self.queue = queue
        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        let now = CACurrentMediaTime()
        let dt = Float(min(1.0 / 20.0, now - lastTime))
        lastTime = now

        (speech, phase) = Self.step(speech: speech, phase: phase, level: voiceTarget, dt: dt, still: reduceMotion)
        listen += (listenTarget - listen) * (1 - exp(-dt / 0.35))

        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var uniforms = SIMD4<Float>(phase, speech, listen, 0)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        buffer.commit()
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VOut { float4 position [[position]]; float2 p; };

    vertex VOut orbVertex(uint id [[vertex_id]]) {
        float2 t = float2((id << 1) & 2, id & 2);
        VOut o;
        o.position = float4(t * 2.0 - 1.0, 0.0, 1.0);
        o.p = float2(o.position.x, -o.position.y) * 1.06;   // y down, small margin for the edge
        return o;
    }

    // u.x phase, u.y speech envelope, u.z listening blend
    // A real glass sphere: every pixel hits the sphere's surface, refracts into it and looks
    // through a soft glowing blue volume; the surface reflects a soft sky by Fresnel.
    float3 rotY(float3 v, float a) { float c = cos(a), s = sin(a); return float3(c * v.x + s * v.z, v.y, -s * v.x + c * v.z); }
    float3 rotX(float3 v, float a) { float c = cos(a), s = sin(a); return float3(v.x, c * v.y - s * v.z, s * v.y + c * v.z); }

    fragment half4 orbFragment(VOut in [[stage_in]], constant float4& u [[buffer(0)]]) {
        float phase = u.x, speech = u.y, listen = u.z;
        float2 p = in.p;                                  // x right, y down, unit radius
        float r = length(p);
        float aa = max(fwidth(r), 1e-4);
        float cover = 1.0 - smoothstep(1.0 - aa, 1.0 + aa, r);
        if (cover <= 0.0) return half4(0);

        // Surface point and normal on the sphere (z toward the viewer).
        float z = sqrt(max(0.0, 1.0 - r * r));
        float3 P = float3(p, z);
        float3 N = P;
        float3 I = float3(0, 0, -1);

        // Refract into the ball and march to the far side through the glowing volume.
        float3 T = refract(I, N, 1.0 / 1.33);
        float tExit = max(0.0, -2.0 * dot(P, T));
        float a = phase * 0.5;   // the phase already speeds up with speech; scaling it again here made it jump
        float3 c1 = rotY(rotX(float3(0.28, -0.30, 0.10), 0.4 * sin(a * 0.7)), a);           // light pool
        float3 c2 = rotY(rotX(float3(-0.22, 0.34, -0.16), 0.3 * cos(a * 0.6)), a * 0.8 + 2.1); // deep pool
        float lightAcc = 0.0, deepAcc = 0.0, coreAcc = 0.0;
        const int steps = 14;
        for (int i = 0; i < steps; i++) {
            float3 q = P + T * tExit * (float(i) + 0.5) / float(steps);
            float3 d1 = q - c1, d2 = q - c2;
            lightAcc += exp(-dot(d1, d1) * (6.0 - 2.0 * speech));
            deepAcc += exp(-dot(d2, d2) * 5.0);
            coreAcc += exp(-dot(q, q) * 2.6);
        }
        lightAcc /= float(steps); deepAcc /= float(steps); coreAcc /= float(steps);
        float thickness = tExit * 0.5;                         // 0 at the rim, ~1 through the middle

        // The colour lives inside: a glowing marble core floating in clear glass.
        float3 deepBlue = mix(float3(0.10, 0.24, 0.70), float3(0.04, 0.28, 0.92), listen);
        float3 midBlue  = mix(float3(0.30, 0.52, 0.95), float3(0.20, 0.60, 1.00), listen);
        float3 iceBlue  = mix(float3(0.78, 0.88, 1.00), float3(0.70, 0.92, 1.00), listen);
        float3 body = mix(deepBlue, midBlue, saturate(0.2 + 1.4 * coreAcc));
        body = mix(body, iceBlue, saturate(lightAcc * (1.8 + 0.8 * speech)));
        body = mix(body, deepBlue * 0.75, saturate(deepAcc * 1.2));
        float density = saturate(1.5 * coreAcc + 1.1 * lightAcc + 0.9 * deepAcc) * saturate(thickness * 1.6);
        float volA = 0.30 + 0.62 * density;

        // Frosted shell: a faint milky veil, brighter toward the top where the light scatters in.
        float3 R = reflect(I, N);
        float3 sky = mix(float3(0.62, 0.72, 0.90), float3(0.97, 0.99, 1.0), smoothstep(-0.3, 0.7, -R.y));
        float fres = pow(1.0 - z, 3.0);
        float veil = 0.10 + 0.10 * smoothstep(0.6, -0.8, p.y);
        float3 col = mix(body, float3(0.94, 0.97, 1.0), veil);
        col = mix(col, sky, saturate(fres * 0.85));

        // Glass edge: a thin bright rim with a slightly darker band just inside it.
        float rimLine = smoothstep(0.90, 0.995, r);
        float band = exp(-pow((r - 0.86) / 0.06, 2.0));
        col *= 1.0 - 0.16 * band;
        col = mix(col, float3(1.0), 0.30 * rimLine * smoothstep(0.9, -0.6, p.y) + 0.12 * rimLine);
        // Frost scatters light at the edges: a soft luminous halo inside the rim, not a hard line.
        float frost = smoothstep(0.55, 0.98, r);
        col = mix(col, mix(iceBlue, float3(1.0), 0.4), 0.30 * frost);
        // Fine frosted grain, too small to read as texture, just takes the gloss off.
        float grain = fract(sin(dot(floor(in.position.xy), float2(12.9898, 78.233))) * 43758.5453) - 0.5;   // one pixel at any size
        col += grain * 0.025;

        // A small crisp glint softened by the frost, and a faint window reflection beside it.
        float3 L = normalize(float3(-0.55, -0.7, 0.6));
        float nh = saturate(dot(N, normalize(L + float3(0, 0, 1))));
        float glint = 0.42 * pow(nh, 36.0) + 0.16 * pow(nh, 9.0);
        col += glint;

        // Light focused through the ball glows on the lower inside edge.
        float caustic = exp(-pow((r - 0.70) / 0.18, 2.0)) * smoothstep(-0.1, 0.8, p.y) * (1.0 - smoothstep(0.2, 0.9, -p.x)) * 1.2;
        col += caustic * mix(float3(0.30, 0.45, 0.70), float3(0.25, 0.60, 1.00), listen) * (0.9 + 0.6 * speech);

        // Mostly see-through: the core and the edge carry the opacity.
        float alpha = 1.0 - (1.0 - volA) * (1.0 - saturate(0.85 * fres + 0.35 * rimLine + 0.35 * frost + glint + 0.5 * caustic));
        alpha = min(alpha, 0.97) * cover;
        return half4(half3(saturate(col) * alpha), half(alpha));
    }
    """
}
