import NeonInkCore
import NeonInkRendering
import SwiftUI

/// Only these states move guidance from an empty list to the reader. A nil
/// value leaves the list in charge, including when a document stays open.
enum ReaderRestingState: Equatable {
    case quickOpen
    case emptyFolder(URL?)
    case noNames(String, partial: Bool)
    case noText(String, canBroaden: Bool)
    case caughtUp(reviewed: Int)
    case noChanges
    case noRecent(String?, canBroaden: Bool)
    case reconnect(UUID)
    case scanning
    case listGuidance(ReaderLandscapeScene)
    case unsaved(DocumentID)

    var scene: ReaderLandscapeScene? {
        switch self {
        case .quickOpen: .ridge
        case .emptyFolder: .clearing
        case .noNames, .noText: .search
        case .caughtUp: .lake
        case .noRecent, .noChanges: .pines
        case .scanning: .clearing
        case .listGuidance(let scene): scene
        case .reconnect, .unsaved: nil
        }
    }
}

extension AppStore {
    var documentListLocation: String {
        switch documentScope {
        case .allLibraries: "your libraries"
        case .favorites: "Favorites"
        case .collection: activeCollection?.name ?? "Collections"
        case .library(let id): "“\(libraryLabel(for: id))”"
        case .folder(_, let path): "“\(path)”"
        }
    }

    var restingReader: ReaderRestingState? {
        let candidates = middlePane == .documents ? selectedFolderLibraries : personalLibraries
        guard currentDocumentID == nil, loadedDocument == nil, !isPresentingWhatsNew,
              !isLoadingDocument, !isRenderingDocument, !hasPendingReaderOpen,
              !sourceEditor.isEditing,
              !candidates.isEmpty else { return nil }

        if sourceEditor.hasUnpersistedBuffer, let id = sourceEditor.unpersistedBufferDocumentID {
            return .unsaved(id)
        }

        switch middlePane {
        case .documents:
            if (selectedSidebar == .favorites || activeCollection != nil) && visibleDocuments.isEmpty { return .listGuidance(.clearing) }
            let selected = selectedSidebar.libraryID
            if let id = selected, offlineLibraryIDs.contains(id) { return .reconnect(id) }
            if !visibleDocuments.isEmpty { return .quickOpen }
            let scanning = candidates.contains { scanningLibraryIDs.contains($0.id) }
            let offline = candidates.first { offlineLibraryIDs.contains($0.id) }
            let query = listFilterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if !query.isEmpty { return .noNames(query, partial: scanning || offline != nil) }
            if scanning { return .scanning }
            if let offline { return .reconnect(offline.id) }
            if !unlistedFolderContexts.isEmpty { return .listGuidance(.clearing) }
            guard candidates.count == 1, let library = candidates.first else { return .emptyFolder(nil) }
            if case .folder(_, let path) = selectedSidebar {
                return .emptyFolder(library.rootURL.appendingPathComponent(path, isDirectory: true))
            }
            return .emptyFolder(library.rootURL)
        case .search:
            let state = FullTextSearchPresentation.emptyState(
                query: searchQuery, scope: searchScope, libraries: searchLibraryOptions, state: searchState
            )
            if case .noMatches(let broaden) = state {
                if offlineSearchLibraries != nil { return .listGuidance(.search) }
                if TagInput(searchQuery)?.isHash == false { return .listGuidance(.search) }
                let scope = FullTextSearchPresentation.resolvedScope(searchScope, availableLibraries: searchLibraryOptions)
                if let progress = indexingProgress(for: scope.libraryID), library(for: progress.libraryID)?.isSample == false { return .listGuidance(.search) }
                return .noText(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines), canBroaden: broaden)
            }
            switch state {
            case nil: return .quickOpen
            case .idle, .indexing, .searching: return .listGuidance(.search)
            default: return nil
            }
        case .reviewInbox:
            guard reviewStoreErrorMessage == nil else { return nil }
            let scope = FullTextSearchPresentation.resolvedScope(reviewInboxScope, availableLibraries: searchLibraryOptions)
            // Partial results must never imply that offline libraries are clear.
            let scoped = candidates.filter { scope.libraryID == nil || $0.id == scope.libraryID }
            guard !scoped.contains(where: { offlineLibraryIDs.contains($0.id) }) else { return nil }
            let scanning = scoped.contains { scanningLibraryIDs.contains($0.id) }
            if isRefreshingReviewInbox || scanning { return .listGuidance(.lake) }
            let state = ReviewInboxPresentation.emptyState(
                hasConnectedLibraries: true, baselineEstablished: reviewBaselineEstablished,
                allEntries: reviewInboxEntries,
                visibleEntries: ReviewInboxPresentation.filteredEntries(reviewInboxEntries, filter: reviewInboxFilter, scopeLibraryID: scope.libraryID),
                filter: reviewInboxFilter, scopeLibraryID: scope.libraryID
            )
            switch state {
            case .awaitingBaseline: return .listGuidance(.lake)
            case .emptyInbox: return .caughtUp(reviewed: 0)
            case .allCaughtUp(let count): return .caughtUp(reviewed: count)
            case nil: return .quickOpen
            default: return nil
            }
        case .recentlyChanged:
            let state = RecentlyChangedPresentation.emptyState(
                libraries: searchLibraryOptions, scope: recentChanges.scope, visibleItems: recentFeed,
                scanningLibraryIDs: scanningLibraryIDs, isLoading: recentChanges.isLoading,
                showOnlyChangesSinceReading: showOnlyChangesSinceReading
            )
            switch state {
            case .scanning, .loading: return .listGuidance(.pines)
            case .noNewChanges: return .noChanges
            case .noDocuments(let name, let broaden): return .noRecent(name, canBroaden: broaden)
            case nil: return .quickOpen
            default: return nil
            }
        }
    }
}

struct ReaderRestingView: View {
    let store: AppStore
    let state: ReaderRestingState
    @Environment(AppSceneCoordinator.self) private var coordinator: AppSceneCoordinator?

    var body: some View {
        ZStack {
            if let scene = state.scene {
                ReaderLandscape(store: store, scene: scene)
            }
            VStack(spacing: 12) {
                content
            }
            .foregroundStyle(store.activeColors.text.swiftUIColor)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 360)
            .padding(20)
            .padding(.bottom, 72)
        }
    }

    @ViewBuilder private var content: some View {
        switch state {
        case .quickOpen:
            if store.middlePane == .documents,
               let id = DocumentListView.selection(in: store.visibleDocuments, preferred: store.documentsCursor) {
                VStack(spacing: 5) {
                    if id.format == .html { HTMLFileIcon() }
                    Text(id.fileName).font(.title2.weight(.semibold)).lineLimit(2).truncationMode(.middle)
                        .accessibilityAddTraits(.isHeader)
                    Text(store.libraryLabel(for: id.libraryID) + " / " + id.relativePath)
                        .foregroundStyle(store.activeColors.mutedText.swiftUIColor)
                        .lineLimit(3).truncationMode(.middle).help(id.relativePath)
                }
                let eligible = store.itemFeedback.filterFocused || store.focusedLibraryItem?.id == id
                Button(eligible ? "Open   ↩" : "Open") { store.openDocument(id) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .accessibilityLabel("Open \(id.relativePath)")
            }
            HStack {
                if store.middlePane == .documents, store.canBeginCreation {
                    Button("New Note   ⌘N") { store.beginCreation(.note) }
                        .disabled(store.creation != nil).accessibilityLabel("New Note")
                }
                Button("Quick Open   ⌘K") { store.quickOpen() }
                    .accessibilityLabel("Quick Open")
            }
        case .emptyFolder(.some):
            EmptyView()
        case .emptyFolder(nil):
            Text("No Markdown or HTML files in \(store.documentListLocation)")
                .font(.title2).accessibilityAddTraits(.isHeader).lineLimit(3)
            if store.canBeginCreation {
                HStack {
                    Button("New Note") { store.beginCreation(.note) }.buttonStyle(.borderedProminent)
                    Button("New Folder") { store.beginCreation(.folder) }
                }
                .disabled(store.creation != nil)
            }
            Button("Add Library…") { store.presentAddLibraryPanel() }
        case .noNames(let query, let partial):
            Text("No names or paths match “\(query)”").font(.title2).accessibilityAddTraits(.isHeader).lineLimit(3)
            if partial { Text("Some folders are offline or still being checked.") }
            FilterSearchAction(store: store)
        case .noText(let query, let broaden):
            Text(FullTextSearchView.noMatchesTitle(for: query)).font(.title2).accessibilityAddTraits(.isHeader).lineLimit(3)
            Button("Clear Search") {
                store.updateSearchQuery("")
                coordinator?.requestedPaneFocus = .search
            }
            if broaden {
                Button("Search All Libraries") { store.updateSearchScope(.allLibraries) }
            }
        case .caughtUp(let reviewed):
            if reviewed > 0 {
                let name = store.reviewInboxScope.libraryID.map { store.libraryLabel(for: $0) }
                Text("All caught up").font(.title2).accessibilityAddTraits(.isHeader)
                Text(name.map { "Nothing is waiting for review in “\($0)”." } ?? "Nothing needs your review right now.")
                Button("View Reviewed") { store.reviewInboxFilter = .reviewed }
            } else {
                Text("Your Inbox is empty").font(.title2).accessibilityAddTraits(.isHeader)
                Text("Review requests from your agents appear here. Your own edits stay out of the Inbox.")
            }
        case .noChanges:
            Text("No new changes").font(.title2).accessibilityAddTraits(.isHeader)
            Text("When a file changes after you’ve read it, you’ll see it here.")
            Button("Show All Changes") { store.showOnlyChangesSinceReading = false }
        case .noRecent(let name, let broaden):
            Text("No changes yet").font(.title2).accessibilityAddTraits(.isHeader)
            Text(name.map { "Markdown and HTML files in “\($0)” will appear here." }
                ?? "Markdown and HTML files in your connected libraries will appear here.")
            if broaden {
                Button("Show All Libraries") { store.recentChanges.scope = .allLibraries }
            } else {
                Button("Browse Libraries") { store.selectSidebar(.allLibraries) }
            }
        case .reconnect(let id):
            Text("“\(store.libraryLabel(for: id))” is offline").font(.title2).accessibilityAddTraits(.isHeader)
            if let library = store.library(for: id) {
                Text(library.rootPath).lineLimit(2).truncationMode(.middle).help(library.rootPath)
            }
            if let offline = store.offlineLibraries(in: id) {
                Text(offline.guidance)
                OfflineLibraryActions(store: store, libraries: offline)
            }
        case .unsaved(let id):
            Text("Unsaved edits").font(.title2).accessibilityAddTraits(.isHeader)
            Text("Your changes to “\(id.fileName)” are still in memory. Return to the editor to save them.")
            Button("Return to Editor") { _ = store.sourceEditor.recoverUnpersistedBuffer() }
        case .listGuidance:
            EmptyView()
        case .scanning:
            ProgressView("Looking for notes…")
        }
    }
}
