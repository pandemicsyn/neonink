import Accessibility
import NeonInkCore
import NeonInkRendering
import SwiftUI

enum QuickOpenScope: Equatable {
    case automatic, local, all
}

struct QuickOpenMatches {
    let rows: [QuickOpenResult]
    let outsideCount: Int
    let isElsewhere: Bool
    let canExpand: Bool

    var sharedLibraryID: UUID? {
        guard let first = rows.first?.id.libraryID, rows.allSatisfy({ $0.id.libraryID == first }) else { return nil }
        return first
    }

    func selectedRow(preferred: DocumentID?) -> QuickOpenResult? {
        preferred.flatMap { id in rows.first { $0.id == id } } ?? rows.dropFirst(outsideCount).first
    }

    /// Only the explicit expansion button may lift a restriction. A disappearing
    /// item must never redirect Return to a different document mid-keystroke.
    func activationTarget(displayed: DocumentID?) -> DocumentID? {
        guard let displayed, rows.contains(where: { $0.id == displayed }) else { return nil }
        return displayed
    }

    init(query: String, scope: QuickOpenScope, library: UUID?, libraries: [LibraryRecord], catalog: [UUID: [DocumentItem]], locations: DocumentLocations? = nil) {
        let local = scope == .all ? nil : library
        let first = QuickOpenEngine.search(query: query, libraries: libraries, documentsByLibrary: catalog, scopeLibraryID: local)
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let canLookOutside = local != nil && libraries.contains { $0.id != local } && !needle.isEmpty
        canExpand = first.isEmpty && canLookOutside && scope == .local
        guard canLookOutside, scope == .automatic,
              !first.contains(where: { QuickOpenEngine.exactName($0.id.fileName.lowercased(), needle: needle) })
        else {
            rows = first
            outsideCount = 0
            isElsewhere = false
            return
        }
        let candidates = libraries.filter {
            $0.id != local && (first.isEmpty || locations?.mayContain(needle, in: $0.id) != false)
        }
        let outside = QuickOpenEngine.search(query: query, libraries: candidates,
                                             documentsByLibrary: catalog, scopeLibraryID: nil, exactNamesOnly: !first.isEmpty)
        rows = outside + first
        outsideCount = first.isEmpty ? 0 : outside.count
        isElsewhere = first.isEmpty && !outside.isEmpty
    }
}

/// Keep only this sheet’s latest search. The revision covers document metadata
/// and the location index without comparing entire catalogs on every arrow key.
@MainActor final class QuickOpenCache {
    private struct Library: Equatable {
        let id: UUID
        let name: String
    }

    private struct Key: Equatable {
        let query: String
        let scope: QuickOpenScope
        let library: UUID?
        let online: [Library]
        let revision: UInt64
    }

    private var cached: (key: Key, matches: QuickOpenMatches)?
    private(set) var computationCount = 0

    func matches(query: String, scope: QuickOpenScope, store: AppStore) -> QuickOpenMatches {
        let online = store.libraries.filter { !store.offlineLibraryIDs.contains($0.id) }
        let key = Key(query: query, scope: scope, library: store.documentScope.libraryID,
                      online: online.map { Library(id: $0.id, name: $0.displayName) },
                      revision: store.documentCatalogRevision)
        if let cached, cached.key == key { return cached.matches }

        let matches = QuickOpenMatches(query: query, scope: scope, library: key.library, libraries: online,
                                       catalog: store.documentsByLibrary, locations: store.documentLocations)
        computationCount += 1
        cached = (key, matches)
        return matches
    }
}

/// AppKit can retain a field's submit action across SwiftUI updates. Read
/// the live cursor when Return arrives, even if the query hasn't changed.
@MainActor @Observable final class QuickOpenCursor {
    var id: DocumentID?

    func move(by delta: Int, in matches: QuickOpenMatches) -> DocumentID? {
        guard let selected = matches.selectedRow(preferred: id),
              let index = matches.rows.firstIndex(where: { $0.id == selected.id }) else { return nil }
        let next = M2KeyboardNavigation.movedIndex(current: index, delta: delta, count: matches.rows.count)
        id = matches.rows[next].id
        return id
    }

    func submit(in matches: QuickOpenMatches, to store: AppStore) {
        guard let target = matches.activationTarget(displayed: id) else { return }
        store.isQuickOpenPresented = false
        store.openDocument(target)
    }
}

struct QuickOpenSheet: View {
    @Bindable var store: AppStore
    @State private var query = ""
    @State private var scope: QuickOpenScope = .automatic
    @State private var cursor = QuickOpenCursor()
    @State private var cache = QuickOpenCache()
    @FocusState private var isSearchFocused: Bool

    private var library: UUID? { store.documentScope.libraryID }
    private var matches: QuickOpenMatches {
        cache.matches(query: query, scope: scope, store: store)
    }

    var body: some View {
        let results = matches
        let rows = results.rows
        let selected = results.selectedRow(preferred: cursor.id)
        let crossLibrary = results.isElsewhere || library == nil || scope == .all
        let sharedLibrary = crossLibrary ? results.sharedLibraryID.map { store.libraryLabel(for: $0) } : nil
        let colors = store.activeColors
        let selectedLibrary = scope == .all ? nil : library.map { store.libraryLabel(for: $0) }
        let searchLocation = selectedLibrary ?? "All Libraries"
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Quick Open", text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($isSearchFocused)
                    .onSubmit { activate() }
                    .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                        guard let target = cursor.move(by: key.key == .upArrow ? -1 : 1, in: results) else { return .ignored }
                        let cloud = results.selectedRow(preferred: target)?.item.isCloudOnly == true ? ", in iCloud" : ""
                        AccessibilityNotification.Announcement("\(target.fileName), \(store.displayLocation(target))" + cloud).post()
                        return .handled
                    }
                Button("Cancel") { store.isQuickOpenPresented = false }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            HStack {
                if let library {
                    Menu {
                        Button(store.libraryLabel(for: library)) { scope = .local }
                        Button("All Libraries") { scope = .all }
                    } label: {
                        Label(searchLocation, systemImage: store.latestSnapshotsByLibrary[library]?.isICloudDrive == true ? "icloud" : "folder")
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 300, alignment: .leading)
                    .accessibilityLabel("Search in")
                    .accessibilityValue(searchLocation)
                } else if !store.libraries.isEmpty {
                    Label("All Libraries", systemImage: "books.vertical")
                }
                Spacer()
                if !rows.isEmpty { Text(rows.count == 1 ? "1 matching file" : "\(rows.count) matching files") }
            }
            .foregroundStyle(colors.mutedText.swiftUIColor)
            .font(.callout)
            .padding(.horizontal, 16).padding(.vertical, 9)

            if store.libraries.isEmpty {
                Button { chooseFolder() } label: {
                    Label("Choose a folder…", systemImage: "folder.badge.plus")
                        .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                        .background(colors.selection.swiftUIColor, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain).padding(.horizontal, 12)
                Spacer()
            } else if rows.isEmpty {
                Spacer()
                let emptyTitle = selectedLibrary.map { "No documents in “\($0)”" } ?? "No documents in your libraries"
                Text(query.isEmpty ? emptyTitle : "No matching names or paths")
                    .font(.headline)
                if results.canExpand {
                    Button("Search all libraries for “\(query)”") { scope = .all }
                        .buttonStyle(.borderedProminent).padding(.top, 8).lineLimit(2)
                } else if !query.isEmpty {
                    Button("Search text for “\(query)”") {
                        store.isQuickOpenPresented = false
                        store.replaceSearchQuery(query, scope: scope == .local ? library.map(FullTextSearchScope.library) : .allLibraries)
                    }.padding(.top, 8).lineLimit(2)
                }
                Spacer()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            if results.isElsewhere || sharedLibrary != nil {
                                Text([results.isElsewhere ? "Elsewhere" : nil, sharedLibrary].compactMap { $0 }.joined(separator: " · "))
                                    .font(.headline).padding(.leading, 10).accessibilityAddTraits(.isHeader)
                            }
                            if results.outsideCount > 0 {
                                Text("Exact filename elsewhere").font(.headline).padding(.leading, 10).accessibilityAddTraits(.isHeader)
                                ForEach(rows.prefix(results.outsideCount)) { row in
                                    resultRow(row, selected: row.id == selected?.id, showLibrary: true)
                                        .id(row.id)
                                }
                                Text(Self.localMatchesHeader(for: searchLocation)).font(.headline).padding(.leading, 10).accessibilityAddTraits(.isHeader)
                            }
                            ForEach(rows.dropFirst(results.outsideCount)) { row in
                                resultRow(row, selected: row.id == selected?.id, showLibrary: crossLibrary && sharedLibrary == nil)
                                    .id(row.id)
                            }
                        }
                        .padding(.horizontal, 10)
                    }
                    .onChange(of: selected?.id, initial: true) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
            Divider()
            if let selected {
                let id = selected.id
                Text("\(store.libraryLabel(for: id.libraryID)) › \(id.relativePath.replacingOccurrences(of: "/", with: " › "))")
                    .font(.callout).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14).background(colors.listBackground.swiftUIColor)
                Divider()
            }
            HStack {
                Text("Esc to return").foregroundStyle(colors.mutedText.swiftUIColor)
                Spacer()
                if let selected {
                    Button("Show in Finder") { store.revealInFinder(selected.id) }
                        .keyboardShortcut(.return, modifiers: [.command])
                    Button(selected.item.isCloudOnly ? "Download & Open" : "Open") { activate() }.buttonStyle(.borderedProminent)
                }
            }.padding(14)
        }
        .foregroundStyle(colors.text.swiftUIColor)
        .frame(width: 640, height: store.libraries.isEmpty ? 228 : 490)
        .background(colors.windowBackground.swiftUIColor)
        .onAppear { isSearchFocused = true }
        .onChange(of: selected?.id, initial: true) { _, id in
            if results.activationTarget(displayed: cursor.id) == nil { cursor.id = id }
        }
        .onChange(of: query) { _, _ in cursor.id = results.selectedRow(preferred: nil)?.id }
        .onChange(of: scope) { _, _ in
            cursor.id = results.selectedRow(preferred: nil)?.id
            isSearchFocused = true
        }
    }

    private func resultRow(_ row: QuickOpenResult, selected: Bool, showLibrary: Bool) -> some View {
        let colors = store.activeColors
        let location = store.documentLocations.location(row.id, library: showLibrary ? store.libraryLabel(for: row.id.libraryID) : nil)
        return Button { open(row.id) } label: {
            HStack(spacing: 10) {
                if row.id.format == .html { HTMLFileIcon() }
                else { Image(systemName: "doc.text").foregroundStyle(.secondary).accessibilityHidden(true) }
                VStack(alignment: .leading, spacing: 4) {
                    MatchedName(name: row.id.fileName, query: query).lineLimit(1).truncationMode(.middle)
                    if let path = QuickOpenPath.evidence(for: row, query: query, library: store.libraryLabel(for: row.id.libraryID)) {
                        Text(path).font(.callout).lineLimit(3).multilineTextAlignment(.leading)
                    } else if !location.isEmpty {
                        MatchedName(name: location, query: query)
                            .font(.callout).lineLimit(1)
                            .foregroundStyle(selected ? colors.text.swiftUIColor : colors.mutedText.swiftUIColor)
                    }
                }
                Spacer()
                if row.item.isCloudOnly {
                    Image(systemName: "icloud.and.arrow.down")
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .accessibilityHidden(true)
                } else if selected {
                    Image(systemName: "return").accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .contentShape(Rectangle())
            .background(selected ? colors.selection.swiftUIColor : .clear, in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(row.id.fileName), \(store.displayLocation(row.id)), \(row.id.relativePath)" + (row.item.isCloudOnly ? ", in iCloud" : ""))
        .accessibilityHint(row.item.isCloudOnly ? "Download and open" : "Open document in the reader")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .help(row.id.relativePath + (row.item.isCloudOnly ? " · Download from iCloud to open" : ""))
    }

    private func activate() {
        if store.libraries.isEmpty { chooseFolder(); return }
        cursor.submit(in: matches, to: store)
    }

    private func chooseFolder() {
        store.chooseFolderAfterQuickOpen = true
        store.isQuickOpenPresented = false
    }

    private func open(_ id: DocumentID) {
        store.isQuickOpenPresented = false
        store.openDocument(id)
    }

    static func localMatchesHeader(for location: String) -> String {
        "More matches in \(location)"
    }
}
