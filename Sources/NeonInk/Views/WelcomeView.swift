import AppKit
import MarkdownKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct WelcomeView: View {
    let store: AppStore
    @State private var showSample = false
    @State private var selection = 0
    @State private var paused = false
    @State private var music = WelcomeMusic()
    @AppStorage("NeonInk.welcomeMuted") private var muted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var active
    @FocusState private var primaryFocused: Bool

    private var flow: WelcomeFlow { store.welcomeFlow }
    private var opening: Bool { flow.step == .welcome }

    var body: some View {
        ZStack {
            AuroraLandscape(paused: paused || store.showsBearImport || store.showsVaultImport || showSample || flow.isComplete)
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
                    heading("Welcome", size: 80)
                    Text("For everything you write.\nAnd everything your agents write.")
                        .font(.system(size: 21)).lineSpacing(5)
                    primary("Get started", action: flow.advance)
                case .appearance:
                    heading("Find your reading light")
                    WelcomePaletteView(store: store, selection: $selection)
                    primary("Continue") {
                        WelcomePaletteView.apply(selection, to: store)
                        selection = 0
                        flow.advance()
                    }
                case .folder:
                    heading("Open your notes")
                    VStack(spacing: 12) {
                        VStack(spacing: 7) {
                            primary("Choose Folder…") {
                                store.presentAddLibraryPanel()
                                primaryFocused = true
                            }
                            Text("Edit Markdown and read HTML. Your files stay in place.")
                        }
                        Divider()
                        VStack(spacing: 7) {
                            Button("Open Obsidian Vault…", systemImage: "folder.badge.plus") {
                                store.showsVaultImport = true
                            }
                            .controlSize(.large)
                            Text("Edit the same files you use in Obsidian.")
                        }
                        VStack(spacing: 7) {
                            Button("Import from Bear…", systemImage: "square.and.arrow.down") {
                                store.showsBearImport = true
                            }
                            .controlSize(.large)
                            Text("Make Markdown copies of your Bear notes in a new folder.")
                        }
                        Label("Adding a library doesn’t give agents access through Neon Ink.", systemImage: "lock")
                            .foregroundStyle(.white.opacity(0.86))
                    }
                    .padding(22)
                    .frame(width: 450)
                    .background(Color(red: 0.055, green: 0.05, blue: 0.12).opacity(0.95), in: RoundedRectangle(cornerRadius: 20))
                    .overlay(RoundedRectangle(cornerRadius: 20).strokeBorder(.white.opacity(0.16)))
                }
                if let banner = store.statusBanner { Text(banner.message).frame(maxWidth: 440) }
                Button("Explore a sample note") {
                    music.stop(fade: true)
                    if flow.step != .appearance { flow.complete() }
                    showSample = true
                }
                .buttonStyle(.plain).underline()
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.black.opacity(flow.step == .folder ? 0.65 : 0), in: Capsule())
            }
            .multilineTextAlignment(.center)
            .shadow(color: .black.opacity(0.5), radius: 6)
            .padding(.bottom, 14)
            VStack {
                controls
                Spacer()
                if !flow.isComplete {
                    HStack(spacing: 7) {
                        ForEach([WelcomeFlow.Step.welcome, .appearance, .folder], id: \.self) { step in
                            Capsule().fill(.white.opacity(step == flow.step ? 1 : 0.4))
                                .frame(width: step == flow.step ? 23 : 6, height: 6)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Step \(opening ? 1 : flow.step == .appearance ? 2 : 3) of 3")
                }
            }
            .padding(26)
        }
        .background(Color(red: 0.024, green: 0.027, blue: 0.1))
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: flow.step)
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
        .sheet(isPresented: $showSample) { SampleNote(theme: WelcomePaletteView.preview(selection, in: store)) }
    }

    private var controls: some View {
        HStack(spacing: 16) {
            if flow.canGoBack {
                Button("Back", systemImage: "chevron.left") {
                    selection = 0
                    flow.back()
                }
            }
            Spacer()
            if !reduceMotion, !flow.isComplete {
                Button(paused ? "Play motion" : "Pause motion", systemImage: paused ? "play" : "pause") {
                    paused.toggle()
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
            if flow.step != .folder {
                Button("Skip to Folders") {
                    music.stop(fade: true)
                    selection = 0
                    flow.complete()
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func heading(_ title: LocalizedStringKey, size: CGFloat = 42) -> some View {
        Text(title).font(.system(size: size, design: .serif))
            .accessibilityAddTraits(.isHeader)
    }

    private func primary(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 17, weight: .semibold))
                .padding(.horizontal, 30).frame(height: 46)
                .foregroundStyle(Color(red: 0.12, green: 0.07, blue: 0.16))
                .background(.white, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.defaultAction)
        .focused($primaryFocused)
        .background {
            // Keep Return on the primary action while arrows browse the preview.
            Group {
                if opening {
                    Button("Next step", action: flow.advance).keyboardShortcut(.rightArrow, modifiers: [])
                } else if flow.step == .appearance {
                    let count = WelcomePaletteView.themes.count + 1
                    Button("Previous theme") { selection = (selection + count - 1) % count }
                        .keyboardShortcut(.leftArrow, modifiers: [])
                    Button("Next theme") { selection = (selection + 1) % count }
                        .keyboardShortcut(.rightArrow, modifiers: [])
                } else if flow.canGoBack {
                    Button("Previous step", action: flow.back).keyboardShortcut(.leftArrow, modifiers: [])
                }
            }
            .hidden()
            .accessibilityHidden(true)
        }
    }
}

/// In-memory Markdown with no library, search history or review side effects.
private struct SampleNote: View {
    let theme: ResolvedThemeSnapshot
    @Environment(\.dismiss) private var dismiss
    @State private var note: AttributedString?

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            if let note {
                Text(note).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else {
                ReaderAurora(accent: theme.colors.accent.swiftUIColor, label: "Loading sample note")
                    .frame(height: 22)
            }
            Divider()
            HStack {
                Text("Sample note").foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(32).frame(width: 560, alignment: .leading)
        .foregroundStyle(theme.colors.text.swiftUIColor)
        .background(theme.colors.readerBackground.swiftUIColor)
        .preferredColorScheme(theme.theme.appearance == .light ? .light : .dark)
        .task {
            let source = """
            # Chasing the aurora

            By midnight, a ribbon of **green light** curved over the ridge. We switched off our headlamps.

            ## Tomorrow night

            - Pack the wide lens and a spare battery.
            - Return to the lagoon before sunset.

            > Let your eyes adjust. The faintest light comes first.
            """
            if case .parsed(let document, _) = MarkdownParser().parseOutcome(source) {
                let rendered = await MarkdownDocumentRenderer.render(document: document, outline: [], snapshot: theme, contentWidth: 496)
                note = AttributedString(rendered.attributedString)
            } else { note = AttributedString(source) }
        }
    }
}
