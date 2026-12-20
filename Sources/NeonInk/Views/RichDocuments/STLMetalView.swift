import AppKit
import Metal
import MetalKit
import NeonInkCore
import SwiftUI

private extension STLMetalPipeline {
    @concurrent
    func makeVertexBufferAsync(for mesh: STLMesh) async throws -> sending (any MTLBuffer) {
        try Task.checkCancellation()
        return try makeVertexBuffer(for: mesh).buffer
    }
}

/// Interactive on-demand Metal 3D view for STL meshes with mouse orbit, scroll/pinch zoom,
/// keyboard controls and reset support.
struct STLMetalView: View {
    private let mesh: STLMesh
    private let appearance: STLMetalAppearance
    private let externalCamera: Binding<STLMetalCamera>?
    private let pipelineProvider: @Sendable () -> Result<STLMetalPipeline, STLMetalError>
    private let onFailure: ((STLMetalError) -> Void)?

    @State private var internalCamera: STLMetalCamera = .default
    @State private var runtimeError: STLMetalError?
    @State private var pipeline: Result<STLMetalPipeline, STLMetalError>?

    @concurrent
    private static func prepare(_ provider: @Sendable () -> Result<STLMetalPipeline, STLMetalError>) async -> Result<STLMetalPipeline, STLMetalError> {
        provider()
    }

    init(
        mesh: STLMesh,
        appearance: STLMetalAppearance = .light,
        camera: Binding<STLMetalCamera>? = nil,
        onFailure: ((STLMetalError) -> Void)? = nil
    ) {
        self.init(
            mesh: mesh, appearance: appearance, camera: camera,
            pipelineProvider: { Result { try STLMetalPipeline.shared() }.mapError { ($0 as? STLMetalError) ?? .failed($0.localizedDescription) } },
            onFailure: onFailure
        )
    }

    init(
        mesh: STLMesh, appearance: STLMetalAppearance = .light, camera: Binding<STLMetalCamera>? = nil,
        pipelineProvider: @escaping @Sendable () -> Result<STLMetalPipeline, STLMetalError>,
        onFailure: ((STLMetalError) -> Void)? = nil
    ) {
        self.mesh = mesh
        self.appearance = appearance
        self.externalCamera = camera
        self.pipelineProvider = pipelineProvider
        self.onFailure = onFailure
    }

    var body: some View {
        switch pipeline {
        case nil:
            ProgressView("Preparing 3D view…")
                .task { pipeline = await Self.prepare(pipelineProvider) }
        case .failure(let error):
            failureView(error).onAppear { onFailure?(error) }
        case .success(let pipeline):
            ZStack {
                STLMetalRepresentable(
                    pipeline: pipeline, mesh: mesh, appearance: appearance,
                    camera: externalCamera ?? $internalCamera,
                    onError: { err in
                        Task { @MainActor in
                            guard runtimeError != err else { return }
                            runtimeError = err
                            if let err { onFailure?(err) }
                        }
                    }
                )
                .opacity(runtimeError == nil ? 1 : 0)
                if let runtimeError { failureView(runtimeError) }
            }
        }
    }

    private func failureView(_ error: STLMetalError) -> some View {
        let bg = appearance.backgroundRGBA
        let fg: Color = appearance.isDark ? .white : .black
        return VStack(spacing: 8) {
            Image(systemName: "cube.transparent").font(.system(size: 28)).foregroundStyle(fg.opacity(0.55)).accessibilityHidden(true)
            Text("3D Preview Unavailable").font(.headline).foregroundStyle(fg.opacity(0.9))
            Text(error.localizedDescription).font(.caption).foregroundStyle(fg.opacity(0.65)).multilineTextAlignment(.center).frame(maxWidth: 320)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z), opacity: Double(bg.w)))
    }
}

private struct STLMetalRepresentable: NSViewRepresentable {
    let pipeline: STLMetalPipeline
    let mesh: STLMesh
    let appearance: STLMetalAppearance
    @Binding var camera: STLMetalCamera
    let onError: (STLMetalError?) -> Void

    func makeNSView(context: Context) -> STLMetalCanvasView {
        let view = STLMetalCanvasView(frame: .zero, pipeline: pipeline, appearance: appearance, camera: camera)
        sync(view)
        return view
    }

    func updateNSView(_ view: STLMetalCanvasView, context: Context) { sync(view) }
    static func dismantleNSView(_ view: STLMetalCanvasView, coordinator: ()) { view.releaseResources() }

    private func sync(_ view: STLMetalCanvasView) {
        view.onCameraChange = { updated in if camera != updated { camera = updated } }
        view.onError = onError
        view.updateAppearance(appearance)
        view.updateCamera(camera)
        view.updateMesh(mesh)
    }
}

/// On-demand `MTKView` reusing one uploaded vertex buffer and the shared `STLMetalPipeline`.
@MainActor
final class STLMetalCanvasView: MTKView, MTKViewDelegate {
    private static let asyncUploadVertexThreshold = 100_000

    let pipeline: STLMetalPipeline
    private(set) var renderAppearance: STLMetalAppearance
    private(set) var camera: STLMetalCamera
    private(set) var vertexBuffer: (any MTLBuffer)?
    private(set) var uploadedVertexCount = 0
    var onCameraChange: ((STLMetalCamera) -> Void)?
    var onError: ((STLMetalError?) -> Void)?

    private var currentMesh: STLMesh?
    private var uploadGeneration = 0
    private var uploadTask: Task<Void, Never>?
    private var lastDragPoint: CGPoint?

    init(frame: CGRect, pipeline: STLMetalPipeline, appearance: STLMetalAppearance = .light, camera: STLMetalCamera = .default) {
        self.pipeline = pipeline
        self.renderAppearance = appearance
        self.camera = camera
        super.init(frame: frame, device: pipeline.device)
        colorPixelFormat = STLMetalPipeline.colorPixelFormat
        depthStencilPixelFormat = STLMetalPipeline.depthPixelFormat
        sampleCount = pipeline.sampleCount
        clearColor = renderAppearance.clearColor
        clearDepth = 1.0
        isPaused = true
        enableSetNeedsDisplay = true
        autoResizeDrawable = true
        framebufferOnly = true
        delegate = self
        setAccessibilityRole(.image)
        setAccessibilityLabel("3D STL model viewer")
        setAccessibilityHelp("Drag to orbit, scroll or pinch to zoom, arrow keys to rotate, plus or minus to zoom, R or 0 to reset.")
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); syncBackingScale() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); syncBackingScale() }

    func updateAppearance(_ next: STLMetalAppearance) {
        guard next != renderAppearance else { return }
        renderAppearance = next
        clearColor = next.clearColor
        needsDisplay = true
    }

    func updateCamera(_ next: STLMetalCamera) {
        guard next != camera else { return }
        camera = next
        needsDisplay = true
    }

    func updateMesh(_ mesh: STLMesh) {
        if let existing = currentMesh, Self.sameVertexStorage(existing, mesh) { return }
        currentMesh = mesh
        uploadTask?.cancel()
        uploadTask = nil
        uploadGeneration += 1
        let gen = uploadGeneration
        let count = (mesh.vertices.count / 3) * 3
        guard count >= 3 else { setUploadState(buffer: nil, count: 0, error: .emptyMesh); return }

        if count <= Self.asyncUploadVertexThreshold {
            do {
                let uploaded = try pipeline.makeVertexBuffer(for: mesh)
                setUploadState(buffer: uploaded.buffer, count: uploaded.vertexCount, error: nil)
            } catch {
                setUploadState(buffer: nil, count: 0, error: (error as? STLMetalError) ?? .failed(error.localizedDescription))
            }
            return
        }
        // Never draw the previous file's buffer against the new mesh bounds.
        setUploadState(buffer: nil, count: 0, error: nil)
        let targetPipeline = pipeline
        uploadTask = Task { @MainActor [weak self] in
            do {
                let buffer = try await targetPipeline.makeVertexBufferAsync(for: mesh)
                guard let self, self.uploadGeneration == gen, !Task.isCancelled else { return }
                self.setUploadState(buffer: buffer, count: count, error: nil)
            } catch is CancellationError { return } catch {
                guard let self, self.uploadGeneration == gen else { return }
                self.setUploadState(buffer: nil, count: 0, error: (error as? STLMetalError) ?? .failed(error.localizedDescription))
            }
        }
    }

    func releaseResources() {
        uploadGeneration += 1
        uploadTask?.cancel()
        uploadTask = nil
        vertexBuffer = nil
        uploadedVertexCount = 0
        currentMesh = nil
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 { lastDragPoint = nil; mutateCamera { $0.reset() } }
        else { lastDragPoint = convert(event.locationInWindow, from: nil) }
    }

    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        defer { lastDragPoint = point }
        guard let prev = lastDragPoint, point != prev else { return }
        let radPerPt = Float((Double.pi * 1.4) / Double(max(min(bounds.width, bounds.height), 120.0)))
        mutateCamera { $0.orbit(deltaYaw: -Float(point.x - prev.x) * radPerPt, deltaPitch: -Float(point.y - prev.y) * radPerPt) }
    }

    override func mouseUp(with event: NSEvent) { lastDragPoint = nil }

    override func scrollWheel(with event: NSEvent) {
        guard event.scrollingDeltaY != 0 else { return }
        let delta = max(min(Double(event.scrollingDeltaY) * (event.hasPreciseScrollingDeltas ? 0.008 : 0.08), 2.0), -2.0)
        mutateCamera { $0.zoom(by: Float(exp(delta))) }
    }

    override func magnify(with event: NSEvent) {
        guard event.magnification != 0 else { return }
        mutateCamera { $0.zoom(by: Float(exp(max(min(Double(event.magnification), 2.0), -2.0)))) }
    }

    override func keyDown(with event: NSEvent) {
        if !handleKeyAction(specialKey: event.specialKey, characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags) {
            super.keyDown(with: event)
        }
    }

    @discardableResult
    func handleKeyAction(specialKey: NSEvent.SpecialKey?, characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard modifiers.intersection([.command, .control, .option]).isEmpty else { return false }
        let step: Float = modifiers.contains(.shift) ? (.pi / 72.0) : (.pi / 18.0)
        switch specialKey {
        case .leftArrow?: mutateCamera { $0.orbit(deltaYaw: step, deltaPitch: 0) }; return true
        case .rightArrow?: mutateCamera { $0.orbit(deltaYaw: -step, deltaPitch: 0) }; return true
        case .upArrow?: mutateCamera { $0.orbit(deltaYaw: 0, deltaPitch: -step) }; return true
        case .downArrow?: mutateCamera { $0.orbit(deltaYaw: 0, deltaPitch: step) }; return true
        default: break
        }
        switch characters?.lowercased() {
        case "+", "=": mutateCamera { $0.zoom(by: 1.18) }; return true
        case "-", "_": mutateCamera { $0.zoom(by: 1.0 / 1.18) }; return true
        case "0", "r": mutateCamera { $0.reset() }; return true
        default: return false
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { needsDisplay = true }

    func draw(in view: MTKView) {
        guard drawableSize.width >= 1, drawableSize.height >= 1,
              let pass = view.currentRenderPassDescriptor, let drawable = view.currentDrawable,
              let cmd = pipeline.commandQueue.makeCommandBuffer() else { return }
        pass.colorAttachments[0].clearColor = renderAppearance.clearColor
        pass.depthAttachment.clearDepth = 1.0
        guard let encoder = cmd.makeRenderCommandEncoder(descriptor: pass) else { return }
        if let vertexBuffer, uploadedVertexCount >= 3, let bounds = currentMesh?.bounds {
            pipeline.encodeDraw(encoder: encoder, vertexBuffer: vertexBuffer, vertexCount: uploadedVertexCount, bounds: bounds, viewportSize: drawableSize, camera: camera, appearance: renderAppearance)
        }
        encoder.endEncoding()
        cmd.present(drawable)
        cmd.commit()
    }

    private func setUploadState(buffer: (any MTLBuffer)?, count: Int, error: STLMetalError?) {
        vertexBuffer = buffer
        uploadedVertexCount = count
        onError?(error)
        needsDisplay = true
    }

    private func mutateCamera(_ body: (inout STLMetalCamera) -> Void) {
        var next = camera
        body(&next)
        guard next != camera else { return }
        camera = next
        needsDisplay = true
        onCameraChange?(next)
    }

    private func syncBackingScale() {
        layer?.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        needsDisplay = true
    }

    private static func sameVertexStorage(_ lhs: STLMesh, _ rhs: STLMesh) -> Bool {
        guard lhs.vertices.count == rhs.vertices.count, lhs.bounds == rhs.bounds else { return false }
        if lhs.vertices.isEmpty { return true }
        return lhs.vertices.withUnsafeBufferPointer { left in
            rhs.vertices.withUnsafeBufferPointer { right in
                left.baseAddress == right.baseAddress
            }
        }
    }
}
