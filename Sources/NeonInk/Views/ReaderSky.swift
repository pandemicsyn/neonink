import CoreImage
import SwiftUI

enum ReaderLandscapeScene {
    case ridge, clearing, search, lake, pines

    var height: CGFloat {
        switch self {
        case .ridge: 0.46
        case .clearing: 0.34
        case .search: 0.27
        case .lake: 0.38
        case .pines: 0.44
        }
    }
}

/// A flat sky behind the copy keeps the same contrast as the active reading theme.
/// Only the lower band contains a drawable. Everything on the skyline is static.
struct ReaderSky: View {
    let scene: ReaderLandscapeScene
    let background: Color
    let primary: Color
    let secondary: Color
    let peak: Color
    let forest: Color
    let paused: Bool
    let intensity: Double
    let speed: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var hasFrame = false
    @State private var pipeline: AuroraPipeline?

    /// Convert the opaque launch artwork once. A layer-backed SwiftUI mask can
    /// otherwise use the image's original alpha and fill the entire sky band.
    private static let ribbonMask: Image? = {
        guard let url = WelcomeResources.url("aurora", extension: "png"),
              let source = CIImage(contentsOf: url) else { return nil }
        let mask = source.applyingFilter("CIMaskToAlpha")
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        guard let bitmap = context.createCGImage(mask, from: source.extent) else { return nil }
        return Image(decorative: bitmap, scale: 1).resizable()
    }()

    private var stationary: Bool { paused || reduceMotion || lowPower || intensity <= 0 }

    var body: some View {
        GeometryReader { geometry in
            let height = geometry.size.height * scene.height
            let water = scene == .lake ? geometry.size.height * 0.1 : 0
            ZStack(alignment: .bottom) {
                background
                    .overlay {
                        // Stretch only the empty sky. The taller mask keeps the ridge below the crop.
                        secondary.opacity(0.22)
                            .mask(alignment: .top) {
                                AuroraLandscape.ridge?.aspectRatio(contentMode: .fill)
                                    .frame(width: geometry.size.width, height: geometry.size.height * 2.6, alignment: .top)
                            }
                            .mask(LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .center))
                    }
                ZStack(alignment: .bottom) {
                    if stationary || !hasFrame {
                        LinearGradient(colors: [primary, secondary, primary, secondary], startPoint: .leading, endPoint: .trailing)
                            .mask { Self.ribbonMask }
                            .opacity(intensity)
                    }
                    if !stationary, let pipeline {
                        AuroraSky(
                            pipeline: pipeline, paused: false,
                            reader: ReaderSkyStyle(background: background, primary: primary, secondary: secondary, speed: speed),
                            firstFrame: { withAnimation(.linear(duration: 0.35)) { hasFrame = true } }
                        )
                        .opacity(intensity)
                    }
                    hills
                }
                .frame(height: height)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.27)],
                                     startPoint: .top, endPoint: .bottom))
                .padding(.bottom, water)
                if scene == .lake {
                    ZStack {
                        LinearGradient(colors: [peak.opacity(0.5), forest.opacity(0.75)], startPoint: .top, endPoint: .bottom)
                        hills.scaleEffect(x: 1, y: -1).opacity(0.45)
                    }
                    .frame(height: water)
                }
            }
            .opacity(contrast == .increased ? 0.6 : 1)
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onChange(of: stationary) { _, stopped in if stopped { hasFrame = false } }
        .task(id: stationary) {
            guard !stationary, pipeline == nil else { return }
            let prepared = await AuroraPipeline.prepare()
            if !Task.isCancelled { pipeline = prepared }
        }
    }

    private var hills: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(colors: [peak, peak, forest], startPoint: .top, endPoint: .bottom)
                .mask { AuroraLandscape.ridge }
            if scene == .pines || scene == .clearing {
                PineLine(clearing: scene == .clearing).fill(forest)
            }
        }
    }
}

private struct PineLine: Shape {
    let clearing: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = max(8, Int(rect.width / 9))
        for i in 0...count {
            let fraction = CGFloat(i) / CGFloat(count)
            let x = fraction * rect.width
            let edge = pow(abs(2 * fraction - 1), 2)
            let height = rect.height * (clearing ? 0.035 + 0.28 * edge : 0.14 + 0.29 * edge)
            let top = rect.maxY - height * (0.8 + 0.2 * sin(CGFloat(i) * 27.3))
            let width = max(6, (rect.maxY - top) * 0.14)
            for side: CGFloat in [-1, 1] {
                path.move(to: CGPoint(x: x, y: top))
                for tier in 1...6 {
                    let depth = CGFloat(tier) / 6
                    let y = top + depth * (rect.maxY - top)
                    path.addLine(to: CGPoint(x: x + side * width * depth, y: y))
                    path.addLine(to: CGPoint(x: x + side * width * depth * 0.45, y: y - 2))
                }
                path.addLine(to: CGPoint(x: x, y: rect.maxY))
                path.closeSubpath()
            }
        }
        return path
    }
}

/// Wall time drives the idle deadline. Shader time integrates only visible motion.
struct ReaderSkyClock {
    private var lastFrame: TimeInterval?
    private var lastInput: TimeInterval?
    private var wakeStart: TimeInterval?
    private var wakeLevel: Double = 1
    private var phase: Double = 0

    mutating func setVisible(_ visible: Bool, at now: TimeInterval) {
        if visible, lastInput == nil { lastInput = now }
        if !visible { lastFrame = nil }
    }

    func isAsleep(at now: TimeInterval) -> Bool {
        now - (lastInput ?? now) >= 70
    }

    func brightness(at now: TimeInterval) -> Double {
        let idle = max(0, now - (lastInput ?? now))
        if let wakeStart, now - wakeStart < 2 { return wakeLevel + (1 - wakeLevel) * (now - wakeStart) / 2 }
        return min(1, max(0, (70 - idle) / 10))
    }

    mutating func interact(at now: TimeInterval, speed: Double) {
        guard let previous = lastInput else { return }
        // Repeated events during a wake must not prolong the two-second transition.
        if now - previous >= 30 {
            if lastFrame != nil { _ = frame(at: now, speed: speed) }
            wakeLevel = brightness(at: now)
            wakeStart = now
        }
        lastInput = now
    }

    mutating func frame(at now: TimeInterval, speed: Double) -> SIMD2<Float> {
        if let lastFrame, let lastInput {
            let end = min(lastInput + 70, now)
            let normal = max(0, min(lastInput + 30, end) - lastFrame)
            let slow = max(0, end - max(lastFrame, lastInput + 30))
            phase += (normal + slow * 0.3) * speed
        }
        lastFrame = now
        return SIMD2(Float(phase), Float(brightness(at: now)))
    }
}
