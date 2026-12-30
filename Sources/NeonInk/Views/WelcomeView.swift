import AppKit
import SwiftUI

struct WelcomeMotion {
    var paused = false
    var lowPower: Bool

    func available(reduceMotion: Bool) -> Bool {
        !reduceMotion && !lowPower
    }
}

struct WelcomeView: View {
    let store: AppStore
    @State private var selection = 0
    @State private var motion = WelcomeMotion(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    @State private var music = WelcomeMusic()
    @AppStorage("NeonInk.welcomeMuted") private var muted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var active
    @FocusState private var primaryFocused: Bool

    private var flow: WelcomeFlow { store.welcomeFlow }
    private var opening: Bool { flow.step != .appearance }

    var body: some View {
        ZStack {
            AuroraLandscape(paused: !motion.available(reduceMotion: reduceMotion) || motion.paused || store.showsBearImport || store.showsVaultImport)
                .opacity(opening ? 1 : 0.36)
            RadialGradient(colors: [.black.opacity(0.56), .clear], center: .center, startRadius: 24, endRadius: 370)
                .allowsHitTesting(false)
            VStack(spacing: 24) {
                switch flow.step {
                case .welcome:
                    HStack(spacing: 9) {
                        Image(nsImage: AppIcon.neon.image ?? NSApp.applicationIconImage)
                            .resizable().frame(width: 46, height: 46).accessibilityHidden(true)
                        Text("Neon Ink").font(.system(size: 27, weight: .semibold))
                    }
                    heading("Welcome", size: 72)
                    Text("Choose a folder of notes or start a new one.\nYour files stay in place.")
                        .font(.system(size: 18)).lineSpacing(4)
                    HStack(spacing: 16) {
                        primary("Choose Folder…") {
                            store.presentAddLibraryPanel()
                            primaryFocused = true
                        }
                        Button("New Library…") {
                            store.presentNewLibraryPanel()
                            primaryFocused = true
                        }
                        .buttonStyle(WelcomePrimaryStyle(secondary: true))
                    }
                    HStack(spacing: 12) {
                        Button("Open Obsidian Vault…") { store.showsVaultImport = true }
                            .help("Edit the same files you use in Obsidian.")
                        Text("·").accessibilityHidden(true)
                        Button("Import from Bear…") { store.showsBearImport = true }
                            .help("Make Markdown copies in a new folder.")
                    }
                    .buttonStyle(WelcomeControlStyle())
                    .font(.system(size: 14, weight: .medium))
                case .appearance:
                    heading("Find your reading light")
                    WelcomePaletteView(store: store, selection: $selection)
                    primary("Use theme") {
                        WelcomePaletteView.apply(selection, to: store)
                        selection = 0
                        flow.back()
                    }
                }
                if let banner = store.statusBanner { Text(banner.message).frame(maxWidth: 440) }
            }
            .multilineTextAlignment(.center)
            .shadow(color: .black.opacity(0.5), radius: 6)
            .padding(.bottom, 14)
            VStack {
                controls
                Spacer()
            }
            .padding(26)
        }
        .background(Color(red: 0.024, green: 0.027, blue: 0.1))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: flow.step)
        .onReceive(NotificationCenter.default.landscapePowerChanges) { _ in
            motion.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onAppear {
            primaryFocused = true
        }
        .onChange(of: active, initial: true) { _, visible in
            if !visible {
                music.stop()
            } else if flow.shouldStartMusic(active: visible, muted: muted), let url = WelcomeResources.soundtrack {
                music.toggle(url)
            }
        }
        .onChange(of: flow.step) { primaryFocused = true }
        .onDisappear { music.stop(fade: active) }
    }

    private var controls: some View {
        HStack(spacing: 4) {
            if flow.canGoBack {
                Button("Back", systemImage: "chevron.left") {
                    selection = 0
                    flow.back()
                }
            } else {
                Button("Preview themes", systemImage: "paintpalette", action: flow.previewThemes)
            }
            Spacer()
            if motion.available(reduceMotion: reduceMotion) {
                Button(motion.paused ? "Play motion" : "Pause motion", systemImage: motion.paused ? "play" : "pause") {
                    motion.paused.toggle()
                }
            }
            if !flow.isComplete, let url = WelcomeResources.soundtrack {
                if music.failed { Text("Music unavailable") }
                if !muted, !music.isPlaying {
                    Button("Replay", systemImage: "play") { music.toggle(url) }
                }
                Button(muted ? "Unmute music" : "Mute music", systemImage: muted ? "speaker.slash" : "speaker.wave.2") {
                    muted.toggle()
                    if muted { music.stop() } else { music.toggle(url) }
                }
            }
            if !flow.isComplete {
                Button("Skip setup") {
                    music.stop(fade: true)
                    flow.complete()
                }
            }
        }
        .buttonStyle(WelcomeControlStyle())
    }

    private func heading(_ title: LocalizedStringKey, size: CGFloat = 42) -> some View {
        Text(title).font(.system(size: size, design: .serif))
            .accessibilityAddTraits(.isHeader)
    }

    private func primary(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
        }
        .buttonStyle(WelcomePrimaryStyle())
        .keyboardShortcut(.defaultAction)
        .focused($primaryFocused)
        .background {
            // Keep Return on the primary action while arrows browse the preview.
            Group {
                if flow.step == .appearance {
                    let count = WelcomePaletteView.themes.count + 1
                    Button("Previous theme") { selection = (selection + count - 1) % count }
                        .keyboardShortcut(.leftArrow, modifiers: [])
                    Button("Next theme") { selection = (selection + 1) % count }
                        .keyboardShortcut(.rightArrow, modifiers: [])
                }
            }
            .hidden()
            .accessibilityHidden(true)
        }
    }
}

private struct WelcomePrimaryStyle: ButtonStyle {
    var secondary = false
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        configuration.label
            .font(.system(size: 17, weight: .semibold))
            .padding(.horizontal, 30).frame(height: 46)
            .foregroundStyle(secondary ? .white : Color(red: 0.12, green: 0.07, blue: 0.16))
            .background(secondary ? .black.opacity(0.52) : Color(white: pressed ? 0.8 : 1), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(secondary ? 0.55 : 0)))
            .overlay(Capsule().inset(by: -4).stroke(.white.opacity(hovered ? 0.55 : 0), lineWidth: 2))
            .shadow(color: .white.opacity(hovered && !pressed ? 0.45 : 0), radius: 16)
            .scaleEffect(reduceMotion ? 1 : pressed ? 0.98 : hovered ? 1.03 : 1)
            .contentShape(Capsule())
            .onHover { hovered = $0 }
            .pointerStyle(.link)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: pressed)
    }
}

private struct WelcomeControlStyle: ButtonStyle {
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.white.opacity(configuration.isPressed ? 0.26 : hovered ? 0.16 : 0), in: Capsule())
            .contentShape(Capsule())
            .onHover { hovered = $0 }
            .pointerStyle(.link)
    }
}
