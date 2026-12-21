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
    @State private var uploadState: STLMetalCanvasView.UploadState = .ready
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
                .foregroundStyle(foregroundColor.opacity(0.8))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(backgroundColor)
                .environment(\.colorScheme, appearance.isDark ? .dark : .light)
                .task { pipeline = await Self.prepare(pipelineProvider) }
        case .failure(let error):
            failureView(error).onAppear { onFailure?(error) }
        case .success(let pipeline):
            ZStack {
                STLMetalRepresentable(
                    pipeline: pipeline, mesh: mesh, appearance: appearance,
                    camera: externalCamera ?? $internalCamera,
                    onUploadStateChange: { next in
                        Task { @MainActor in
                            guard uploadState != next else { return }
                            uploadState = next
                            if case .failed(let err) = next { onFailure?(err) }
                        }
                    }
                )
                .opacity(uploadError == nil ? 1 : 0)
                if uploadState == .uploading {
                    ProgressView("Loading 3D model…")
                        .foregroundStyle(foregroundColor.opacity(0.8))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .environment(\.colorScheme, appearance.isDark ? .dark : .light)
                        .allowsHitTesting(false)
                } else if let uploadError {
                    failureView(uploadError)
                }
            }
        }
    }

    private var uploadError: STLMetalError? {
        if case .failed(let error) = uploadState { return error }
        return nil
    }

    private var backgroundColor: Color {
        let bg = appearance.backgroundRGBA
        return Color(.sRGB, red: Double(bg.x), green: Double(bg.y), blue: Double(bg.z), opacity: Double(bg.w))
    }

    private var foregroundColor: Color {
        appearance.isDark ? .white : .black
    }

    private func failureView(_ error: STLMetalError) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "cube.transparent").font(.system(size: 28)).foregroundStyle(foregroundColor.opacity(0.55)).accessibilityHidden(true)
            Text("3D Preview Unavailable").font(.headline).foregroundStyle(foregroundColor.opacity(0.9))
            Text(error.localizedDescription).font(.caption).foregroundStyle(foregroundColor.opacity(0.65)).multilineTextAlignment(.center).frame(maxWidth: 320)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(backgroundColor)
    }
}

private struct STLMetalRepresentable: NSViewRepresentable {
    let pipeline: STLMetalPipeline
    let mesh: STLMesh
    let appearance: STLMetalAppearance
    @Binding var camera: STLMetalCamera
    let onUploadStateChange: (STLMetalCanvasView.UploadState) -> Void

    func makeNSView(context: Context) -> STLMetalCanvasView {
        let view = STLMetalCanvasView(frame: .zero, pipeline: pipeline, appearance: appearance, camera: camera)
        sync(view)
        // Focus the mounted camera once so the first arrow press rotates the model.
        DispatchQueue.main.async { [weak view] in
            guard let view, let window = view.window else { return }
            window.makeFirstResponder(view)
        }
        return view
    }

    func updateNSView(_ view: STLMetalCanvasView, context: Context) { sync(view) }
    static func dismantleNSView(_ view: STLMetalCanvasView, coordinator: ()) { view.releaseResources() }

    private func sync(_ view: STLMetalCanvasView) {
        view.onCameraChange = { updated in if camera != updated { camera = updated } }
        view.onUploadStateChange = onUploadStateChange
        view.updateAppearance(appearance)
        view.updateCamera(camera)
        view.updateMesh(mesh)
    }
}

/// On-demand `MTKView` reusing one uploaded vertex buffer and the shared `STLMetalPipeline`.
@MainActor
final class STLMetalCanvasView: MTKView, MTKViewDelegate {
    enum UploadState: Equatable, Sendable {
        case ready
        case uploading
        case failed(STLMetalError)
    }

    typealias AsyncMeshUploader = @Sendable (STLMetalPipeline, STLMesh) async throws -> sending (any MTLBuffer)

    private static let asyncUploadVertexThreshold = 100_000

    let pipeline: STLMetalPipeline
    private let asyncUploader: AsyncMeshUploader
    private let postAccessibilityValueChanged: (STLMetalCanvasView) -> Void
    private(set) var renderAppearance: STLMetalAppearance
    private(set) var camera: STLMetalCamera
    private(set) var vertexBuffer: (any MTLBuffer)?
    private(set) var uploadedVertexCount = 0
    private(set) var uploadState: UploadState = .ready
    private(set) var uploadTask: Task<Void, Never>?
    var onCameraChange: ((STLMetalCamera) -> Void)?
    var onUploadStateChange: ((UploadState) -> Void)?

    private var currentMesh: STLMesh?
    private var uploadGeneration = 0
    private var orbitDrag: (point: CGPoint, announcedValue: String)?

    init(
        frame: CGRect,
        pipeline: STLMetalPipeline,
        appearance: STLMetalAppearance = .light,
        camera: STLMetalCamera = .default,
        asyncUploader: @escaping AsyncMeshUploader = { pipeline, mesh in
            try await pipeline.makeVertexBufferAsync(for: mesh)
        },
        postAccessibilityValueChanged: @escaping (STLMetalCanvasView) -> Void = {
            NSAccessibility.post(element: $0, notification: .valueChanged)
        }
    ) {
        self.pipeline = pipeline
        self.asyncUploader = asyncUploader
        self.postAccessibilityValueChanged = postAccessibilityValueChanged
        self.renderAppearance = appearance
        self.camera = camera
        super.init(frame: frame, device: pipeline.device)
        colorPixelFormat = STLMetalPipeline.colorPixelFormat
        depthStencilPixelFormat = STLMetalPipeline.depthPixelFormat
        // Match PNG thumbnails and the SwiftUI background on wide-gamut displays.
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        sampleCount = pipeline.sampleCount
        clearColor = renderAppearance.clearColor
        clearDepth = 1.0
        isPaused = true
        enableSetNeedsDisplay = true
        autoResizeDrawable = true
        framebufferOnly = true
        // Keep presentation asynchronous so live resizing never waits on GPU scheduling.
        presentsWithTransaction = false
        focusRingType = .default
        delegate = self
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("3D STL model viewer")
        setAccessibilityHelp("Drag to orbit, scroll or pinch to zoom, arrow keys to rotate, plus or minus to zoom, R or 0 to reset.")
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }

    override var focusRingMaskBounds: NSRect {
        bounds.width > 4 && bounds.height > 4 ? bounds.insetBy(dx: 2, dy: 2) : bounds
    }

    override func drawFocusRingMask() {
        let rect = focusRingMaskBounds
        guard !rect.isEmpty else { return }
        NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        noteFocusRingMaskChanged()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        noteFocusRingMaskChanged()
        return true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { needsDisplay = true }
    }

    override func viewDidChangeBackingProperties() {
        // MTKView with autoResizeDrawable updates contentsScale and drawableSize;
        // redraw here covers same-scale display switches (e.g. color space changes).
        super.viewDidChangeBackingProperties()
        needsDisplay = true
    }

    override func accessibilityValue() -> Any? { accessibleValue }

    private var accessibleValue: String {
        switch uploadState {
        case .uploading: return "Loading 3D model"
        case .failed(let error): return error.localizedDescription
        case .ready:
            return camera.descriptionForReader
        }
    }

    private func announceValueChange() {
        // A keyboard action or mesh update can also announce the value mid-drag.
        orbitDrag?.announcedValue = accessibleValue
        postAccessibilityValueChanged(self)
    }

    override func accessibilityPerformIncrement() -> Bool {
        handleKeyAction(specialKey: nil, characters: "+", modifiers: [])
    }

    override func accessibilityPerformDecrement() -> Bool {
        handleKeyAction(specialKey: nil, characters: "-", modifiers: [])
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let specs: [(String, NSEvent.SpecialKey?, String?)] = [
            ("Rotate left", .leftArrow, nil),
            ("Rotate right", .rightArrow, nil),
            ("Rotate up", .upArrow, nil),
            ("Rotate down", .downArrow, nil),
            ("Zoom in", nil, "+"),
            ("Zoom out", nil, "-"),
            ("Reset view", nil, "r")
        ]
        return specs.map { name, specialKey, characters in
            NSAccessibilityCustomAction(name: name) { [weak self] in
                self?.handleKeyAction(specialKey: specialKey, characters: characters, modifiers: []) ?? false
            }
        }
    }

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
        announceValueChange()
    }

    func updateMesh(_ mesh: STLMesh) {
        if let existing = currentMesh, Self.sameVertexStorage(existing, mesh) { return }
        currentMesh = mesh
        uploadTask?.cancel()
        uploadTask = nil
        uploadGeneration += 1
        let gen = uploadGeneration
        let count = (mesh.vertices.count / 3) * 3
        guard count >= 3 else { setUploadState(buffer: nil, count: 0, state: .failed(.emptyMesh)); return }

        if count <= Self.asyncUploadVertexThreshold {
            do {
                let uploaded = try pipeline.makeVertexBuffer(for: mesh)
                setUploadState(buffer: uploaded.buffer, count: uploaded.vertexCount, state: .ready)
            } catch {
                setUploadState(buffer: nil, count: 0, state: .failed((error as? STLMetalError) ?? .failed(error.localizedDescription)))
            }
            return
        }
        // Never draw the previous file's buffer against the new mesh bounds.
        setUploadState(buffer: nil, count: 0, state: .uploading)
        let targetPipeline = pipeline
        let uploader = asyncUploader
        uploadTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.uploadGeneration == gen { self.uploadTask = nil }
            }
            do {
                let buffer = try await uploader(targetPipeline, mesh)
                guard let self, self.uploadGeneration == gen, !Task.isCancelled else { return }
                self.setUploadState(buffer: buffer, count: count, state: .ready)
            } catch is CancellationError { return } catch {
                guard let self, self.uploadGeneration == gen else { return }
                self.setUploadState(buffer: nil, count: 0, state: .failed((error as? STLMetalError) ?? .failed(error.localizedDescription)))
            }
        }
    }

    func releaseResources() {
        orbitDrag = nil
        uploadGeneration += 1
        uploadTask?.cancel()
        uploadTask = nil
        vertexBuffer = nil
        uploadedVertexCount = 0
        currentMesh = nil
        uploadState = .ready
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 {
            orbitDrag = nil
            mutateCamera { $0.reset() }
        } else {
            orbitDrag = (convert(event.locationInWindow, from: nil), accessibleValue)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let previous = orbitDrag?.point else { return }
        let point = convert(event.locationInWindow, from: nil)
        orbitDrag?.point = point
        guard let delta = Self.dragOrbitDelta(from: previous, to: point, viewportSize: bounds.size) else { return }
        mutateCamera(notifyAccessibility: false) { $0.orbit(deltaYaw: delta.deltaYaw, deltaPitch: delta.deltaPitch) }
    }

    override func mouseUp(with event: NSEvent) {
        guard let drag = orbitDrag else { return }
        orbitDrag = nil
        if drag.announcedValue != accessibleValue { announceValueChange() }
    }

    override func scrollWheel(with event: NSEvent) {
        if !handleScrollZoom(
            deltaX: event.scrollingDeltaX,
            deltaY: event.scrollingDeltaY,
            hasPreciseDeltas: event.hasPreciseScrollingDeltas,
            isMomentum: !event.momentumPhase.isEmpty,
            isDirectionInverted: event.isDirectionInvertedFromDevice
        ) {
            super.scrollWheel(with: event)
        }
    }

    override func magnify(with event: NSEvent) {
        guard let factor = Self.magnifyZoomFactor(magnification: event.magnification),
              mutateCamera({ $0.zoom(by: factor) }) else {
            super.magnify(with: event)
            return
        }
    }

    override func keyDown(with event: NSEvent) {
        if !handleKeyAction(specialKey: event.specialKey, characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags) {
            super.keyDown(with: event)
        }
    }

    @discardableResult
    func handleScrollZoom(
        deltaX: CGFloat,
        deltaY: CGFloat,
        hasPreciseDeltas: Bool,
        isMomentum: Bool,
        isDirectionInverted: Bool = false
    ) -> Bool {
        guard let factor = Self.scrollZoomFactor(
            deltaX: deltaX,
            deltaY: deltaY,
            hasPreciseDeltas: hasPreciseDeltas,
            isMomentum: isMomentum,
            isDirectionInverted: isDirectionInverted
        ) else { return false }
        return mutateCamera { $0.zoom(by: factor) }
    }

    static func dragOrbitDelta(from previous: CGPoint, to current: CGPoint, viewportSize: CGSize) -> (deltaYaw: Float, deltaPitch: Float)? {
        guard previous != current else { return nil }
        let minDim = min(viewportSize.width, viewportSize.height)
        let clampedDim = minDim.isFinite ? max(minDim, 120.0) : 120.0
        let radPerPt = Float((Double.pi * 1.4) / Double(clampedDim))
        let dx = Float(current.x - previous.x)
        let dy = Float(current.y - previous.y)
        guard dx.isFinite, dy.isFinite else { return nil }
        return (deltaYaw: -dx * radPerPt, deltaPitch: -dy * radPerPt)
    }

    static func scrollZoomFactor(
        deltaX: CGFloat,
        deltaY: CGFloat,
        hasPreciseDeltas: Bool,
        isMomentum: Bool,
        isDirectionInverted: Bool = false
    ) -> Float? {
        guard !isMomentum, deltaX.isFinite, deltaY.isFinite, deltaY != 0, abs(deltaX) <= abs(deltaY) else { return nil }
        let signedDeltaY = isDirectionInverted ? -deltaY : deltaY
        let scaled = Double(signedDeltaY) * (hasPreciseDeltas ? 0.008 : 0.08)
        return Float(exp(max(min(scaled, 2.0), -2.0)))
    }

    static func magnifyZoomFactor(magnification: CGFloat) -> Float? {
        guard magnification.isFinite, magnification != 0 else { return nil }
        return Float(exp(max(min(Double(magnification), 2.0), -2.0)))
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

    private func setUploadState(buffer: (any MTLBuffer)?, count: Int, state: UploadState) {
        vertexBuffer = buffer
        uploadedVertexCount = count
        let changed = uploadState != state
        uploadState = state
        if changed {
            onUploadStateChange?(state)
            announceValueChange()
        }
        needsDisplay = true
    }

    @discardableResult
    private func mutateCamera(notifyAccessibility: Bool = true, _ body: (inout STLMetalCamera) -> Void) -> Bool {
        var next = camera
        body(&next)
        guard next != camera else { return false }
        camera = next
        needsDisplay = true
        onCameraChange?(next)
        if notifyAccessibility {
            announceValueChange()
        }
        return true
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
