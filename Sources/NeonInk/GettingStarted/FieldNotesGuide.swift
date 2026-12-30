import NeonInkCore
import NeonInkRendering
import SwiftUI

struct FieldNotesGuide: View {
    let store: AppStore
    let tour: FieldNotesTour

    private var colors: ThemePaletteColors { store.activeColors }

    private var title: String {
        switch tour.step {
        case .find: "Find the shooting plan"
        case .ask: "Ask about the shoot"
        case .finished: "You found the source"
        }
    }

    private var detail: String {
        switch tour.step {
        case .find: "Use Quick Open to find Shoot-Plan in Field Notes."
        case .ask: "Try a sample question. It stays on this Mac."
        case .finished: "Field Notes stays in the sidebar. Replay the tour anytime from Help."
        }
    }

    var body: some View {
        VStack(spacing: 9) {
            HStack {
                Text(tour.step == .finished ? "Tour complete" : "Field Notes  ·  \(tour.step == .find ? 1 : 2) of 2")
                    .font(.callout.weight(.medium))
                Spacer()
                if tour.step != .finished {
                    Button("Skip tour", action: store.finishFieldNotesTour)
                        .buttonStyle(.plain)
                        .help("Return to your library")
                }
            }
            .foregroundStyle(colors.mutedText.swiftUIColor)
            HStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    Text(detail).foregroundStyle(colors.mutedText.swiftUIColor).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Group {
                    switch tour.step {
                    case .find:
                        Button("Quick Open  ⌘K", action: store.quickOpen)
                            .accessibilityLabel("Quick Open, Command K")
                    case .ask:
                        Button("Ask My Notes  ⌘K", action: store.quickOpen)
                            .accessibilityLabel("Ask My Notes, Command K")
                    case .finished:
                        Button("Go to my library", action: store.finishFieldNotesTour)
                    }
                }
                .fixedSize().controlSize(.large).buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 15)
        .foregroundStyle(colors.text.swiftUIColor)
        .background(colors.windowBackground.swiftUIColor)
        .overlay(alignment: .top) { Divider() }
        .tint(colors.accent.swiftUIColor)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Field Notes tour")
        .onChange(of: tour.step, initial: true) {
            AccessibilityNotification.Announcement("\(title). \(detail)").post()
        }
    }
}

/// A local example, deliberately separate from AskSession. There is no text
/// entry, agent, or call to a writing service on this path.
struct SampleQuestionView: View {
    let store: AppStore
    let tour: FieldNotesTour
    @State private var answered = false
    private let answer = "Frame 17. Both ridges are sharp, and you can still see the two green folds of light."

    var body: some View {
        let colors = store.activeColors
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("Ask My Notes", systemImage: "text.bubble").font(.headline)
                Spacer()
                Button("Close", systemImage: "xmark") { store.showsSampleQuestion = false }
                    .buttonStyle(.plain).labelStyle(.iconOnly)
                    .keyboardShortcut(.cancelAction)
            }
            Divider()
            Text("Which frame did we keep?").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if answered {
                Text(answer)
                    .font(.body).lineSpacing(3)
                Text("Sample answer · No service used").font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                    .onAppear { AccessibilityNotification.Announcement("Sample answer. \(answer)").post() }
                VStack(spacing: 0) {
                    source("Shoot-Plan", "Compare the frames", symbol: "doc.text", id: tour.plan)
                    Divider()
                    source("Night-Watch", "Frame 17 · The ridge", symbol: "globe", id: tour.watch)
                }
                .padding(.horizontal, 12)
                .background(colors.text.swiftUIColor.opacity(0.045), in: .rect(cornerRadius: 10))
            } else {
                Text("When you’re in your own library, type **?** in Quick Open to ask a question. You can check the passages before sending them.")
                Text("This example uses a prepared answer. Nothing leaves your Mac.")
                    .foregroundStyle(colors.mutedText.swiftUIColor)
            }
            Divider()
            HStack {
                Button(answered ? "Finish tour" : "Skip tour", action: store.finishFieldNotesTour)
                    .buttonStyle(.plain).foregroundStyle(colors.mutedText.swiftUIColor)
                Spacer()
                Button(answered ? "Show the passage" : "See sample answer") {
                    if answered { store.openTourSource(tour.plan) } else { answered = true }
                }
                .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent).controlSize(.large)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24).frame(width: 480)
        .foregroundStyle(colors.text.swiftUIColor)
        .background(colors.windowBackground.swiftUIColor)
        .tint(colors.accent.swiftUIColor)
    }

    private func source(_ title: String, _ subtitle: String, symbol: String, id: DocumentID) -> some View {
        Button {
            store.openTourSource(id)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 20).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).fontWeight(.medium)
                    Text(subtitle).font(.callout).foregroundStyle(store.activeColors.mutedText.swiftUIColor)
                }
                Spacer()
                Image(systemName: "arrow.up.right").accessibilityHidden(true)
            }
            .padding(.vertical, 12).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct GettingStartedView: View {
    let store: AppStore
    let writingSettings: () -> Void

    var body: some View {
        let personal = !store.personalLibraries.isEmpty
        let sample = store.sampleLibrary
        VStack(alignment: .leading, spacing: 18) {
            Text("Getting Started").font(.title.bold()).accessibilityAddTraits(.isHeader)
            if personal {
                Text("Find a note with ⌘K and try a sample question. The two-step tour works offline.")
                Text(sample == nil
                    ? "The tour adds Field Notes as a separate sample library. If you’ve used it before, we’ll reopen your copy."
                    : "The tour uses your copy of Field Notes. You can hide it from its menu in the sidebar.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Start with your own folder of notes. Then you can set up writing tools and take a short tour with Field Notes.")
            }
            Divider()
            if personal {
                Button("Writing Settings…", systemImage: "text.cursor") {
                    store.showsGettingStarted = false
                    writingSettings()
                }
                .buttonStyle(.link)
                Text("Choose a model for questions, autocomplete or writing by voice. You can use Neon Ink without one.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Close") { store.showsGettingStarted = false }.keyboardShortcut(.cancelAction)
                Button(personal ? (sample == nil ? "Add Field Notes and start tour" : "Replay tour") : "Choose a library") {
                    store.showsGettingStarted = false
                    if personal {
                        store.startFieldNotesTour()
                    } else if store.libraries.isEmpty, store.noteDrafts.items.isEmpty {
                        store.selectSidebar(.allLibraries)
                        store.welcomeFlow.chooseAgain()
                    } else {
                        store.presentAddLibraryPanel()
                    }
                }
                .disabled(store.welcomeFlow.isPreparingSample).keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24).frame(width: 460)
    }
}

struct FieldNotesRecovery: ViewModifier {
    let store: AppStore

    func body(content: Content) -> some View {
        content.alert("Couldn’t open Field Notes", isPresented: Binding(
            get: { store.welcomeFlow.sampleRecovery != nil },
            set: { if !$0 { store.welcomeFlow.sampleRecovery = nil } }
        ), presenting: store.welcomeFlow.sampleRecovery) { url in
            if let library = store.sampleLibrary {
                Button("Hide Field Notes…") { store.libraryPendingRemoval = library }
            } else {
                Button("Make a Fresh Copy") { store.startFieldNotesTour(freshCopy: true) }
            }
            if FileManager.default.fileExists(atPath: url.path) {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            if store.sampleLibrary != nil {
                Text("Hide the sample, then open Help → Getting Started to try again. Your files will stay in place.")
            } else {
                Text("Neon Ink can make a fresh copy for the tour. The original folder and your edits will stay in place.")
            }
        }
    }
}
