import Accessibility
import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

/// A bounded, inert preview. Don't resolve embeds or make links actionable
/// while editing a recipe.
struct SavedCommandPreview: View {
    let output: String
    let markdown: Bool
    let colors: ThemePaletteColors
    var sourceLink: String?
    var sourceName: String?

    var body: some View {
        let lines = output.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let excerpt = lines.prefix(12).map { line in
            let text = line.prefix(300) + (line.count > 300 ? "…" : "")
            // The note preview needs a space to recognize an empty quoted line.
            return !markdown && text == ">" ? "> " : String(text)
        }.joined(separator: "\n")
        VStack(alignment: .leading, spacing: 5) {
            if markdown {
                Text(verbatim: excerpt).font(.system(.body, design: .monospaced))
            } else {
                QuickOpenNotePreview(markdown: excerpt, sourceLink: lines.count <= 12 ? sourceLink : nil, sourceName: sourceName)
            }
            if lines.count > 12 { Text("…").accessibilityLabel("Preview shortened") }
        }
        .textSelection(.enabled).lineSpacing(3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding().background(colors.readerBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 10))
    }
}

struct SavedDestinationPicker: View {
    let app: AppStore
    let colors: ThemePaletteColors
    let cancel: () -> Void
    let choose: (SavedCommandDestination) -> Void
    private static let unavailableMessage = "This note is unavailable or has changed. Choose another note or try again after the library updates."

    @State private var query = ""
    @State private var unavailable = false
    @State private var selection: DocumentID?

    private var matches: [DocumentID] { Self.matches(in: app, query: query) }

    static func matches(in app: AppStore, query: String) -> [DocumentID] {
        var results: [DocumentID] = []
        for library in app.personalLibraries where !app.offlineLibraryIDs.contains(library.id) {
            let all = query.isEmpty || app.libraryLabel(for: library.id).localizedStandardContains(query)
            for item in app.documentsByLibrary[library.id] ?? [] where item.format == .markdown && !item.isCloudOnly {
                if all || item.relativePath.localizedStandardContains(query) || item.title.localizedStandardContains(query) {
                    results.append(item.id)
                    if results.count == 61 { return results }
                }
            }
        }
        return results
    }

    var body: some View {
        let results = matches
        let visible = results.prefix(60)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                SavedCommandSearchField(placeholder: "Find a Markdown note", text: Binding(get: { query }, set: {
                    query = $0
                    selection = matches.first
                    unavailable = false
                }), move: { step in
                    let notes = matches.prefix(60)
                    guard !notes.isEmpty else { return }
                    let index = selection.flatMap { notes.firstIndex(of: $0) } ?? -1
                    let id = notes[max(0, min(notes.count - 1, index + step))]
                    selection = id
                    unavailable = false
                    AccessibilityNotification.Announcement(app.libraryLabel(for: id.libraryID) + ", " + id.relativePath).post()
                }, submit: {
                    // A scan can add a row ahead of the one just announced.
                    // Don't choose a different note when someone presses Return.
                    if let selection, matches.prefix(60).contains(selection) { select(selection) }
                }, cancel: cancel)
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
            }.padding()
            if unavailable {
                Text(Self.unavailableMessage).padding([.horizontal, .bottom])
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        if results.isEmpty { Text("No matching notes on this Mac. Offline notes and notes still in iCloud don’t appear here.") }
                        ForEach(visible) { id in
                            Button { select(id) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(id.fileName).font(.headline)
                                    Text(app.libraryLabel(for: id.libraryID) + " › " + id.relativePath)
                                        .foregroundStyle(colors.mutedText.swiftUIColor).font(.callout)
                                }
                                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                                .background(selection == id ? colors.selection.swiftUIColor : .clear, in: RoundedRectangle(cornerRadius: 8))
                                .contentShape(Rectangle())
                            }.buttonStyle(.plain).id(id)
                                .accessibilityAddTraits(selection == id ? .isSelected : [])
                        }
                        if results.count > 60 { Text("Keep typing to narrow the list.") }
                    }.padding()
                }
                .onChange(of: selection) { _, next in if let next { proxy.scrollTo(next) } }
                .onChange(of: visible) {
                    guard let selection, !visible.contains(selection) else { return }
                    self.selection = nil
                    unavailable = true
                    AccessibilityNotification.Announcement(Self.unavailableMessage).post()
                }
            }
        }.onAppear { selection = matches.first }
    }

    private func select(_ id: DocumentID) {
        guard app.library(for: id.libraryID)?.isSample == false, let destination = app.savedCommandDestination(for: id) else {
            unavailable = true
            AccessibilityNotification.Announcement(Self.unavailableMessage).post()
            return
        }
        choose(destination)
    }
}
