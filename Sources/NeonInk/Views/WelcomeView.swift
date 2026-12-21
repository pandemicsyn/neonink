import AppKit
import MarkdownKit
import NeonInkCore
import SwiftUI

struct WelcomeView: View {
    let store: AppStore
    @FocusState private var chooseFocused: Bool
    @State private var showSample = false

    var body: some View {
        let colors = store.activeColors
        VStack(spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().frame(width: 92, height: 92).accessibilityHidden(true)
            Text("Open a folder you already use")
                .font(.largeTitle.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text("Read Markdown and HTML files where they live.\nAdding a folder leaves your files unchanged.")
                .multilineTextAlignment(.center).lineSpacing(4)
                .foregroundStyle(colors.mutedText.swiftUIColor)
            Button {
                store.presentAddLibraryPanel()
                chooseFocused = true
            } label: {
                Label("Choose Folder…", systemImage: "folder")
            }
            .buttonStyle(.borderedProminent).controlSize(.large)
            .keyboardShortcut(.defaultAction).focused($chooseFocused)
            .padding(.top, 12)
            Button("Explore a sample note") { showSample = true }.buttonStyle(.link)
            Divider().frame(width: 340).padding(.top, 30)
            Label("Agent access stays off until you enable it.", systemImage: "lock")
                .foregroundStyle(colors.mutedText.swiftUIColor)
            if let banner = store.statusBanner { Text(banner.message).frame(maxWidth: 440) }
        }
        .padding(34)
        .frame(minWidth: 500, maxWidth: .infinity, minHeight: 440, maxHeight: .infinity)
        .foregroundStyle(colors.text.swiftUIColor)
        .background(colors.readerBackground.swiftUIColor)
        .onAppear { chooseFocused = true }
        .sheet(isPresented: $showSample) { SampleNote(theme: store.activeThemeSnapshot) }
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
        .background(theme.colors.readerBackground.swiftUIColor)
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
