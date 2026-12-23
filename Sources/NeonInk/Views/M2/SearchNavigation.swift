import NeonInkCore
import SwiftUI

extension FocusedValues {
    @Entry var nameFilterActive: Bool?
}

struct SearchFieldCursor {
    let text: String
    let request: Int?
    let selection: TextSelection

    func selection(for query: String, request: Int?) -> TextSelection? {
        // Canonically equivalent spellings can have different index offsets.
        self.request == request && text.utf8.elementsEqual(query.utf8) ? selection : nil
    }
}

struct SearchCursor: Equatable {
    let match: String
    let document: DocumentID

    init(_ row: SearchResultRowItem) {
        match = row.id
        document = row.documentID
    }

    static func reconcile(_ cursor: Self?, with rows: [SearchResultRowItem]) -> Self? {
        if let cursor {
            if rows.contains(where: { $0.id == cursor.match && $0.documentID == cursor.document }) { return cursor }
            if let sameFile = rows.first(where: { $0.documentID == cursor.document }) { return Self(sameFile) }
        }
        return rows.first.map(Self.init)
    }
}

extension AppStore {
    var launchScope: FullTextSearchScope {
        selectedSidebar.libraryID.map(FullTextSearchScope.library) ?? .allLibraries
    }

    func startTextSearch(filterFocused: Bool) {
        if filterFocused, middlePane == .documents, !listFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            searchFilteredText()
        } else {
            selectSearch()
        }
    }

    func searchFilteredText() {
        replaceSearchQuery(listFilterQuery, scope: launchScope, selectAll: true)
    }

    /// Replacing the search from outside the field invalidates the old caret,
    /// even if the pane is already mounted or the requested text is identical.
    func replaceSearchQuery(_ value: String, scope: FullTextSearchScope?, selectAll: Bool = false) {
        searchQuery = value
        selectSearch(scope: scope)
        selectTransferredQuery = selectAll
        queryFocusRequest &+= 1
    }

    func closeSearch() {
        middlePane = searchOrigin
    }
}

struct FilterSearchAction: View {
    let store: AppStore
    @FocusedValue(\.nameFilterActive) private var filterActive
    @Environment(AppSceneCoordinator.self) private var coordinator: AppSceneCoordinator?

    var body: some View {
        let scope = store.selectedSidebar.libraryID.map { store.libraryLabel(for: $0) } ?? "All Libraries"
        Button {
            store.searchFilteredText()
            coordinator?.requestedPaneFocus = .search
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Search text").fontWeight(.semibold)
                    Spacer()
                    if filterActive == true { Text("⌥⌘F").fixedSize().accessibilityHidden(true) }
                }
                Text("“\(store.listFilterQuery)” · \(scope)").font(.callout).lineLimit(1).truncationMode(.middle)
            }.padding(.vertical, 5).frame(maxWidth: 270)
        }
        .buttonStyle(.borderedProminent)
        .accessibilityLabel("Search text for “\(store.listFilterQuery)” in \(scope)")
        .help("Search text in \(scope)")
    }
}
