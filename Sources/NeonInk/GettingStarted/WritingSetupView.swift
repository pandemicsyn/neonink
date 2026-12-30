import NeonInkCore
import NeonInkKit
import SwiftUI

@MainActor
enum WritingSetupStyle {
    static let navy = Color(red: 0.067, green: 0.071, blue: 0.106)
    static let mint = Color(red: 0.61, green: 0.91, blue: 0.87)

    static func action(_ title: String) -> some View {
        Text(title).fontWeight(.semibold)
            .foregroundStyle(Color(red: 0.05, green: 0.16, blue: 0.17))
            .padding(.horizontal, 15).frame(minHeight: 36)
            .background(mint, in: .rect(cornerRadius: 8))
    }
}

struct WritingSetupView: View {
    let store: AppStore
    let library: LibraryRecord
    let changeFolder: () -> Void
    let finish: (Bool) -> Void
    let probe: @Sendable (SuggestionServiceKind) async -> WritingAccountStatus

    init(store: AppStore, library: LibraryRecord, changeFolder: @escaping () -> Void, finish: @escaping (Bool) -> Void,
         probe: @escaping @Sendable (SuggestionServiceKind) async -> WritingAccountStatus = WritingAccountProbe.check) {
        self.store = store
        self.library = library
        self.changeFolder = changeFolder
        self.finish = finish
        self.probe = probe
    }

    @AppStorage("NeonInk.welcomeMuted") private var muted = false
    @State private var music = WelcomeMusic()
    @State private var draft = WritingSetupDraft()
    @State private var editing: WritingFeature?
    @State private var saving = false
    @State private var confirmingChange = false
    @State private var failure: String?
    private let accent = WritingSetupStyle.mint
    private let detail = Color(red: 0.72, green: 0.73, blue: 0.80)

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                hero(geometry.size)
                    .frame(width: geometry.size.width / 3)
                ScrollView {
                    options(compact: geometry.size.height < 550)
                        .frame(maxWidth: 530)
                        .padding(.horizontal, min(48, geometry.size.width * 0.04))
                        .padding(.vertical, 18)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
            }
        }
        .background(WritingSetupStyle.navy)
        .foregroundStyle(.white)
        .tint(accent)
        .disabled(saving)
        .sheet(item: $editing) { feature in
            WritingSetupPanel(feature: feature, library: library, service: store.suggestionService,
                              draft: $draft, retry: { draft.recheck(requested: true) })
        }
        .environment(\.colorScheme, .dark)
        .task(id: draft.checkID) { await check(.codex) }
        .task(id: draft.checkID) { await check(.claude) }
        .onDisappear { music.stop(fade: true) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in music.stop() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in draft.recheck() }
    }

    private func check(_ kind: SuggestionServiceKind) async {
        let id = draft.checkID
        let result = await probe(kind)
        guard !Task.isCancelled, let message = draft.receive(result, for: kind, check: id) else { return }
        AccessibilityNotification.Announcement(message).post()
    }

    private func hero(_ size: CGSize) -> some View {
        ZStack {
            AuroraLandscape(paused: true)
                .frame(width: size.height * 1.35, height: size.height)
                .overlay(LinearGradient(colors: [.clear, .black.opacity(0.28)], startPoint: .center, endPoint: .bottom))
                .frame(width: size.width / 3).clipped()
            VStack(spacing: 9) {
                Image(systemName: "folder").font(.system(size: 34, weight: .light))
                    .foregroundStyle(accent).accessibilityHidden(true)
                Text("YOUR LIBRARY").font(.system(size: 10.5, weight: .semibold)).tracking(1.4).foregroundStyle(accent)
                Text(library.displayName)
                    .font(.system(size: min(50, size.width * 0.042), design: .serif))
                    .lineLimit(3).minimumScaleFactor(0.66).multilineTextAlignment(.center)
                    .help(library.displayName)
            }
            .padding(.horizontal, 15)
            .offset(y: -size.height * 0.09)
        }
        .overlay(alignment: .bottomLeading) {
            if let url = WelcomeResources.soundtrack {
                HStack {
                    if music.failed {
                        Text("Music unavailable")
                    } else if !muted && !music.isPlaying {
                        Button("Replay", systemImage: "play") { music.toggle(url) }
                    }
                    Button(muted ? "Unmute music" : "Mute music", systemImage: muted ? "speaker.slash" : "speaker.wave.2") {
                        muted.toggle()
                        if muted { music.stop() } else { music.toggle(url) }
                    }
                }
                .buttonStyle(.plain).font(.callout).padding(18)
            }
        }
        .overlay(alignment: .topTrailing) {
            Button("Change folder", systemImage: "arrow.left") { confirmingChange = true }
                .buttonStyle(.plain).fontWeight(.medium).padding(18)
                .confirmationDialog("Choose another folder?", isPresented: $confirmingChange) {
                    Button("Change Folder", action: changeFolder)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Neon Ink will remove “\(library.displayName)” from the sidebar and clear these choices. The folder and its files stay in place.")
                }
        }
    }

    private var configured: Bool {
        [WritingFeature.utility, .autocomplete, .voice].contains {
            draft.configured($0, in: store.suggestionService, library: library) != nil
        }
    }

    private func options(compact: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Choose your models")
                .font(.system(size: compact ? 27 : 31, weight: .semibold)).tracking(-0.85)
                .accessibilityAddTraits(.isHeader)
            Text(configured ? "Skipping keeps your current settings. You can change them in Settings → Writing." : draft.summary).font(.system(size: 13.5)).foregroundStyle(detail).padding(.top, 5)
                .padding(.bottom, compact ? 14 : 20)
            Divider()
            row(.utility, "text.bubble", accent, "Ask about your notes or rework a passage in ⌘K.", compact)
            row(.autocomplete, "text.append", Color(red: 0.59, green: 0.75, blue: 1), "Suggest the next few words as you type.", compact)
            row(.voice, "waveform", Color(red: 0.84, green: 0.67, blue: 1), "Edit an open note by speaking.", compact)
            Label("Dictation works on this Mac without a service.", systemImage: "mic")
                .foregroundStyle(detail).padding(.top, 11)
            Toggle(isOn: $draft.includeTour) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Add Field Notes for a two-step tour").fontWeight(.semibold)
                    Text("A separate sample library. Hide it anytime.").foregroundStyle(detail)
                }
                .padding(.leading, 5)
            }
            .toggleStyle(.checkbox)
            .padding(.top, compact ? 18 : 26)
            if let failure {
                Text(failure).foregroundStyle(.orange).padding(.top, 10)
                if draft.hasRouter {
                    Button("Clear OpenRouter choices") {
                        draft.clearRouter()
                        self.failure = nil
                    }.buttonStyle(.link)
                }
            }
            HStack(spacing: 16) {
                Spacer(minLength: 0)
                if saving { ProgressView().controlSize(.small) }
                if !draft.choices.isEmpty {
                    Button(configured ? "Skip changes" : "Skip models") { finish(draft.includeTour) }.buttonStyle(.plain).foregroundStyle(detail)
                }
                Button(action: save) {
                    WritingSetupStyle.action(configured && draft.choices.isEmpty
                        ? (draft.includeTour ? "Start tour" : "Open library") : draft.action)
                }
                .buttonStyle(.plain).keyboardShortcut(.defaultAction)
                .disabled(!draft.choices.values.allSatisfy(draft.available))
            }
            .padding(.top, compact ? 18 : 26)
        }
    }

    private func row(_ feature: WritingFeature, _ icon: String, _ color: Color, _ subtitle: String, _ compact: Bool) -> some View {
        let choice = draft.choices[feature]
        let current = draft.configured(feature, in: store.suggestionService, library: library)
        return VStack(spacing: 0) {
            Button {
                failure = nil
                editing = feature
            } label: {
                HStack(spacing: 12) {
                    Image(systemName: icon).font(.system(size: 19)).foregroundStyle(color).frame(width: 24).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(feature.title).font(.system(size: 14, weight: .semibold))
                        if let choice {
                            if draft.available(choice) {
                                Text("\(choice.kind.title) · \(choice.name)").foregroundStyle(accent).lineLimit(2)
                            } else if (draft.accounts[choice.kind] ?? .checking) == .checking {
                                Text("Checking \(choice.kind.title)…").foregroundStyle(detail)
                            } else {
                                Text("\(choice.kind.title) · Check sign-in or change model").foregroundStyle(.orange)
                            }
                        }
                        if let current {
                            Text("\(choice == nil ? "" : "Current · ")\(current.kind.title) · \(current.name)").foregroundStyle(detail).lineLimit(2)
                        } else if choice == nil {
                            Text(subtitle).foregroundStyle(detail)
                        }
                    }
                    Spacer(minLength: 0)
                    Text(choice != nil ? "Change" : current != nil ? "On" : "Set up…").fontWeight(.medium)
                        .fixedSize().padding(.horizontal, 10).padding(.vertical, 7)
                        .background(.white.opacity(0.075), in: .rect(cornerRadius: 7))
                }
                .padding(.vertical, compact ? 12 : 15)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(current != nil && choice == nil)
            Divider()
        }
    }

    private func save() {
        guard !saving, draft.choices.values.allSatisfy(draft.available) else { return }
        guard !draft.choices.isEmpty else { return finish(draft.includeTour) }
        saving = true
        failure = nil
        Task {
            defer { saving = false }
            do {
                try await draft.save(to: store.suggestionService, library: library)
                finish(draft.includeTour)
            } catch {
                failure = error.localizedDescription
                AccessibilityNotification.Announcement(error.localizedDescription).post()
            }
        }
    }
}
