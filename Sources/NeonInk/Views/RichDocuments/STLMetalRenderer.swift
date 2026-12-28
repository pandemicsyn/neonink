import CoreGraphics
import Foundation
import ImageIO
import Metal
import NeonInkCore
import simd
import UniformTypeIdentifiers

/// Failures surfaced by the shared STL Metal pipeline, thumbnail renderer and live view.
enum STLMetalError: Error, LocalizedError, Equatable, Sendable {
    case metalUnavailable
    case emptyMesh
    case invalidSize(width: Int, height: Int)
    case queueFull
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .metalUnavailable: return "Metal graphics hardware is not available on this Mac."
        case .emptyMesh: return "This STL mesh contains no triangles to render."
        case .invalidSize(let w, let h): return "Invalid STL render dimensions (\(w)×\(h))."
        case .queueFull: return "The STL thumbnail queue is full. Try again in a moment."
        case .failed(let detail): return detail
        }
    }
}

/// Background and studio-lighting contrast preset for STL rendering.
enum STLMetalAppearance: Equatable, Hashable, Sendable {
    case light
    case dark
    case custom(background: SIMD4<Float>, isDark: Bool)

    var isDark: Bool {
        switch self {
        case .light: return false
        case .dark: return true
        case .custom(_, let isDark): return isDark
        }
    }

    /// Straight (unpremultiplied) sRGB background RGBA clamped to `[0, 1]`.
    var backgroundRGBA: SIMD4<Float> {
        switch self {
        case .light: return SIMD4(0.955, 0.960, 0.970, 1.0)
        case .dark: return SIMD4(0.105, 0.115, 0.135, 1.0)
        case .custom(let bg, _):
            let clamp: (Float) -> Float = { $0.isFinite ? min(max($0, 0), 1) : 1 }
            return SIMD4(clamp(bg.x), clamp(bg.y), clamp(bg.z), clamp(bg.w))
        }
    }

    /// The render target encodes linear RGB to sRGB. Store premultiplied sRGB
    /// bytes so the same buffer can back both the Metal view and the PNG.
    var clearColor: MTLClearColor {
        let c = backgroundRGBA
        let alpha = Double(c.w)
        func linear(_ channel: Float) -> Double {
            let x = Double(channel) * alpha
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        return MTLClearColor(red: linear(c.x), green: linear(c.y), blue: linear(c.z), alpha: alpha)
    }
}

/// Spherical orbit camera and frustum framing math shared by STL thumbnails and `STLMetalView`.
struct STLMetalCamera: Equatable, Hashable, Sendable {
    static let defaultYaw: Float = 0.65
    static let defaultPitch: Float = 0.42
    static let defaultZoom: Float = 1.0
    static let minZoom: Float = 0.25
    static let maxZoom: Float = 16.0
    static let pitchLimit: Float = (.pi * 0.5) - 0.02
    static let `default` = STLMetalCamera()

    struct Framing: Equatable, Sendable {
        let modelCenter: SIMD3<Float>
        let modelScale: Float
        let cameraDistance: Float
        let viewMatrix: simd_float4x4
        let projectionMatrix: simd_float4x4
        var viewProjectionMatrix: simd_float4x4 { projectionMatrix * viewMatrix }
    }

    var yaw: Float { didSet { yaw = Self.wrapYaw(yaw) } }
    var pitch: Float { didSet { pitch = Self.clamp(pitch, -Self.pitchLimit, Self.pitchLimit, fallback: Self.defaultPitch) } }
    var zoom: Float { didSet { zoom = Self.clamp(zoom, Self.minZoom, Self.maxZoom, fallback: Self.defaultZoom) } }

    init(yaw: Float = defaultYaw, pitch: Float = defaultPitch, zoom: Float = defaultZoom) {
        self.yaw = Self.wrapYaw(yaw)
        self.pitch = Self.clamp(pitch, -Self.pitchLimit, Self.pitchLimit, fallback: Self.defaultPitch)
        self.zoom = Self.clamp(zoom, Self.minZoom, Self.maxZoom, fallback: Self.defaultZoom)
    }

    var descriptionForReader: String {
        let horizontal = Int((yaw * 180 / .pi).rounded())
        let vertical = Int((pitch * 180 / .pi).rounded())
        return "\(Int((zoom * 100).rounded()))% zoom, yaw \(horizontal)°, pitch \(vertical)°"
    }

    mutating func reset() { self = .default }

    mutating func orbit(deltaYaw: Float, deltaPitch: Float) {
        guard deltaYaw.isFinite, deltaPitch.isFinite else { return }
        yaw += deltaYaw
        pitch += deltaPitch
    }

    mutating func zoom(by factor: Float) {
        guard factor.isFinite, factor > 0 else { return }
        zoom *= factor
    }

    /// Fits the bounding sphere of `bounds` inside any square or nonsquare viewport using right-handed Metal NDC `[0, 1]`.
    /// Sphere-based framing keeps camera distance and pivot stable while orbiting and matches thumbnails to live views.
    func framing(for bounds: STLBounds, viewportSize: CGSize) -> Framing {
        let w = viewportSize.width.isFinite && viewportSize.width >= 1 ? Float(viewportSize.width) : 1
        let h = viewportSize.height.isFinite && viewportSize.height >= 1 ? Float(viewportSize.height) : 1
        let aspect = max(w / h, 1e-4)

        let dx = Double(bounds.max.x) - Double(bounds.min.x)
        let dy = Double(bounds.max.y) - Double(bounds.min.y)
        let dz = Double(bounds.max.z) - Double(bounds.min.z)
        let radius = Float((dx * dx + dy * dy + dz * dz).squareRoot() * 0.5)
        let rawCenter = bounds.center
        let center = (rawCenter.x.isFinite && rawCenter.y.isFinite && rawCenter.z.isFinite) ? rawCenter : .zero
        // Models are unitless. Even a sub-micron coordinate range must fill the thumbnail.
        let scale: Float = radius.isFinite && radius > 0 ? min(1 / radius, .greatestFiniteMagnitude) : 1

        let halfFovY: Float = (38.0 * .pi / 180.0) * 0.5
        let halfFovX = atan(tan(halfFovY) * aspect)
        let baseDist = max(1.0 / max(sin(halfFovY), 1e-4), 1.0 / max(sin(halfFovX), 1e-4)) * 1.12
        // Dolly in only as far as the bounding sphere. Beyond that, narrow the
        // field of view so zooming never takes the camera inside a solid.
        let dist = max(baseDist / zoom, 1.25)
        let opticalZoom = dist * zoom / baseDist

        let cosP = cos(pitch)
        let eye = SIMD3<Float>(dist * cosP * sin(yaw), dist * sin(pitch), dist * cosP * cos(yaw))
        let near = dist - 1.2
        let far = dist + 1.2

        let f = simd_normalize(-eye)
        let r = simd_normalize(simd_cross(f, SIMD3<Float>(0, 1, 0)))
        let u = simd_cross(r, f)
        let view = simd_float4x4(
            SIMD4(r.x, u.x, -f.x, 0), SIMD4(r.y, u.y, -f.y, 0),
            SIMD4(r.z, u.z, -f.z, 0), SIMD4(-simd_dot(r, eye), -simd_dot(u, eye), simd_dot(f, eye), 1)
        )
        let ys = opticalZoom / tan(halfFovY)
        let zRange = far - near
        let proj = simd_float4x4(
            SIMD4(ys / aspect, 0, 0, 0), SIMD4(0, ys, 0, 0),
            SIMD4(0, 0, -far / zRange, -1), SIMD4(0, 0, -(far * near) / zRange, 0)
        )
        return Framing(modelCenter: center, modelScale: scale, cameraDistance: dist, viewMatrix: view, projectionMatrix: proj)
    }

    private static func wrapYaw(_ v: Float) -> Float {
        guard v.isFinite else { return defaultYaw }
        var w = v.truncatingRemainder(dividingBy: .pi * 2)
        if w > .pi { w -= .pi * 2 } else if w < -.pi { w += .pi * 2 }
        return w
    }

    private static func clamp(_ v: Float, _ lo: Float, _ hi: Float, fallback: Float) -> Float {
        v.isFinite ? min(max(v, lo), hi) : fallback
    }
}

struct STLMetalUniforms {
    var viewProjection: simd_float4x4
    var view: simd_float4x4
    var centerScale: SIMD4<Float>
    var shadingParams: SIMD4<Float>
}

/// Shared immutable Metal pipeline reused by both offscreen thumbnails and `STLMetalView`.
struct STLMetalPipeline: Sendable {
    /// Keep lighting and MSAA resolve linear. Metal encodes sRGB on output.
    static let colorPixelFormat: MTLPixelFormat = .bgra8Unorm_srgb
    static let depthPixelFormat: MTLPixelFormat = .depth32Float
    private static let sharedResult: Result<STLMetalPipeline, STLMetalError> = Result {
        try make(device: MTLCreateSystemDefaultDevice())
    }.mapError { ($0 as? STLMetalError) ?? .failed($0.localizedDescription) }

    let device: any MTLDevice
    /// Command queue for interactive rendering; offscreen thumbnail renderers create their own queue to avoid contention.
    let commandQueue: any MTLCommandQueue
    let renderPipelineState: any MTLRenderPipelineState
    let depthStencilState: any MTLDepthStencilState
    let sampleCount: Int

    static func shared() throws -> STLMetalPipeline { try sharedResult.get() }

    static func make(device: (any MTLDevice)?) throws -> STLMetalPipeline {
        guard let device else { throw STLMetalError.metalUnavailable }
        guard let queue = device.makeCommandQueue() else { throw STLMetalError.failed("Could not create Metal command queue.") }
        let library: any MTLLibrary
        do { library = try device.makeLibrary(source: shaderSource, options: nil) } catch {
            throw STLMetalError.failed("Shader compilation failed: \(error.localizedDescription)")
        }
        guard let vert = library.makeFunction(name: "stlVertexMain"),
              let frag = library.makeFunction(name: "stlFragmentMain") else {
            throw STLMetalError.failed("Missing STL shader entry points.")
        }

        let sampleCount = device.supportsTextureSampleCount(4) ? 4 : 1
        let vd = MTLVertexDescriptor()
        vd.attributes[0].format = .float3
        vd.attributes[0].offset = STLVertex.positionByteOffset
        vd.attributes[0].bufferIndex = 0
        vd.attributes[1].format = .float3
        vd.attributes[1].offset = STLVertex.normalByteOffset
        vd.attributes[1].bufferIndex = 0
        vd.layouts[0].stride = STLVertex.byteStride

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vert
        desc.fragmentFunction = frag
        desc.vertexDescriptor = vd
        desc.colorAttachments[0].pixelFormat = colorPixelFormat
        desc.depthAttachmentPixelFormat = depthPixelFormat
        desc.rasterSampleCount = sampleCount

        let pso: any MTLRenderPipelineState
        do { pso = try device.makeRenderPipelineState(descriptor: desc) } catch {
            throw STLMetalError.failed("Render pipeline creation failed: \(error.localizedDescription)")
        }
        let depthDesc = MTLDepthStencilDescriptor()
        depthDesc.depthCompareFunction = .less
        depthDesc.isDepthWriteEnabled = true
        guard let depth = device.makeDepthStencilState(descriptor: depthDesc) else {
            throw STLMetalError.failed("Depth stencil state creation failed.")
        }
        return STLMetalPipeline(device: device, commandQueue: queue, renderPipelineState: pso, depthStencilState: depth, sampleCount: sampleCount)
    }

    func makeVertexBuffer(for mesh: STLMesh) throws -> (buffer: any MTLBuffer, vertexCount: Int) {
        let count = (mesh.vertices.count / 3) * 3
        guard count >= 3 else { throw STLMetalError.emptyMesh }
        let byteLength = count * STLVertex.byteStride
        guard byteLength <= device.maxBufferLength else {
            throw STLMetalError.failed("Mesh exceeds Metal buffer limit (\(byteLength) bytes).")
        }
        precondition(MemoryLayout<STLVertex>.stride == STLVertex.byteStride)
        guard let buffer = mesh.vertices.withUnsafeBytes({ raw -> (any MTLBuffer)? in
            guard let base = raw.baseAddress, raw.count >= byteLength else { return nil }
            return device.makeBuffer(bytes: base, length: byteLength, options: .storageModeShared)
        }) else { throw STLMetalError.failed("Could not allocate Metal vertex buffer.") }
        return (buffer, count)
    }

    func encodeDraw(
        encoder: any MTLRenderCommandEncoder, vertexBuffer: any MTLBuffer, vertexCount: Int,
        bounds: STLBounds, viewportSize: CGSize, camera: STLMetalCamera, appearance: STLMetalAppearance
    ) {
        let f = camera.framing(for: bounds, viewportSize: viewportSize)
        var u = STLMetalUniforms(
            viewProjection: f.viewProjectionMatrix, view: f.viewMatrix,
            centerScale: SIMD4(f.modelCenter.x, f.modelCenter.y, f.modelCenter.z, f.modelScale),
            shadingParams: SIMD4(appearance.isDark ? 1.0 : 0.0, 0, 0, 0)
        )
        encoder.setRenderPipelineState(renderPipelineState)
        encoder.setDepthStencilState(depthStencilState)
        encoder.setCullMode(.none)
        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: max(Double(viewportSize.width), 1), height: max(Double(viewportSize.height), 1), znear: 0, zfar: 1))
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&u, length: MemoryLayout<STLMetalUniforms>.stride, index: 1)
        encoder.setFragmentBytes(&u, length: MemoryLayout<STLMetalUniforms>.stride, index: 1)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount)
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct VertexIn { float3 position [[attribute(0)]]; float3 normal [[attribute(1)]]; };
    struct STLUniforms { float4x4 viewProjection; float4x4 view; float4 centerScale; float4 shadingParams; };
    struct VertexOut { float4 clipPos [[position]]; float3 viewPos; float3 viewNormal; };
    vertex VertexOut stlVertexMain(VertexIn in [[stage_in]], constant STLUniforms &u [[buffer(1)]]) {
        float4 p = float4((in.position - u.centerScale.xyz) * u.centerScale.w, 1.0f);
        float3x3 rot = float3x3(u.view[0].xyz, u.view[1].xyz, u.view[2].xyz);
        VertexOut out;
        out.clipPos = u.viewProjection * p;
        out.viewPos = (u.view * p).xyz;
        out.viewNormal = rot * in.normal;
        return out;
    }
    fragment float4 stlFragmentMain(VertexOut in [[stage_in]], constant STLUniforms &u [[buffer(1)]]) {
        float vSq = dot(in.viewPos, in.viewPos);
        float3 v = vSq > 1e-12f ? (-in.viewPos * rsqrt(vSq)) : float3(0, 0, 1);
        float3 geo = cross(dfdx(in.viewPos), dfdy(in.viewPos));
        float nSq = dot(in.viewNormal, in.viewNormal);
        float3 n = nSq > 1e-8f ? (in.viewNormal * rsqrt(nSq)) : geo;
        float nl = dot(n, n);
        n = nl > 1e-12f ? (n * rsqrt(nl)) : float3(0, 0, 1);
        if (dot(n, v) < 0.0f) { n = -n; }
        bool dark = u.shadingParams.x > 0.5f;
        float3 albedo = dark ? float3(0.381f, 0.462f, 0.584f) : float3(0.188f, 0.254f, 0.367f);
        float3 keyDir = normalize(float3(-0.46f, 0.70f, 0.55f));
        float3 fillDir = normalize(float3(0.72f, -0.22f, 0.66f));
        float3 keyCol = float3(1.00f, 0.985f, 0.96f);
        float3 amb = mix(dark ? float3(0.14f, 0.16f, 0.20f) : float3(0.11f, 0.13f, 0.16f),
                         dark ? float3(0.28f, 0.31f, 0.36f) : float3(0.24f, 0.27f, 0.31f), clamp(n.y * 0.5f + 0.5f, 0.0f, 1.0f));
        float3 diff = amb + keyCol * (max(dot(n, keyDir), 0.0f) * 0.78f)
            + float3(0.84f, 0.90f, 1.00f) * (max(dot(n, fillDir), 0.0f) * 0.28f);
        float ndoth = max(dot(n, normalize(keyDir + v)), 0.0f);
        float spec = ndoth > 0.0f ? pow(ndoth, dark ? 40.0f : 36.0f) * (dark ? 0.24f : 0.20f) : 0.0f;
        float graz = max(1.0f - clamp(dot(n, v), 0.0f, 1.0f), 0.0f);
        float3 rim = (dark ? float3(0.58f, 0.72f, 0.92f) : float3(0.24f, 0.30f, 0.40f)) * (graz > 0.0f ? pow(graz, 2.6f) * (dark ? 0.38f : 0.16f) : 0.0f);
        float3 color = albedo * diff + keyCol * spec + rim;
        return float4(color / (float3(1.0f) + color * 0.18f), 1.0f);
    }
    """
}

/// Background offscreen thumbnail renderer reusing the shared pipeline on a dedicated command queue.
/// Render targets are reused across back-to-back queued renders of the same size and released once idle.
actor STLMetalOffscreenRenderer {
    static let maxPixelSize = 2048
    static let defaultMaxQueuedRenders = 16
    /// Pending tasks retain their meshes. Budget the equivalent of a single maximum-size mesh.
    static let defaultMaxQueuedBytes = STLMeshLimits.defaultMaxTriangleCount * 3 * STLVertex.byteStride

    private struct Targets {
        let width: Int, height: Int, sampleCount: Int, bytesPerRow: Int, deviceRegistryID: UInt64
        let msaaColor: (any MTLTexture)?, resolveColor: any MTLTexture, depth: any MTLTexture, readback: any MTLBuffer
    }

    private struct ReadbackImage: Sendable {
        let bgra: Data
        let width: Int
        let height: Int
        let bytesPerRow: Int
    }

    private struct Waiter {
        let id: UInt64
        let vertexBytes: Int
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let pipelineProvider: @Sendable () throws -> STLMetalPipeline
    private let maxQueuedRenders: Int
    private let maxQueuedBytes: Int
    private let beforeRender: (@Sendable () async throws -> Void)?
    private var commandQueue: (any MTLCommandQueue)?
    private var commandQueueDeviceID: UInt64?
    private var targets: Targets?
    private var busy = false
    private var nextWaiterID: UInt64 = 0
    private var waiters: [Waiter] = []

    var hasRetainedTargets: Bool { targets != nil }
    var queuedRenderCount: Int { waiters.count }

    init(
        pipelineProvider: @escaping @Sendable () throws -> STLMetalPipeline = { try STLMetalPipeline.shared() },
        maxQueuedRenders: Int = defaultMaxQueuedRenders,
        maxQueuedBytes: Int = defaultMaxQueuedBytes,
        beforeRender: (@Sendable () async throws -> Void)? = nil
    ) {
        self.pipelineProvider = pipelineProvider
        self.maxQueuedRenders = max(0, maxQueuedRenders)
        self.maxQueuedBytes = max(0, maxQueuedBytes)
        self.beforeRender = beforeRender
    }

    func usesDistinctCommandQueue(from pipeline: STLMetalPipeline) -> Bool {
        guard let queue = commandQueue else { return false }
        return ObjectIdentifier(queue as AnyObject) != ObjectIdentifier(pipeline.commandQueue as AnyObject)
    }

    func renderPNG(mesh: STLMesh, width: Int, height: Int, appearance: STLMetalAppearance, camera: STLMetalCamera) async throws -> Data {
        guard width > 0, height > 0, width <= Self.maxPixelSize, height <= Self.maxPixelSize else {
            throw STLMetalError.invalidSize(width: width, height: height)
        }
        try Task.checkCancellation()
        let frame = try await renderRawBGRA(
            mesh: mesh,
            width: width,
            height: height,
            appearance: appearance,
            camera: camera
        )
        try Task.checkCancellation()
        return try await Self.encodePNG(frame)
    }

    private func renderRawBGRA(
        mesh: STLMesh,
        width: Int,
        height: Int,
        appearance: STLMetalAppearance,
        camera: STLMetalCamera
    ) async throws -> ReadbackImage {
        // The actor can re-enter while awaiting the GPU. Acquire the shared
        // targets before uploading, so queued thumbnails hold no GPU buffers.
        try await acquireRenderSlot(vertexBytes: mesh.vertexBufferByteCount)
        defer { releaseRenderSlot() }

        try Task.checkCancellation()
        if let beforeRender {
            try await beforeRender()
            try Task.checkCancellation()
        }

        let pipeline = try pipelineProvider()
        let queue = try ensureCommandQueue(for: pipeline.device)
        let uploaded = try pipeline.makeVertexBuffer(for: mesh)
        let rt = try ensureTargets(width: width, height: height, pipeline: pipeline)
        guard let cmd = queue.makeCommandBuffer() else {
            throw STLMetalError.failed("Could not create Metal command buffer.")
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = appearance.clearColor
        pass.colorAttachments[0].texture = rt.msaaColor ?? rt.resolveColor
        pass.colorAttachments[0].resolveTexture = rt.msaaColor != nil ? rt.resolveColor : nil
        pass.colorAttachments[0].storeAction = rt.msaaColor != nil ? .multisampleResolve : .store
        pass.depthAttachment.texture = rt.depth
        pass.depthAttachment.loadAction = .clear
        pass.depthAttachment.storeAction = .dontCare
        pass.depthAttachment.clearDepth = 1.0

        guard let enc = cmd.makeRenderCommandEncoder(descriptor: pass) else {
            throw STLMetalError.failed("Could not create Metal render encoder.")
        }
        pipeline.encodeDraw(
            encoder: enc,
            vertexBuffer: uploaded.buffer,
            vertexCount: uploaded.vertexCount,
            bounds: mesh.bounds,
            viewportSize: CGSize(width: width, height: height),
            camera: camera,
            appearance: appearance
        )
        enc.endEncoding()

        guard let blit = cmd.makeBlitCommandEncoder() else {
            throw STLMetalError.failed("Could not create Metal blit encoder.")
        }
        blit.copy(
            from: rt.resolveColor, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
            sourceSize: MTLSize(width: width, height: height, depth: 1),
            to: rt.readback, destinationOffset: 0, destinationBytesPerRow: rt.bytesPerRow,
            destinationBytesPerImage: rt.bytesPerRow * height
        )
        blit.endEncoding()

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            cmd.addCompletedHandler { done in
                if let err = done.error { cont.resume(throwing: STLMetalError.failed(err.localizedDescription)) }
                else if done.status == .error { cont.resume(throwing: STLMetalError.failed("Metal command execution failed.")) }
                else { cont.resume() }
            }
            cmd.commit()
        }
        try Task.checkCancellation()
        return ReadbackImage(
            bgra: Data(bytes: rt.readback.contents(), count: rt.bytesPerRow * height),
            width: width,
            height: height,
            bytesPerRow: rt.bytesPerRow
        )
    }

    private func acquireRenderSlot(vertexBytes: Int) async throws {
        try Task.checkCancellation()
        if !busy {
            busy = true
            return
        }
        guard waiters.count < maxQueuedRenders,
              vertexBytes <= maxQueuedBytes - waiters.reduce(0, { $0 + $1.vertexBytes }) else {
            throw STLMetalError.queueFull
        }
        nextWaiterID &+= 1
        let id = nextWaiterID
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append(Waiter(id: id, vertexBytes: vertexBytes, continuation: continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: id) }
        }
    }

    private func cancelWaiter(id: UInt64) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseRenderSlot() {
        if waiters.isEmpty {
            busy = false
            targets = nil
        } else {
            waiters.removeFirst().continuation.resume()
        }
    }

    private func ensureCommandQueue(for device: any MTLDevice) throws -> any MTLCommandQueue {
        if let queue = commandQueue, commandQueueDeviceID == device.registryID {
            return queue
        }
        guard let queue = device.makeCommandQueue() else {
            throw STLMetalError.failed("Could not create offscreen Metal command queue.")
        }
        commandQueue = queue
        commandQueueDeviceID = device.registryID
        return queue
    }

    private func ensureTargets(width: Int, height: Int, pipeline: STLMetalPipeline) throws -> Targets {
        let deviceID = pipeline.device.registryID
        if let t = targets,
           t.width == width,
           t.height == height,
           t.sampleCount == pipeline.sampleCount,
           t.deviceRegistryID == deviceID {
            return t
        }
        // Release previous targets before allocating a different size to avoid doubling peak memory.
        targets = nil
        let supportsMemoryless = pipeline.device.supportsFamily(.apple1)
        func makeTex(_ fmt: MTLPixelFormat, samples: Int, memoryless: Bool) -> (any MTLTexture)? {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: fmt, width: width, height: height, mipmapped: false)
            d.textureType = samples > 1 ? .type2DMultisample : .type2D
            d.sampleCount = samples
            d.usage = [.renderTarget]
            d.storageMode = memoryless ? .memoryless : .private
            return pipeline.device.makeTexture(descriptor: d)
        }
        let bpr = ((width * 4 + 255) / 256) * 256
        let msaa = pipeline.sampleCount > 1
            ? makeTex(STLMetalPipeline.colorPixelFormat, samples: pipeline.sampleCount, memoryless: supportsMemoryless)
            : nil
        guard pipeline.sampleCount == 1 || msaa != nil,
              let resolve = makeTex(STLMetalPipeline.colorPixelFormat, samples: 1, memoryless: false),
              let depth = makeTex(STLMetalPipeline.depthPixelFormat, samples: pipeline.sampleCount, memoryless: supportsMemoryless),
              let readback = pipeline.device.makeBuffer(length: bpr * height, options: .storageModeShared) else {
            throw STLMetalError.failed("Could not allocate offscreen Metal render targets.")
        }
        let next = Targets(
            width: width,
            height: height,
            sampleCount: pipeline.sampleCount,
            bytesPerRow: bpr,
            deviceRegistryID: deviceID,
            msaaColor: msaa,
            resolveColor: resolve,
            depth: depth,
            readback: readback
        )
        targets = next
        return next
    }

    @concurrent
    private static func encodePNG(_ frame: ReadbackImage) async throws -> Data {
        try Task.checkCancellation()
        return try encodePNGSync(bgra: frame.bgra, width: frame.width, height: frame.height, bytesPerRow: frame.bytesPerRow)
    }

    private static func encodePNGSync(bgra: Data, width: Int, height: Int, bytesPerRow: Int) throws -> Data {
        let info = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: bgra as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow, space: cs, bitmapInfo: info, provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw STLMetalError.failed("Could not build CGImage from Metal pixels.")
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.png.identifier as CFString, 1, nil) else {
            throw STLMetalError.failed("Could not create PNG destination.")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw STLMetalError.failed("Could not encode PNG data.") }
        return out as Data
    }
}

/// Background offscreen STL thumbnail generator returning PNG `Data`.
enum STLMetalThumbnail {
    static let previewSize = CGSize(width: 1600, height: 1000)
    static let previewCamera = STLMetalCamera.default
    static let defaultPixelSize = 512
    static let maxPixelSize = STLMetalOffscreenRenderer.maxPixelSize
    private static let sharedRenderer = STLMetalOffscreenRenderer()

    /// Renders an STL mesh to PNG data. Callers must pass rounded pixel dimensions within `1...maxPixelSize`.
    static func render(
        mesh: STLMesh,
        pixelSize: CGSize = CGSize(width: defaultPixelSize, height: defaultPixelSize),
        appearance: STLMetalAppearance = .light,
        camera: STLMetalCamera = .default
    ) async throws -> Data {
        guard let width = Int(exactly: pixelSize.width.rounded()),
              let height = Int(exactly: pixelSize.height.rounded()) else {
            throw STLMetalError.invalidSize(
                width: diagnosticDimension(pixelSize.width),
                height: diagnosticDimension(pixelSize.height)
            )
        }
        return try await sharedRenderer.renderPNG(
            mesh: mesh,
            width: width,
            height: height,
            appearance: appearance,
            camera: camera
        )
    }

    private static func diagnosticDimension(_ value: CGFloat) -> Int {
        if value.isNaN { return 0 }
        let rounded = value.rounded()
        if let exact = Int(exactly: rounded) { return exact }
        return value > 0 ? Int.max : Int.min
    }
}
