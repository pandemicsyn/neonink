import Accessibility
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct QuickOpenSheet: View {
    let catalog: () -> QuickOpenCatalog
    let colors: ThemePaletteColors
    let libraryLabel: (UUID) -> String
    let displayLocation: (DocumentID) -> String
    let isCloudLibrary: (UUID) -> Bool
    let cancel: () -> Void
    let chooseFolder: () -> Void
    let searchText: (String, FullTextSearchScope?) -> Void
    let reveal: (DocumentID) -> Void
    let open: (DocumentID) -> Void
    @State private var search = QuickOpenStore()
    @FocusState private var isSearchFocused: Bool

    private var library: UUID? { catalog().libraryID }
    private var matches: QuickOpenMatches {
        search.matches(in: catalog())
    }

    var body: some View {
        let results = matches
        let rows = results.rows
        let selected = results.selectedRow(preferred: search.id)
        let crossLibrary = results.isElsewhere || library == nil || search.scope == .all
        let sharedLibrary = crossLibrary ? results.sharedLibraryID.map { libraryLabel($0) } : nil
        let selectedLibrary = search.scope == .all ? nil : library.map { libraryLabel($0) }
        let searchLocation = selectedLibrary ?? "All Libraries"
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Quick Open", text: $search.query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($isSearchFocused)
                    .onSubmit { activate() }
                    .onKeyPress(keys: [.upArrow, .downArrow]) { key in
                        guard let target = search.move(by: key.key == .upArrow ? -1 : 1, in: results) else { return .ignored }
                        let cloud = results.selectedRow(preferred: target)?.item.isCloudOnly == true ? ", in iCloud" : ""
                        AccessibilityNotification.Announcement("\(target.fileName), \(displayLocation(target))" + cloud).post()
                        return .handled
                    }
                Button("Cancel") { cancel() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            HStack {
                if let library {
                    Menu {
                        Button(libraryLabel(library)) { search.scope = .local }
                        Button("All Libraries") { search.scope = .all }
                    } label: {
                        Label(searchLocation, systemImage: search.scope.symbol(isCloud: isCloudLibrary(library)))
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 300, alignment: .leading)
                    .accessibilityLabel("Search in")
                    .accessibilityValue(searchLocation)
                } else if !catalog().libraries.isEmpty {
                    Label("All Libraries", systemImage: "books.vertical")
                }
                Spacer()
                if !rows.isEmpty { Text(rows.count == 1 ? "1 matching file" : "\(rows.count) matching files") }
            }
            .foregroundStyle(colors.mutedText.swiftUIColor)
            .font(.callout)
            .padding(.horizontal, 16).padding(.vertical, 9)

            if catalog().libraries.isEmpty {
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
                Text(search.query.isEmpty ? emptyTitle : "No matching names or paths")
                    .font(.headline)
                if results.canExpand {
                    Button("Search all libraries for “\(search.query)”") { search.scope = .all }
                        .buttonStyle(.borderedProminent).padding(.top, 8).lineLimit(2)
                } else if !search.query.isEmpty {
                    Button("Search text for “\(search.query)”") {
                        cancel()
                        searchText(search.query, search.scope == .local ? library.map(FullTextSearchScope.library) : .allLibraries)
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
                Text("\(libraryLabel(id.libraryID)) › \(id.relativePath.replacingOccurrences(of: "/", with: " › "))")
                    .font(.callout).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14).background(colors.listBackground.swiftUIColor)
                Divider()
            }
            HStack {
                Text("Esc to return").foregroundStyle(colors.mutedText.swiftUIColor)
                Spacer()
                if let selected {
                    Button("Show in Finder") { reveal(selected.id) }
                        .keyboardShortcut(.return, modifiers: [.command])
                    Button(selected.item.isCloudOnly ? "Download & Open" : "Open") { activate() }.buttonStyle(.borderedProminent)
                }
            }.padding(14)
        }
        .foregroundStyle(colors.text.swiftUIColor)
        .frame(width: 640, height: catalog().libraries.isEmpty ? 228 : 490)
        .background(colors.windowBackground.swiftUIColor)
        .onAppear { isSearchFocused = true }
        .onChange(of: selected?.id, initial: true) { _, id in
            if results.activationTarget(displayed: search.id) == nil { search.id = id }
        }
        .onChange(of: search.query) { _, _ in search.id = results.selectedRow(preferred: nil)?.id }
        .onChange(of: search.scope) { _, _ in
            search.id = results.selectedRow(preferred: nil)?.id
            isSearchFocused = true
        }
    }

    private func resultRow(_ row: QuickOpenResult, selected: Bool, showLibrary: Bool) -> some View {
        let location = catalog().documentLocations.location(row.id, library: showLibrary ? libraryLabel(row.id.libraryID) : nil)
        return Button { open(row.id) } label: {
            HStack(spacing: 10) {
                if row.id.format == .html { HTMLFileIcon() }
                else { Image(systemName: "doc.text").foregroundStyle(.secondary).accessibilityHidden(true) }
                VStack(alignment: .leading, spacing: 4) {
                    MatchedName(name: row.id.fileName, query: search.query).lineLimit(1).truncationMode(.middle)
                    if let path = QuickOpenPath.evidence(for: row, query: search.query, library: libraryLabel(row.id.libraryID)) {
                        Text(path).font(.callout).lineLimit(3).multilineTextAlignment(.leading)
                    } else if !location.isEmpty {
                        MatchedName(name: location, query: search.query)
                            .font(.callout).lineLimit(1).truncationMode(.middle)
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
        .accessibilityLabel("\(row.id.fileName), \(displayLocation(row.id)), \(row.id.relativePath)" + (row.item.isCloudOnly ? ", in iCloud" : ""))
        .accessibilityHint(row.item.isCloudOnly ? "Download and open" : "Open document in the reader")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        .help(row.id.relativePath + (row.item.isCloudOnly ? " · Download from iCloud to open" : ""))
    }

    private func activate() {
        if catalog().libraries.isEmpty { chooseFolder(); return }
        search.submit(in: matches, open: open)
    }

    static func localMatchesHeader(for location: String) -> String {
        "More matches in \(location)"
    }
}
