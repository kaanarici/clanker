import AppKit
import MetalKit
import SwiftUI

/// Computah's orb drawn by a small Metal fragment shader: a frosted blue core with two pigment
/// pools that drift with the voice, sitting just inside a clear glass shell with a hairline band,
/// a Fresnel rim and the curved reflection of a softbox up and to the left.
struct MetalOrbView: NSViewRepresentable {
    var voiceLevel: Float
    var isListening: Bool
    var reduceMotion: Bool
    var isVisible: Bool = true
    /// Only the colour, thinning out towards the edge, for an orb whose body is system glass.
    var colourOnly = false
    /// Told when frames have really been drawn.
    var pulse: OrbPulse?

    /// The glass orb's colour is always flowing, so it never drops to a rate where that would stutter.
    /// A voice gets every frame; the slow drift of silence looks the same at half.
    var framesPerSecond: Int { voiceLevel > 0.26 ? 60 : colourOnly ? 30 : 15 }

    func makeCoordinator() -> OrbRenderer? { OrbRenderer.make() }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: context.coordinator?.device)
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        view.layer?.isOpaque = false
        view.preferredFramesPerSecond = framesPerSecond
        view.isPaused = !isVisible || reduceMotion
        view.enableSetNeedsDisplay = false
        view.delegate = context.coordinator
        context.coordinator?.voiceTarget = voiceLevel
        context.coordinator?.colourOnly = colourOnly
        context.coordinator?.listenTarget = isListening ? 1 : 0
        context.coordinator?.reduceMotion = reduceMotion
        context.coordinator?.isVisible = isVisible
        context.coordinator?.pulse = pulse
        if reduceMotion && isVisible {
            DispatchQueue.main.async {
                if view.window?.isVisible == true && view.drawableSize.width > 0 { view.draw() }
            }
        }
        return view
    }

    func updateNSView(_ view: MTKView, context: Context) {
        let prevVisible = context.coordinator?.isVisible ?? false
        let prevReduce = context.coordinator?.reduceMotion ?? false
        let prevColourOnly = context.coordinator?.colourOnly ?? false
        context.coordinator?.voiceTarget = voiceLevel
        context.coordinator?.colourOnly = colourOnly
        context.coordinator?.listenTarget = isListening ? 1 : 0
        context.coordinator?.reduceMotion = reduceMotion
        context.coordinator?.isVisible = isVisible
        if view.preferredFramesPerSecond != framesPerSecond { view.preferredFramesPerSecond = framesPerSecond }
        let shouldPause = !isVisible || reduceMotion
        if view.isPaused != shouldPause {
            view.isPaused = shouldPause
            if !shouldPause { context.coordinator?.resetClock() }
        }
        if reduceMotion && isVisible && (!prevVisible || !prevReduce || prevColourOnly != colourOnly) {
            DispatchQueue.main.async {
                if view.window?.isVisible == true && view.drawableSize.width > 0 { view.draw() }
            }
        }
    }

    static var isAvailable: Bool { OrbRenderer.shared != nil }
}

/// When the orb last finished a frame on the graphics processor.
final class OrbPulse: @unchecked Sendable {
    private let lock = NSLock()
    private var last = -Double.infinity
    func beat() { lock.withLock { last = CACurrentMediaTime() } }
    func reset() { lock.withLock { last = -Double.infinity } }
    var age: Double { lock.withLock { CACurrentMediaTime() - last } }
}

package final class OrbRenderer: NSObject, MTKViewDelegate {
    static let shared: (MTLDevice, MTLRenderPipelineState, MTLCommandQueue)? = {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: shaderSource, options: nil) else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "orbVertex")
        desc.fragmentFunction = library.makeFunction(name: "orbFragment")
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else { return nil }
        return (device, pipeline, queue)
    }()

    let device: MTLDevice
    private let pipeline: MTLRenderPipelineState
    private let queue: MTLCommandQueue

    var voiceTarget: Float = 0
    var listenTarget: Float = 0
    var reduceMotion = false
    var isVisible = true
    var colourOnly = false
    var pulse: OrbPulse?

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
        guard let (device, pipeline, queue) = shared else { return nil }
        return OrbRenderer(device: device, pipeline: pipeline, queue: queue)
    }

    private init(device: MTLDevice, pipeline: MTLRenderPipelineState, queue: MTLCommandQueue) {
        self.device = device
        self.pipeline = pipeline
        self.queue = queue
        super.init()
    }

    func resetClock() { lastTime = CACurrentMediaTime() }

    package func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if reduceMotion && isVisible && !Self.broken && size.width > 0 && size.height > 0 {
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self, self.reduceMotion, self.isVisible, !Self.broken,
                      let view, view.window?.isVisible == true, view.drawableSize.width > 0 else { return }
                view.draw()
            }
        }
    }

    /// Checks stop every orb from drawing, as a graphics fault would.
    package nonisolated(unsafe) static var broken = false

    package func draw(in view: MTKView) {
        if Self.broken || !isVisible { return }
        guard let window = view.window, window.isVisible else { return }
        let now = CACurrentMediaTime()
        let dt = Float(min(1.0 / 20.0, now - lastTime))
        lastTime = now

        (speech, phase) = Self.step(speech: speech, phase: phase, level: voiceTarget, dt: dt, still: reduceMotion)
        listen += (listenTarget - listen) * (1 - exp(-dt / 0.35))

        guard let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var uniforms = SIMD4<Float>(phase, speech, listen, colourOnly ? 1 : 0)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<SIMD4<Float>>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        buffer.present(drawable)
        if let pulse { buffer.addCompletedHandler { if $0.status == .completed { pulse.beat() } } }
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

    // u.x phase, u.y speech envelope, u.z listening blend, u.w colour only
    // Every core pixel hits the core's surface, refracts into it and looks through a soft glowing
    // blue volume; the outer shell reflects a soft sky by Fresnel.
    float3 rotY(float3 v, float a) { float c = cos(a), s = sin(a); return float3(c * v.x + s * v.z, v.y, -s * v.x + c * v.z); }
    float3 rotX(float3 v, float a) { float c = cos(a), s = sin(a); return float3(v.x, c * v.y - s * v.z, s * v.y + c * v.z); }

    // A softbox seen in the shell: a patch of reflected directions, soft at its sides (phi) and
    // between where it starts (theta.x..y) and where it ends near the rim (thetaOut.x..y).
    float softbox(float phi, float theta, float centre, float half_, float soft, float2 thetaIn, float2 thetaOut) {
        float d = abs(fmod(phi - centre + 9.42478, 6.28319) - 3.14159);
        return (1.0 - smoothstep(half_, half_ + soft, d)) * smoothstep(thetaIn.x, thetaIn.y, theta) * (1.0 - smoothstep(thetaOut.x, thetaOut.y, theta));
    }

    fragment half4 orbFragment(VOut in [[stage_in]], constant float4& u [[buffer(0)]]) {
        float phase = u.x, speech = u.y, listen = u.z;
        const float rc = 0.935, warp = 0.06;              // core radius inside the glass; edge squeeze
        float2 po = in.p;                                 // x right, y down, unit radius of the glass
        float ro = length(po);
        float aa = max(fwidth(ro), 1e-4);
        float cover = 1.0 - smoothstep(1.0 - aa, 1.0 + aa, ro);
        if (cover <= 0.0) return half4(0);

        float3 deepBlue = mix(float3(0.10, 0.24, 0.70), float3(0.04, 0.28, 0.92), listen);
        float3 midBlue  = mix(float3(0.30, 0.52, 0.95), float3(0.20, 0.60, 1.00), listen);
        float3 iceBlue  = mix(float3(0.78, 0.88, 1.00), float3(0.70, 0.92, 1.00), listen);

        if (u.w > 0.5) {
            // Coloured light held in clear glass, always on the move: the whole gradient sways, three pools wander
            // through it, and the folds between them keep turning over. A voice stirs it faster (the phase) and
            // sends the pools further out. Gone before the rim, so the glass's own edge keeps the wallpaper's colour.
            float t = phase * 2.0;
            float2 q = po;
            q += (0.17 + 0.05 * speech) * float2(sin(2.3 * po.y + 1.1 * t), cos(2.0 * po.x - 0.9 * t));
            q += 0.08 * float2(sin(3.9 * q.y - 1.6 * t + 1.3), cos(3.5 * q.x + 1.3 * t));
            float tilt = 0.60 * sin(0.47 * t) + 0.28 * sin(0.83 * t + 1.0);
            float2 down = float2(sin(tilt), cos(tilt));
            float reach = 0.36 + 0.12 * speech;
            float2 light = q - (float2(-0.10, -0.18) + reach * float2(cos(0.90 * t), 0.85 * sin(1.13 * t)));
            float2 deep  = q - (float2(0.06, 0.20) + reach * float2(cos(0.71 * t + 2.6), sin(0.97 * t + 0.8)));
            float2 aqua  = q - (float2(0.0, 0.12) + (reach + 0.10) * float2(sin(0.61 * t + 4.0), cos(0.79 * t + 2.1)));

            float sink = smoothstep(-0.80, 0.75, dot(q, down));
            float3 c = mix(mix(iceBlue, midBlue, 0.30), mix(midBlue, deepBlue, 0.68), sink);
            c = mix(c, deepBlue, 0.80 * exp(-dot(deep, deep) * 5.0));
            c = mix(c, float3(0.30, 0.86, 0.98), 0.62 * exp(-dot(aqua, aqua) * 6.5));
            c = mix(c, iceBlue, (0.72 + 0.20 * speech) * exp(-dot(light, light) * (7.0 - 2.0 * speech)));
            // Light gathers low in the ball and swings with the gradient.
            float glow = exp(-pow((ro - 0.72) / 0.17, 2.0)) * smoothstep(0.1, 0.85, dot(po, down));
            c += glow * (0.50 + 0.40 * speech) * float3(0.30, 0.75, 0.85);
            float fill = 1.0 - smoothstep(0.80, 1.0, ro);
            float frosted = exp(-pow((ro - 0.91) / 0.06, 2.0));
            c = mix(c, float3(1.0), 0.45 * frosted);
            float al = saturate(fill * 0.90 + 0.16 * frosted);
            // The room's softbox stays where the room is, up and to the left: the colour moves under it.
            float2 box = po - float2(-0.36, -0.52);
            c = mix(c, float3(1.0), 0.55 * exp(-dot(box, box) / 0.055));
            return half4(half3(saturate(c) * al * cover), half(al * cover));
        }

        // The frosted blue core is a ball of its own floating just inside the clear glass. The shell
        // squeezes what's behind its edge a little, so the core's light bends near the rim.
        float2 p = po / rc;
        float r = length(p);
        p *= 1.0 - warp * r * r;
        r = length(p);
        float coreCover = 1.0 - smoothstep(rc - 2.5 * aa, rc + aa, ro);
        r = min(r, 0.999);

        // Surface point and normal on the core (z toward the viewer).
        float z = sqrt(max(0.0, 1.0 - r * r));
        float3 P = float3(p, z);
        float3 N = P;
        float3 I = float3(0, 0, -1);

        // Refract into the core and march to the far side through the glowing volume.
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
        float3 body = mix(deepBlue, midBlue, saturate(0.2 + 1.4 * coreAcc));
        body = mix(body, iceBlue, saturate(lightAcc * (1.8 + 0.8 * speech)));
        body = mix(body, deepBlue * 0.75, saturate(deepAcc * 1.2));
        float density = saturate(1.5 * coreAcc + 1.1 * lightAcc + 0.9 * deepAcc) * saturate(thickness * 1.6);
        float volA = 0.30 + 0.62 * density;

        // Frosted core surface: a faint milky veil, brighter toward the top where the light scatters in.
        float3 R = reflect(I, N);
        float3 sky = mix(float3(0.62, 0.72, 0.90), float3(0.97, 0.99, 1.0), smoothstep(-0.3, 0.7, -R.y));
        float fres = pow(1.0 - z, 3.0);
        float veil = 0.10 + 0.10 * smoothstep(0.6, -0.8, p.y);
        float3 col = mix(body, float3(0.94, 0.97, 1.0), veil);
        col = mix(col, sky, saturate(fres * 0.85));

        // Core edge: a thin bright rim with a slightly darker band just inside it.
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

        // A soft glint on the frosted core; the shell carries the softbox reflection.
        float3 L = normalize(float3(-0.55, -0.7, 0.6));
        float3 H = normalize(L + float3(0, 0, 1));
        float glint = 0.42 * pow(saturate(dot(N, H)), 36.0) + 0.16 * pow(saturate(dot(N, H)), 9.0);
        col += glint * 0.9;

        // Light focused through the ball glows on the lower inside edge.
        float caustic = exp(-pow((r - 0.70) / 0.18, 2.0)) * smoothstep(-0.1, 0.8, p.y) * (1.0 - smoothstep(0.2, 0.9, -p.x)) * 1.2;
        col += caustic * mix(float3(0.30, 0.45, 0.70), float3(0.25, 0.60, 1.00), listen) * (0.9 + 0.6 * speech);

        // Mostly see-through: the core and its edge carry the opacity.
        float coreA = 1.0 - (1.0 - volA) * (1.0 - saturate(0.85 * fres + 0.35 * rimLine + 0.35 * frost + glint + 0.5 * caustic));
        coreA = min(coreA, 0.97) * coreCover;

        // The clear outer shell: mostly see-through, a soft sky reflection by Fresnel and a hairline rim.
        float zo = sqrt(max(0.0, 1.0 - ro * ro));
        float3 No = float3(po, zo);
        float3 Ro = reflect(I, No);
        float3 skyO = mix(float3(0.70, 0.80, 0.95), float3(1.0), smoothstep(-0.3, 0.7, -Ro.y));
        float fresO = pow(1.0 - zo, 4.0);
        float rimO = smoothstep(1.0 - 3.0 * aa, 1.0 - aa, ro);
        float bandMask = 1.0 - coreCover;
        // Through the band you see the core's light bent outward: blue, brighter low where it focuses.
        float3 bandC = mix(midBlue, iceBlue, 0.35 + 0.45 * smoothstep(-0.2, 1.0, po.y));
        float3 shellC = mix(mix(skyO, bandC, bandMask), skyO, saturate(fresO * 1.5));
        float shellA = saturate(bandMask * 0.58 + 0.45 * fresO + 0.35 * rimO);
        // The shell mirrors the room, and the room has one big softbox up and to the left. Its
        // reflection is looked up by where the reflected ray points, so it bends with the sphere,
        // thins as it nears the rim and fades toward the centre where glass reflects least.
        float phi = atan2(Ro.y, Ro.x);                     // around the view axis; -2.2 is up-left
        float theta = acos(clamp(Ro.z, -1.0, 1.0));        // away from the viewer: 2 asin(ro)
        float F = 0.04 + 0.96 * pow(1.0 - zo, 5.0);        // Schlick for glass
        float box = softbox(phi, theta, -2.2, 0.28, 0.32, float2(1.45, 2.05), float2(2.38, 2.6));
        // A dimmer bounce from the room catches the opposite rim.
        box += 0.35 * softbox(phi, theta, 0.95, 0.35, 0.5, float2(2.1, 2.4), float2(2.45, 2.66));
        float shellGlint = saturate(box * (10.0 * F + 0.35));

        // Premultiplied: core under the shell, reflections on top.
        float3 pm = col * coreA;
        float A = coreA;
        pm = shellC * shellA + pm * (1.0 - shellA);
        A = shellA + A * (1.0 - shellA);
        pm = mix(pm, float3(1.0), shellGlint);
        A = mix(A, 1.0, shellGlint);
        A = min(A, 0.98) * cover;
        pm = saturate(pm) * cover;
        return half4(half3(pm), half(A));
    }
    """
}
