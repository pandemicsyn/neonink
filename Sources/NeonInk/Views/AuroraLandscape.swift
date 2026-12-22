import MetalKit
import SwiftUI

struct AuroraLandscape: View {
    let paused: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var pipeline: AuroraPipeline?
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    static let ridge = artwork("ridge")
    private static let still = artwork("aurora")

    private static func artwork(_ name: String) -> Image? {
        guard let url = WelcomeResources.url(name, extension: "png"),
              let image = NSImage(contentsOf: url) else { return nil }
        return Image(nsImage: image).resizable()
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .bottom) {
                Color(.sRGB, red: 6 / 255, green: 7 / 255, blue: 26 / 255)
                    .overlay(alignment: .top) {
                        // The transparent top of the ridge contains just the stars.
                        Self.ridge?.frame(height: geometry.size.height * 1.6).opacity(0.42)
                    }
                ZStack {
                    Self.still
                    if let pipeline {
                        AuroraSky(pipeline: pipeline, paused: paused || reduceMotion || lowPower)
                    }
                    Self.ridge
                }
                .frame(height: geometry.size.height * 0.59)
                .mask(LinearGradient(
                    stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.27)],
                    startPoint: .top, endPoint: .bottom
                ))
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .task(id: paused || reduceMotion || lowPower) {
            guard !paused, !reduceMotion, !lowPower, pipeline == nil else { return }
            let prepared = await AuroraPipeline.prepare()
            if !Task.isCancelled { pipeline = prepared }
        }
    }
}

struct ReaderSkyStyle {
    var uniforms: AuroraPipeline.Uniforms
    let speed: Double

    init(background: Color, primary: Color, secondary: Color, speed: Double) {
        func rgb(_ color: Color) -> SIMD3<Float> {
            let c = color.resolve(in: EnvironmentValues())
            return SIMD3(c.red, c.green, c.blue)
        }
        let base = rgb(background)
        let a = rgb(primary) - base
        let b = rgb(secondary) - base
        uniforms = AuroraPipeline.Uniforms(timeAndIntensity: .zero, green: a, blue: (a + b) * 0.22, purple: b, background: base)
        self.speed = speed
    }
}

struct AuroraSky: NSViewRepresentable {
    let pipeline: AuroraPipeline
    let paused: Bool

    var reader: ReaderSkyStyle?
    var firstFrame: (@MainActor @Sendable () -> Void)?

    func makeNSView(context: Context) -> AuroraCanvas {
        let canvas = AuroraCanvas(pipeline: pipeline, paused: paused, reader: reader)
        canvas.firstFrame = firstFrame
        return canvas
    }

    func updateNSView(_ canvas: AuroraCanvas, context: Context) {
        canvas.reader = reader
        canvas.motionPaused = paused
    }

    static func dismantleNSView(_ canvas: AuroraCanvas, coordinator: ()) {
        canvas.stop()
    }
}

struct AuroraClock {
    private var started: TimeInterval?
    private var elapsed: TimeInterval = 0

    mutating func setRunning(_ running: Bool, at now: TimeInterval) {
        if running {
            if started == nil { started = now }
        } else if let started {
            elapsed += now - started
            self.started = nil
        }
    }

    func frame(at now: TimeInterval) -> SIMD2<Float> {
        let seconds = Float(elapsed + (started.map { now - $0 } ?? 0))
        return SIMD2(seconds, min(1, seconds / 2))
    }
}

final class AuroraCanvas: MTKView {
    var reader: ReaderSkyStyle?
    var firstFrame: (@MainActor @Sendable () -> Void)?
    private var idle = ReaderSkyClock()
    private var monitor: Any?
    private var sleeping = false
    private let pipeline: AuroraPipeline
    private var clock = AuroraClock()
    var motionPaused: Bool {
        didSet { updatePlayback() }
    }

    init(pipeline: AuroraPipeline, paused: Bool, reader: ReaderSkyStyle?) {
        self.reader = reader
        self.pipeline = pipeline
        motionPaused = paused
        super.init(frame: .zero, device: pipeline.state.device)
        colorspace = CGColorSpace(name: CGColorSpace.sRGB)
        isPaused = true
        preferredFramesPerSecond = reader == nil ? 30 : 15
        autoResizeDrawable = false
        // Keep fragment work constant even on Retina or when maximizing the window.
        drawableSize = CGSize(width: 1400, height: 480)
        alphaValue = 0
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
        removeMonitor()
        if let window {
            if reader != nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .leftMouseDragged]) { [weak self] event in
                    MainActor.assumeIsolated { self?.receive(event) }
                    return event
                }
            }
            center.addObserver(self, selector: #selector(updatePlayback), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        }
        updatePlayback()
    }

    private func receive(_ event: NSEvent) {
        guard let reader, let window, event.window === window, window.occlusionState.contains(.visible),
              !motionPaused, !isHiddenOrHasHiddenAncestor else { return }
        idle.interact(at: CACurrentMediaTime(), speed: reader.speed)
        if sleeping {
            sleeping = false
            updatePlayback()
        }
    }

    private func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    func stop() {
        motionPaused = true
        removeMonitor()
    }

    override func viewDidHide() {
        super.viewDidHide()
        updatePlayback()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updatePlayback()
    }

    @objc private func updatePlayback() {
        let visible = window?.occlusionState.contains(.visible) == true && !isHiddenOrHasHiddenAncestor
        let running = visible && !motionPaused
        clock.setRunning(running, at: CACurrentMediaTime())
        idle.setVisible(running, at: CACurrentMediaTime())
        isPaused = !running || sleeping
    }

    override func draw(_ dirtyRect: NSRect) {
        // Occlusion notifications can lag behind orderOut or minimization.
        guard !isPaused, window?.isVisible == true, window?.isMiniaturized == false,
              let commands = pipeline.queue.makeCommandBuffer(),
              let pass = currentRenderPassDescriptor, let drawable = currentDrawable,
              let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { return }
        let now = CACurrentMediaTime()
        var uniforms = reader?.uniforms ?? AuroraPipeline.Uniforms(timeAndIntensity: clock.frame(at: now))
        if let reader { uniforms.timeAndIntensity = idle.frame(at: now, speed: reader.speed) }
        encoder.setRenderPipelineState(pipeline.state)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<AuroraPipeline.Uniforms>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        if let firstFrame {
            self.firstFrame = nil
            commands.addCompletedHandler { [weak self] buffer in
                guard buffer.status == .completed else { return }
                Task { @MainActor in
                    guard self?.motionPaused == false else { return }
                    firstFrame()
                }
            }
        }
        commands.present(drawable)
        commands.commit()
        if reader != nil, idle.isAsleep(at: now) {
            sleeping = true
            isPaused = true
        }
        let entrance = CGFloat(clock.frame(at: now).y)
        let alpha = reader == nil ? entrance : (sleeping ? 0 : min(1, entrance * 6))
        if alphaValue != alpha { alphaValue = alpha }
    }
}
