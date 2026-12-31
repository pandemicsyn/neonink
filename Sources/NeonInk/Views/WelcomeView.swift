import AppKit
import NeonInkCore
import SwiftUI

struct WelcomeView: View {
    let store: AppStore
    let library: LibraryRecord?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    var body: some View {
        let flow = store.welcomeFlow
        let motionAvailable = !reduceMotion && !lowPower
        GeometryReader { geometry in
            let size = geometry.size
            let panel = library == nil ? size.width : size.width / 3
            ZStack(alignment: .leading) {
                // Keep the same Metal canvas and animation clock as the sky narrows.
                AuroraLandscape(paused: !motionAvailable || flow.motionPaused || store.showsBearImport || store.showsVaultImport)
                    .frame(width: library == nil ? size.width : size.height * 1.35, height: size.height)
                    .frame(width: panel).clipped()
                if let library {
                    if let includeSample = flow.pendingUpdatesStep {
                        WelcomeUpdates(motionAvailable: motionAvailable, flow: flow) { subscribed in
                            guard flow.setupLibraryID == library.id else { return }
                            store.finishWritingSetup(includeSample: includeSample)
                            if subscribed { store.showBanner("Thanks for requesting updates. Previous unsubscribes still apply.") }
                        }
                    } else {
                        WritingSetupView(store: store, library: library, motionAvailable: motionAvailable, changeFolder: {
                            store.changeFirstLibrary(library.id)
                        }, finish: { flow.pendingUpdatesStep = $0 }).id(library.id)
                    }
                } else {
                    WelcomeActions(store: store, motionAvailable: motionAvailable)
                }
            }
        }
        .background(WritingSetupStyle.navy)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: library?.id)
        .onReceive(NotificationCenter.default.landscapePowerChanges) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
    }
}

struct WelcomeMotionButton: View {
    let flow: WelcomeFlow

    var body: some View {
        Button(flow.motionPaused ? "Play motion" : "Pause motion", systemImage: flow.motionPaused ? "play" : "pause") {
            flow.motionPaused.toggle()
        }
    }
}

private struct WelcomeActions: View {
    let store: AppStore
    let motionAvailable: Bool
    @State private var music = WelcomeMusic()
    @AppStorage("NeonInk.welcomeMuted") private var muted = false
    @State private var active = NSApp.isActive
    @FocusState private var primaryFocused: Bool

    private var flow: WelcomeFlow { store.welcomeFlow }

    var body: some View {
        ZStack {
            RadialGradient(colors: [.black.opacity(0.56), .clear], center: .center, startRadius: 24, endRadius: 370)
                .allowsHitTesting(false)
            VStack(spacing: 24) {
                HStack(spacing: 9) {
                    Image(nsImage: AppIcon.neon.image ?? NSApp.applicationIconImage)
                        .resizable().frame(width: 46, height: 46).accessibilityHidden(true)
                    Text("Neon Ink").font(.system(size: 27, weight: .semibold))
                }
                Text("Welcome").font(.system(size: 72, design: .serif))
                    .accessibilityAddTraits(.isHeader)
                Text("A library is a folder of Markdown files.\nOpen one you already have or start fresh.")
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
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onAppear {
            primaryFocused = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in active = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in active = true }
        .onChange(of: active && !muted, initial: true) { _, playing in
            if playing, let url = WelcomeResources.soundtrack {
                music.play(url)
            } else {
                music.pause()
            }
        }
        .onDisappear { music.stop(fade: true) }
    }

    private var controls: some View {
        HStack(spacing: 4) {
            Spacer()
            if motionAvailable { WelcomeMotionButton(flow: flow) }
            if music.failed {
                Text("Music unavailable")
            } else if WelcomeResources.soundtrack != nil {
                Button(muted ? "Unmute music" : "Mute music", systemImage: muted ? "speaker.slash" : "speaker.wave.2") {
                    muted.toggle()
                }
            }
            if !flow.isComplete {
                Button("Skip setup") {
                    flow.complete()
                }
            }
        }
        .buttonStyle(WelcomeControlStyle())
    }

    private func primary(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
        }
        .buttonStyle(WelcomePrimaryStyle())
        .keyboardShortcut(.defaultAction)
        .focused($primaryFocused)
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
