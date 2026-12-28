import Combine
import NeonInkCore
import NeonInkRendering
import SwiftUI

extension NotificationCenter {
    /// Foundation posts power changes on a global queue. Deliver them on the UI queue.
    var landscapePowerChanges: some Combine.Publisher<Notification, Never> {
        publisher(for: .NSProcessInfoPowerStateDidChange).receive(on: DispatchQueue.main)
    }
}

/// These preferences belong to this Mac. Opening a theme never opts into motion.
struct LandscapePreferences: DynamicProperty {
    enum Mode: String {
        case plain, still, animated
    }

    @AppStorage("NeonInk.landscape.mode") var mode: Mode = .animated
    @AppStorage("NeonInk.landscape.intensity") var intensity = 0.55
    @AppStorage("NeonInk.landscape.speed") var speed = 1.0
}

struct ReaderLandscape: View {
    let store: AppStore
    let scene: ReaderLandscapeScene
    private var preferences = LandscapePreferences()

    var body: some View {
        let snapshot = store.activeThemeSnapshot
        ZStack {
            snapshot.colors.readerBackground.swiftUIColor
            if preferences.mode != .plain {
                ReaderLandscapePreview(
                    theme: snapshot.theme, scene: scene,
                    paused: preferences.mode != .animated,
                    intensity: preferences.intensity, speed: preferences.speed
                )
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct ReaderLandscapePreview: View {
    let theme: ThemeDefinition
    var scene: ReaderLandscapeScene = .ridge
    var paused = true
    var intensity = 0.55
    var speed = 1.0

    var body: some View {
        let colors = ThemeCatalog.resolveColors(for: theme)
        let palette = theme.landscape ?? LandscapePalette.automatic(for: colors)
        ReaderSky(
            scene: scene, background: colors.readerBackground.swiftUIColor,
            primary: palette.primary.swiftUIColor, secondary: palette.secondary.swiftUIColor,
            peak: palette.peak.swiftUIColor, forest: palette.forest.swiftUIColor,
            paused: paused, intensity: intensity, speed: speed
        )
    }
}

struct ReaderLandscapeSettings: View {
    let store: AppearanceStore
    private var preferences = LandscapePreferences()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    var body: some View {
        HStack(spacing: 18) {
            let snapshot = store.activeThemeSnapshot
            ZStack {
                snapshot.colors.readerBackground.swiftUIColor
                if preferences.mode != .plain {
                    ReaderLandscapePreview(
                        theme: snapshot.theme,
                        paused: !visible || preferences.mode != .animated,
                        intensity: preferences.intensity, speed: preferences.speed
                    )
                }
            }
            .frame(width: 186, height: 108)
            .clipShape(.rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.12)))
            .onScrollVisibilityChange(threshold: 0.1) { visible = $0 }

            VStack(alignment: .leading, spacing: 7) {
                HStack {
                    Text("Empty reader").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Picker("Background", selection: preferences.$mode) {
                        Text("Plain").tag(LandscapePreferences.Mode.plain)
                        Text("Still").tag(LandscapePreferences.Mode.still)
                        Text("Animated").tag(LandscapePreferences.Mode.animated)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                Grid(horizontalSpacing: 10, verticalSpacing: 4) {
                    GridRow {
                        Text("Light").gridColumnAlignment(.leading)
                        Slider(value: preferences.$intensity, in: 0...1, step: 0.05) { Text("Aurora brightness") }
                            .labelsHidden()
                        Text(preferences.intensity, format: .percent.precision(.fractionLength(0)))
                            .gridColumnAlignment(.trailing)
                    }
                    .disabled(preferences.mode == .plain)
                    GridRow {
                        Text("Speed")
                        Slider(value: preferences.$speed, in: 0.25...3, step: 0.25) { Text("Motion speed") }
                            .labelsHidden()
                            .accessibilityValue(speedLabel)
                        Text(speedLabel)
                    }
                    .disabled(preferences.mode != .animated || reduceMotion || lowPower)
                }
                .monospacedDigit()
                .controlSize(.small)
                Text(caption).font(.caption).foregroundStyle(.secondary)
            }
        }
        .onReceive(NotificationCenter.default.landscapePowerChanges) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }

    private var speedLabel: String {
        preferences.speed.formatted(.number.precision(.fractionLength(0...2))) + "×"
    }

    private var caption: String {
        if preferences.mode == .animated {
            if reduceMotion { return "Motion is paused while Reduce Motion is on." }
            if lowPower { return "Motion is paused while Low Power Mode is on." }
            return "The lights fade after a minute of inactivity."
        }
        return "These settings stay on this Mac when you share a theme."
    }
}
