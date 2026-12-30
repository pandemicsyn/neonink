import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class WorkspaceNavigationTests: XCTestCase {
    private let field = LibraryRecord(displayName: "Field Notes", rootPath: "/Field")
    private let studio = LibraryRecord(displayName: "Studio", rootPath: "/Studio")

    private func file(_ path: String, in library: LibraryRecord? = nil, title: String = "A repeated heading",
                      isCloudOnly: Bool = false) -> DocumentItem {
        let id = DocumentID(libraryID: (library ?? field).id, relativePath: path)
        return DocumentItem(id: id, title: title, fileName: id.fileName, relativePath: path,
                            directoryPath: id.directoryPath, format: id.format, fileSize: 0, modifiedAt: nil, isCloudOnly: isCloudOnly)
    }

    private func makeStore() throws -> AppStore {
        let folder = try makeTempDirectory()
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return AppStore(persistence: PersistenceStore(fileURL: folder.appendingPathComponent("state.json")), autoLaunchRestore: false)
    }

    func testSearchGuidanceFitsMinimumWindowHeight() throws {
        let store = try makeStore()
        for name in ["Field Notes", String(repeating: "Long library name ", count: 12)] {
            var library = field
            library.displayName = name
            store.libraries = [library]
            let search = FullTextSearchView(
                query: .constant(""), scope: .constant(.library(field.id)),
                libraries: [SearchLibraryOption(id: field.id, displayName: name)],
                state: .idle, colors: store.activeColors, onOpenResult: { _ in }, onDismiss: {}
            )
            // The store adds Save Collection beside the library, as in the app.
            let host = NSHostingController(rootView: search.environment(store))
            let narrow = host.sizeThatFits(in: NSSize(width: 260, height: 540))
            XCTAssertLessThanOrEqual(narrow.width, 260, name)
            XCTAssertLessThanOrEqual(narrow.height, 540, name)
            let minimum = host.sizeThatFits(in: .zero)
            XCTAssertLessThanOrEqual(minimum.height, 540, "Search must leave room for the title bar in a 600-point window.")
        }
    }

    func testSidebarSpokenDocumentCounts() {
        XCTAssertEqual(SidebarView.documentCountLabel(0), "0 documents")
        XCTAssertEqual(SidebarView.documentCountLabel(1), "1 document")
        XCTAssertEqual(SidebarView.documentCountLabel(42), "42 documents")
    }

    func testReaderDefersToOpeningAndOfflineStates() throws {
        let store = try makeStore()
        XCTAssertNil(store.restingReader)
        store.libraries = [field]
        store.selectedSidebar = .allLibraries
        XCTAssertEqual(store.documentListLocation, "your libraries")
        store.selectedSidebar = .library(field.id)
        XCTAssertEqual(store.documentListLocation, "“Field Notes”")
        store.selectedSidebar = .folder(libraryID: field.id, relativePath: "Trips")
        XCTAssertEqual(store.documentListLocation, "“Trips”")
        XCTAssertEqual(store.restingReader, .emptyFolder(field.rootURL.appendingPathComponent("Trips", isDirectory: true)))
        store.scanningLibraryIDs = [field.id]
        XCTAssertEqual(store.restingReader, .scanning)
        store.scanningLibraryIDs = []
        store.offlineLibraryIDs = [field.id]
        XCTAssertEqual(store.restingReader, .reconnect(field.id))
        store.offlineLibraryIDs = []
        let note = file("Trips/Aurora.md")
        store.documentsByLibrary[field.id] = [note]
        XCTAssertEqual(store.restingReader, .quickOpen)
        store.offlineLibraryIDs = [field.id]
        XCTAssertEqual(store.restingReader, .reconnect(field.id))
        store.offlineLibraryIDs = []
        store.statusBanner = StatusBanner(kind: .warning, message: "Try again")
        XCTAssertEqual(store.restingReader, .quickOpen)
        store.statusBanner = nil
        store.isLoadingDocument = true
        XCTAssertNil(store.restingReader)
        store.isLoadingDocument = false
        store.currentDocumentID = note.id
        for pane in [WorkspaceMiddlePane.documents, .search, .recentlyChanged, .reviewInbox] {
            store.middlePane = pane
            XCTAssertNil(store.restingReader)
            XCTAssertEqual(store.currentDocumentID, note.id)
        }
    }

    func testRestingReaderSeparatesSearchFromTheNameFilter() throws {
        let store = try makeStore()
        store.libraries = [field, studio]
        store.listFilterQuery = " Ice "
        XCTAssertEqual(store.restingReader, .noNames("Ice", partial: false))
        store.offlineLibraryIDs = [field.id]
        XCTAssertEqual(store.restingReader, .noNames("Ice", partial: true))
        store.offlineLibraryIDs = []
        store.scanningLibraryIDs = [studio.id]
        XCTAssertEqual(store.restingReader, .noNames("Ice", partial: true))
        store.scanningLibraryIDs = []
        store.middlePane = .search
        store.searchScope = .library(studio.id)
        store.searchQuery = "green"
        store.searchState = .indexing(progress: 0.5, message: nil)
        XCTAssertEqual(store.restingReader, .listGuidance(.search))
        store.searchState = .searching
        XCTAssertEqual(store.restingReader, .listGuidance(.search))
        store.searchState = .error("Try again")
        XCTAssertNil(store.restingReader)
        store.searchState = .results([])
        XCTAssertEqual(store.restingReader, .noText("green", canBroaden: true))
        store.offlineLibraryIDs = [studio.id]
        XCTAssertEqual(store.offlineSearchLibraries?.single?.id, studio.id)
        XCTAssertEqual(store.restingReader, .listGuidance(.search))
        store.searchScope = .allLibraries
        XCTAssertNil(store.offlineSearchLibraries)
        XCTAssertEqual(store.restingReader, .noText("green", canBroaden: false))
        store.offlineLibraryIDs.insert(field.id)
        XCTAssertEqual(store.offlineSearchLibraries?.items.count, 2)
        XCTAssertEqual(store.restingReader, .listGuidance(.search))
        store.offlineLibraryIDs = []
        store.updateSearchQuery("")
        XCTAssertEqual(store.restingReader, .listGuidance(.search))
        store.middlePane = .documents
        XCTAssertEqual(store.restingReader, .noNames("Ice", partial: false))
    }

    func testReaderOnlyCelebratesAConfirmedClearInbox() throws {
        let store = try makeStore()
        store.libraries = [field]
        store.middlePane = .reviewInbox
        XCTAssertEqual(store.restingReader, .listGuidance(.lake))
        store.reviewBaselineEstablished = true
        XCTAssertEqual(store.restingReader, .caughtUp(reviewed: 0))
        store.isRefreshingReviewInbox = true
        XCTAssertEqual(store.restingReader, .listGuidance(.lake))
        store.isRefreshingReviewInbox = false
        store.offlineLibraryIDs = [field.id]
        XCTAssertNil(store.restingReader)
        store.offlineLibraryIDs = []
        store.reviewStoreErrorMessage = "Unavailable"
        XCTAssertNil(store.restingReader)
        store.reviewStoreErrorMessage = nil
        store.reviewInboxEntries = [
            ReviewInboxRowItem(documentID: file("Trip.md").id, title: "Trip", libraryName: field.displayName,
                               target: .init(revision: "current", revisionGeneration: 1, submittedGeneration: 1),
                               readState: .read, reviewState: .needsReview, isReviewRequested: true)
        ]
        store.reviewInboxFilter = .unread
        XCTAssertNil(store.restingReader)
        store.reviewInboxFilter = .needsReview
        XCTAssertEqual(store.restingReader, .quickOpen)
    }

    func testReaderNamesTheActiveChangeFilter() throws {
        let store = try makeStore()
        store.libraries = [field]
        store.middlePane = .recentlyChanged
        store.showOnlyChangesSinceReading = true
        XCTAssertEqual(store.restingReader, .noChanges)
        store.showOnlyChangesSinceReading = false
        XCTAssertEqual(store.restingReader, .noRecent(nil, canBroaden: false))
        store.scanningLibraryIDs = [field.id]
        XCTAssertEqual(store.restingReader, .listGuidance(.pines))
    }

    func testLocationsRespectFolderBoundariesBeforeCombiningMarks() {
        let child = "\u{0301}Iceland"
        let trip = file("Trips/\(child)/Aurora.md")
        let journal = file("Journal/\(child)/Aurora.md")
        XCTAssertEqual(DocumentLocations().subtitle(trip.id), child)

        let locations = DocumentLocations([field.id: [trip, journal]])
        XCTAssertEqual(locations.location(trip.id), "Trips")
        XCTAssertEqual(locations.location(journal.id), "Journal")
    }

    func testLocationUpdatesMatchAFullRebuild() {
        let books = LibraryRecord(displayName: "Books", rootPath: "/tmp/Books"), other = books.id
        let paths = ["A/Plan.md", "B/Plan.md", "B/Plan.markdown", "Only.md"]
        let here = paths.map { file($0) }, there = paths.map { file($0, in: books) }
        let steps: [[UUID: [DocumentItem]]] = [
            [:], [field.id: here], [field.id: here, other: there], [field.id: [here[0], here[3]], other: there],
            [field.id: here, other: [there[1]]], [other: there], [field.id: []], [:]
        ]
        var updated = DocumentLocations()
        for (old, new) in zip(steps, steps.dropFirst()) {
            updated.update(from: old, to: new)
            let rebuilt = DocumentLocations(new)
            for document in here + there {
                XCTAssertEqual(updated.title(document.id), rebuilt.title(document.id))
                XCTAssertEqual(updated.location(document.id), rebuilt.location(document.id))
                for name in ["plan", "only", "plan.md"] {
                    XCTAssertEqual(updated.mayContain(name, in: document.id.libraryID), rebuilt.mayContain(name, in: document.id.libraryID))
                }
            }
        }
    }

    func testIdentityKeepsDistinctAncestorWithRepeatedTailsAndSameStem() throws {
        let trips = ["Northern Iceland", "Southern Iceland", "East Greenland", "West Greenland"]
        let files = trips.map { file("Expeditions/2027/\($0)/Internal/Field team/Photography/Equipment.md") }
        let store = try makeStore()
        store.libraries = [field]
        store.documentsByLibrary[field.id] = Array(files.prefix(3))
        store.documentsByLibrary[field.id]?.append(files[3])
        for (trip, item) in zip(trips, files) {
            XCTAssertEqual(store.documentLocations.location(item.id), trip)
            XCTAssertEqual(store.displayLocation(item.id), "Field Notes › \(trip)")
            XCTAssertEqual(store.documentLocations.breadcrumbs(item.id, library: "Field Notes"), [
                "Field Notes › Expeditions › 2027 › \(trip) › Internal › Field team › Photography", "Field Notes › \(trip)", trip
            ])
        }
        store.listFilterQuery = "Northern"
        XCTAssertEqual(store.visibleDocuments.map(\.id), [files[0].id])
        XCTAssertTrue(store.displayLocation(files[0].id).contains("Northern Iceland"))

        let html = file("Exposure.html")
        let markdown = file("Exposure.md")
        store.documentsByLibrary[field.id] = [html, markdown]
        XCTAssertNotEqual(store.documentLocations.title(html.id), store.documentLocations.title(markdown.id))
        XCTAssertEqual(store.documentLocations.subtitle(html.id), "Library root · HTML")
        XCTAssertEqual(store.displayLocation(markdown.id), "Field Notes")
        XCTAssertEqual(store.documentLocations.breadcrumbs(markdown.id, library: "Field Notes"), ["Field Notes"])
        store.documentsByLibrary[field.id] = [html]
        XCTAssertEqual(store.documentLocations.subtitle(html.id), "HTML")
        let nested = file("Iceland/Map.htm")
        XCTAssertEqual(store.documentLocations.subtitle(nested.id), "Iceland · HTML")
        XCTAssertEqual(store.documentLocations.subtitle(nested.id, library: "Field Notes"), "Field Notes › Iceland · HTML")
        XCTAssertEqual(store.documentLocations.title(html.id), "Exposure")
        XCTAssertEqual(store.documentLocations.subtitle(file("Iceland/Aurora.md").id), "Iceland")
    }

    func testHTMLFileIconAndAccessibilityLabel() {
        let symbol = M2FormatIcons.systemImage(for: .html)
        XCTAssertEqual(symbol, "chevron.left.forwardslash.chevron.right")
        XCTAssertNotNil(NSImage(systemSymbolName: symbol, accessibilityDescription: nil))
        XCTAssertEqual(M2FormatIcons.accessibleDescription(for: .html), "HTML file")
    }

    func testQuickOpenReusesMatchesWhileMovingAndRevalidatesOnSubmit() throws {
        let store = try makeStore()
        let local = file("Prints draft.md")
        let other = file("Prints.md", in: studio)
        store.libraries = [field, studio]
        store.selectedSidebar = .library(field.id)
        store.documentsByLibrary = [field.id: [local], studio.id: [other]]
        store.quickOpen()
        let cache = QuickOpenCache()
        let cursor = QuickOpenStore(cache: cache)
        cursor.query = "Prints"
        func results() -> QuickOpenMatches {
            cache.matches(query: "Prints", scope: .automatic, catalog: store.quickOpenCatalog)
        }
        cursor.selection = cursor.list(in: store).first
        XCTAssertEqual(cursor.selection, .open(local.id))
        let submit = {
            cursor.submit(in: cursor.list(in: store)) { action in
                guard case let .open(id) = action else { return XCTFail("Don’t run another action.") }
                store.openQuickOpenResult(id)
            }
        }
        for _ in 0..<20 {
            XCTAssertEqual(cursor.move(by: -1, in: cursor.list(in: store)), .open(other.id))
            XCTAssertEqual(cursor.move(by: 1, in: cursor.list(in: store)), .open(local.id))
        }
        XCTAssertEqual(cache.computationCount, 1)

        store.documentsByLibrary[field.id] = [file("Archive.md")]
        submit()
        XCTAssertTrue(store.isQuickOpenPresented)
        XCTAssertNil(store.currentDocumentID)
        XCTAssertTrue(results().isElsewhere)
        XCTAssertEqual(results().rows.map(\.id), [other.id])
        XCTAssertEqual(cache.computationCount, 2)
    }

    func testQuickOpenCacheTracksScopeQueryAndConnectedLibraryNames() throws {
        let store = try makeStore()
        store.libraries = [field, studio]
        store.selectedSidebar = .library(field.id)
        let other = file("Prints.md", in: studio)
        store.documentsByLibrary = [field.id: [file("Aurora.md")], studio.id: [other]]
        let cache = QuickOpenCache()
        func results(_ query: String, _ scope: QuickOpenScope = .local) -> QuickOpenMatches {
            cache.matches(query: query, scope: scope, catalog: store.quickOpenCatalog)
        }
        XCTAssertTrue(results("Prints").canExpand)
        XCTAssertTrue(results("Prints").rows.isEmpty)
        XCTAssertEqual(cache.computationCount, 1)
        XCTAssertTrue(results("Prints", .automatic).isElsewhere)
        XCTAssertEqual(results("Prints", .all).rows.first?.id, other.id)
        XCTAssertEqual(cache.computationCount, 3)
        XCTAssertTrue(results("Studio").rows.isEmpty)
        store.selectedSidebar = .library(studio.id)
        XCTAssertEqual(results("Studio").rows.first?.id, other.id)
        XCTAssertEqual(cache.computationCount, 5)
        store.libraries[1].displayName = "Gallery"
        XCTAssertTrue(results("Studio").rows.isEmpty)
        XCTAssertEqual(results("Gallery").rows.first?.libraryName, "Gallery")
        store.offlineLibraryIDs.insert(studio.id)
        XCTAssertTrue(results("Gallery").rows.isEmpty)
        store.offlineLibraryIDs.remove(studio.id)
        XCTAssertEqual(results("Gallery").rows.first?.id, other.id)
        XCTAssertEqual(cache.computationCount, 9)
    }

    func testQuickOpenEmptyQueryTracksLibraryOrderAndCloudAvailability() throws {
        let store = try makeStore()
        let local = file("Aurora.md")
        let other = file("Prints.md", in: studio)
        store.libraries = [field, studio]
        store.documentsByLibrary = [field.id: [local], studio.id: [other]]
        let cache = QuickOpenCache()
        func results() -> QuickOpenMatches {
            cache.matches(query: "", scope: .all, catalog: store.quickOpenCatalog)
        }
        XCTAssertEqual(results().rows.map(\.id), [local.id, other.id])
        store.libraries.reverse()
        XCTAssertEqual(results().rows.map(\.id), [other.id, local.id])
        XCTAssertEqual(results().rows.first?.item.isCloudOnly, false)
        XCTAssertEqual(cache.computationCount, 2)

        store.documentsByLibrary[studio.id] = [file("Prints.md", in: studio, isCloudOnly: true)]
        XCTAssertEqual(results().rows.first?.item.isCloudOnly, true)
        XCTAssertEqual(cache.computationCount, 3)
    }

    func testQuickOpenOnlyCrossesImplicitScope() {
        let other = file("Prints.md", in: studio)
        func results(_ scope: QuickOpenScope) -> QuickOpenMatches {
            QuickOpenMatches(query: "Prints", scope: scope, library: field.id, libraries: [field, studio],
                             catalog: [field.id: [file("Aurora.md")], studio.id: [other]])
        }
        XCTAssertTrue(results(.automatic).isElsewhere)
        XCTAssertEqual(results(.automatic).sharedLibraryID, studio.id)
        XCTAssertNil(results(.local).sharedLibraryID)
        let mixed = QuickOpenMatches(query: "Prints", scope: .all, library: field.id, libraries: [field, studio],
                                     catalog: [field.id: [file("Prints.md")], studio.id: [other]])
        XCTAssertNil(mixed.sharedLibraryID)
        XCTAssertEqual(results(.automatic).rows.map(\.id), [other.id])
        XCTAssertTrue(results(.local).rows.isEmpty)
        XCTAssertTrue(results(.local).canExpand)
        XCTAssertEqual(results(.all).rows.map(\.id), [other.id])
        XCTAssertFalse(results(.all).isElsewhere)
    }

    func testQuickOpenReturnOnlyOpensTheVisibleTargetWithoutExpandingScope() {
        let first = file("Prints.md")
        let second = file("Studio/Prints.md")
        let elsewhere = file("Prints.html", in: studio)
        func local(_ items: [DocumentItem]) -> QuickOpenMatches {
            QuickOpenMatches(query: "Prints", scope: .local, library: field.id, libraries: [field, studio],
                             catalog: [field.id: items, studio.id: [elsewhere]])
        }
        let cursor = QuickOpenStore()
        func activate(_ matches: QuickOpenMatches, displayed: DocumentID?) -> DocumentID? {
            cursor.selection = displayed.map(QuickOpenAction.open)
            let list = QuickOpenList(sections: [.init(title: "Files", files: matches.rows[...])])
            var opened: DocumentID?
            cursor.submit(in: list) { if case let .open(id) = $0 { opened = id } }
            return opened
        }
        let original = local([first, second])
        let displayed = original.selectedRow(preferred: second.id)?.id
        XCTAssertEqual(activate(original, displayed: displayed), second.id)

        let refreshed = local([first])
        XCTAssertNil(activate(refreshed, displayed: displayed))
        let replacement = refreshed.selectedRow(preferred: second.id)?.id
        XCTAssertEqual(activate(refreshed, displayed: replacement), first.id)

        let empty = local([])
        XCTAssertTrue(empty.canExpand)
        XCTAssertNil(empty.selectedRow(preferred: nil))
        XCTAssertNil(activate(empty, displayed: nil))
        XCTAssertNil(activate(empty, displayed: elsewhere.id))
    }

    func testFilterMovesIntoTextSearchAndEscapesBackWithoutOpeningFiles() throws {
        let store = try makeStore()
        store.libraries = [field]
        store.selectedSidebar = .folder(libraryID: field.id, relativePath: "Iceland")
        store.listFilterQuery = "green light"
        store.searchFilteredText()
        XCTAssertEqual(store.searchQuery, "green light")
        XCTAssertEqual(store.searchScope, .library(field.id))
        store.updateSearchQuery("")
        XCTAssertEqual(store.middlePane, .search)
        store.closeSearch()
        XCTAssertEqual(store.middlePane, .documents)
        XCTAssertEqual(store.listFilterQuery, "green light")
        for pane in [WorkspaceMiddlePane.reviewInbox, .recentlyChanged] {
            store.middlePane = pane
            store.selectSearch()
            store.selectSearch()
            store.closeSearch()
            XCTAssertEqual(store.middlePane, pane)
        }
        XCTAssertNil(store.currentDocumentID)
    }

    func testSearchCursorSurvivesRefreshAndReorder() throws {
        let store = try makeStore()
        let east = SearchResultRowItem(documentID: file("East/Brief.md").id, title: "Harbour", libraryName: "Field Notes")
        let west = SearchResultRowItem(documentID: file("West/Brief.md").id, title: "Lighthouse", libraryName: "Field Notes")
        let north = SearchResultRowItem(documentID: file("North/Brief.md").id, title: "Headland", libraryName: "Field Notes")
        // West is never first, so falling back to the first row would show.
        store.searchState = .results([east, west, north])
        store.searchCursor = SearchCursor(west)
        store.searchState = .searching
        XCTAssertEqual(store.searchCursor?.match, west.id)
        store.searchState = .results([east, north, west])
        XCTAssertEqual(store.searchCursor?.match, west.id)
        let revised = SearchResultRowItem(documentID: west.documentID, title: "Lighthouse", libraryName: "Field Notes", matchedHeadingSlug: "new")
        store.searchState = .results([east, revised])
        XCTAssertEqual(store.searchCursor?.match, revised.id)
        store.searchState = .results([east])
        XCTAssertEqual(store.searchCursor?.match, east.id)
        store.updateSearchQuery("another")
        XCTAssertNil(store.searchCursor)
    }

    func testFreshScopeAndFocusedHandoff() throws {
        let store = try makeStore()
        store.libraries = [field, studio]
        store.selectedSidebar = .library(field.id)
        store.listFilterQuery = "green light"
        store.startTextSearch(filterFocused: true)
        XCTAssertEqual(store.searchQuery, "green light")
        XCTAssertTrue(store.selectTransferredQuery)
        XCTAssertEqual(store.searchScope, .library(field.id))
        store.updateSearchScope(.library(studio.id))
        store.selectSearch()
        XCTAssertEqual(store.searchScope, .library(studio.id))
        store.closeSearch()
        XCTAssertEqual(store.middlePane, .documents)
        store.selectedSidebar = .allLibraries
        store.listFilterQuery = "another"
        store.startTextSearch(filterFocused: false)
        XCTAssertEqual(store.searchScope, .allLibraries)
        XCTAssertEqual(store.searchQuery, "green light")
    }

    func testOfflineLocalStillOffersConnectedLibrary() {
        let other = file("Prints.md", in: studio)
        let matches = QuickOpenMatches(query: "Prints", scope: .automatic, library: field.id, libraries: [studio],
                                       catalog: [field.id: [file("Prints.md")], studio.id: [other]])
        XCTAssertTrue(matches.isElsewhere)
        XCTAssertEqual(matches.rows.map(\.id), [other.id])
    }

    func testExactElsewhereKeepsLocalReturn() {
        let local = file("Expeditions/Greenland/Field team/Equipment checklist.md")
        let other = file("Prints.md", in: studio)
        for query in ["Prints", "Prints.md"] {
            func matches(_ scope: QuickOpenScope, _ items: [DocumentItem]) -> QuickOpenMatches {
                let catalog = [field.id: items, studio.id: [other]]
                return QuickOpenMatches(query: query, scope: scope, library: field.id, libraries: [field, studio],
                                        catalog: catalog, locations: DocumentLocations(catalog))
            }
            let automatic = matches(.automatic, [local])
            XCTAssertEqual(automatic.rows.map(\.id), [other.id, local.id])
            XCTAssertEqual(automatic.selectedRow(preferred: nil)?.id, local.id)
            XCTAssertEqual(automatic.selectedRow(preferred: other.id)?.id, other.id)
            XCTAssertNotNil(automatic.rows.last.flatMap { QuickOpenPath.evidence(for: $0, query: query) })
            XCTAssertEqual(matches(.local, [local]).rows.map(\.id), [local.id])
            let exact = file("Prints.md")
            XCTAssertEqual(matches(.automatic, [local, exact]).rows.map(\.id), [exact.id, local.id])
        }
    }

    func testCompactPassageStartsOnAWholeWordAndKeepsTheHighlight() throws {
        let snippet = "Remember to bring settings with the camera table 🌌 tonight."
        let match = (snippet as NSString).range(of: "tonight")
        let fileID = file("Aurora.md").id
        let result = SearchResultRowItem(documentID: fileID, title: "Aurora", libraryName: "Field Notes",
                                         snippet: snippet, highlights: [.init(location: match.location, length: match.length)])
        let brief = SearchPassage.excerpt(result, compact: true)
        XCTAssertEqual(String(brief.characters), "…with the camera table 🌌 tonight.")
        let range = try XCTUnwrap(brief.range(of: "tonight"))
        XCTAssertEqual(brief[range].inlinePresentationIntent, .stronglyEmphasized)
        XCTAssertEqual(String(SearchPassage.excerpt(result, compact: false).characters), snippet)
        let unmatched = SearchResultRowItem(documentID: fileID, title: "Aurora", libraryName: "Field Notes", snippet: snippet)
        XCTAssertEqual(String(SearchPassage.excerpt(unmatched, compact: true).characters), snippet)
    }

    func testPassageUsesSectionAndUnicodeSafeSnippetInsteadOfFirstOccurrence() {
        // The passage also appears before the section, and the words appear alone inside it.
        let text = "🌌 Another green light over the ridge.\n\n## Night\n\nA green light.\n\n🌌 Another green light over the ridge." as NSString
        let section = text.range(of: "## Night").location
        let snippet = "…Another green light over the ridge."
        let highlight = (snippet as NSString).range(of: "green light")
        let result = SearchResultRowItem(documentID: file("Aurora.md").id, title: "Aurora", libraryName: "Field Notes",
                                         snippet: snippet, highlights: [.init(location: highlight.location, length: highlight.length)])
        XCTAssertEqual(SearchPassage.match(result, in: text, from: section), text.range(of: "green light", options: .backwards))
        XCTAssertNil(SearchPassage.match(result, in: "different", from: 100))
        let broken = text.replacingOccurrences(of: "green light", with: "green\u{2028}light") as NSString
        XCTAssertEqual(SearchPassage.match(result, in: broken, from: section), text.range(of: "green light", options: .backwards))
    }

    func testFocusRestoresParagraphAndPinnedInspectorSurvivesLaunch() throws {
        let store = try makeStore()
        XCTAssertFalse(store.showOutline)
        store.currentDocumentID = file("Aurora.md").id
        store.currentLiveAnchor = ReadingAnchor(characterOffset: 305, scrollFraction: 0.42)
        store.selectInspector(.backlinks, pin: true)
        store.backlinkNavigation.filter = "Exposure"
        store.backlinkNavigation.selectedID = "reference-two"
        store.expandedLibraryIDs = [field.id]
        store.expandedFolderIDs = ["Iceland"]
        store.isDistractionFree = true
        store.currentLiveAnchor = ReadingAnchor(characterOffset: 72, scrollFraction: 0.1)
        store.isDistractionFree = false
        XCTAssertEqual(store.currentLiveAnchor.characterOffset, 305)
        XCTAssertEqual(store.selectedInspectorTab, .backlinks)
        XCTAssertEqual(store.backlinkNavigation.filter, "Exposure")
        XCTAssertEqual(store.backlinkNavigation.selectedID, "reference-two")
        XCTAssertEqual(store.expandedLibraryIDs, [field.id])
        XCTAssertEqual(store.expandedFolderIDs, ["Iceland"])
        store.currentDocumentID = file("Lagoon.md").id
        XCTAssertTrue(store.backlinkNavigation.filter.isEmpty)
        XCTAssertNil(store.backlinkNavigation.selectedID)
        store.saveImmediately()
        let resumed = AppStore(persistence: store.persistence, autoLaunchRestore: false)
        XCTAssertTrue(resumed.showOutline)
        XCTAssertEqual(resumed.selectedInspectorTab, .backlinks)
        resumed.hideInspector()
        resumed.saveImmediately()
        XCTAssertNil(try savedRegistry(resumed.persistence).pinnedInspector)
    }

    func testInboxSidebarWaitsForRestoredRequestsAndKeepsSelection() throws {
        let store = try makeStore()
        let id = file("Aurora.md").id
        store.middlePane = .recentlyChanged
        store.inbox.awaitingInitialScan.insert(id.libraryID)
        store.reviewInboxEntries = [.init(documentID: id, title: "Aurora", libraryName: field.displayName,
                                          target: .init(revision: "r", revisionGeneration: 1, submittedGeneration: 1),
                                          readState: .unread, reviewState: .needsReview, isReviewRequested: true)]
        XCTAssertFalse(store.showsInboxRow)
        store.inbox.awaitingInitialScan.remove(id.libraryID)
        XCTAssertTrue(store.showsInboxRow)
        XCTAssertEqual(store.middlePane, .recentlyChanged)
        store.reviewInboxEntries = []
        XCTAssertFalse(store.showsInboxRow)
        XCTAssertEqual(store.middlePane, .recentlyChanged)
        store.selectReviewInbox()
        XCTAssertTrue(store.showsInboxRow)
    }

    func testInboxAnnouncementUsesTheCurrentReturnTargetAfterFocusMoves() throws {
        let store = try makeStore()
        let reviewed = ReviewInboxRowItem(
            documentID: file("Prints.md").id, title: "Print selection", libraryName: field.displayName,
            target: .init(revision: "current", revisionGeneration: 1, submittedGeneration: 1),
            readState: .unread, reviewState: .reviewed, isReviewRequested: true
        )
        let pending = ["Exposure.html", "Aurora.md"].map { name in
            ReviewInboxRowItem(documentID: file(name).id, title: name, libraryName: field.displayName,
                               target: .init(revision: "current", revisionGeneration: 1, submittedGeneration: 1),
                               readState: .unread, reviewState: .needsReview, isReviewRequested: true)
        }
        store.reviewInboxEntries = [reviewed] + pending
        store.middlePane = .reviewInbox
        let visible = store.visibleInbox
        XCTAssertEqual(visible.count, 2)
        for (index, target) in visible.enumerated() {
            store.inboxCursor.index = index
            XCTAssertEqual(store.inboxDecisionAnnouncement(for: reviewed),
                           "Prints.md reviewed in Inbox. Return opens \(target.title).")
            store.currentDocumentID = target.documentID
            XCTAssertNil(store.nextInboxTarget)
            XCTAssertEqual(store.inboxDecisionAnnouncement(for: reviewed), "Prints.md reviewed in Inbox.")
            store.currentDocumentID = nil
        }
        store.isDistractionFree = true
        XCTAssertEqual(store.inboxDecisionAnnouncement(for: reviewed), "Prints.md reviewed in Inbox.")
        store.isDistractionFree = false
        store.middlePane = .documents
        XCTAssertEqual(store.inboxDecisionAnnouncement(for: reviewed), "Prints.md reviewed in Inbox.")
        store.reviewInboxEntries = pending
        XCTAssertNil(store.inboxDecisionAnnouncement(for: reviewed))
    }

    func testQueueMovingFocusRetainsTheOpenFileAndOnlyNamesARealNextItem() throws {
        let store = try makeStore()
        let rows = ["Prints.md", "Exposure.html", "Aurora.md"].map { path in
            ReviewInboxRowItem(documentID: file(path).id, title: path, libraryName: field.displayName,
                               target: .init(revision: "current", revisionGeneration: 1, submittedGeneration: 1),
                               readState: .read, reviewState: .needsReview, isReviewRequested: true)
        }
        store.currentDocumentID = rows[0].documentID
        store.reviewInboxEntries = rows
        store.inboxCursor.update(rows)
        store.inboxCursor.index = 1
        store.inboxCursor.update([rows[2], rows[0], rows[1]])
        XCTAssertEqual(store.inboxCursor.index, 2)
        store.inboxCursor.update(Array(rows.dropFirst()))
        store.reviewInboxEntries = Array(rows.dropFirst())
        XCTAssertEqual(store.inboxCursor.index, 0)
        XCTAssertEqual(store.inboxCursor.rows[0].documentID, rows[1].documentID)
        XCTAssertEqual(store.currentDocumentID, rows[0].documentID)
        XCTAssertEqual(store.nextInboxTarget?.documentID, store.visibleInbox[0].documentID)
        store.inboxCursor.update([rows[2]])
        XCTAssertEqual(store.inboxCursor.index, 0)
        XCTAssertEqual(store.inboxCursor.rows[0].documentID, rows[2].documentID)
        store.reviewInboxEntries = []
        XCTAssertNil(store.nextInboxTarget)
    }

    func testQuickOpenHeaderLinkChoiceTopLevelAndCloudRowAccessibility() throws {
        XCTAssertEqual(QuickOpenSheet.localMatchesHeader(for: "Harbor"), "More matches in Harbor")

        let harbor = LibraryRecord(displayName: "Harbor", rootPath: "/tmp/Harbor")
        let top = DocumentID(libraryID: harbor.id, relativePath: "Cove.md")
        let nested = DocumentID(libraryID: harbor.id, relativePath: "Trips/Cove.md")
        let labels = DocumentLocations(groups: [[top, nested]])
        let repeated: Set<String> = ["Cove.md"]

        let topRow = LinkChoiceView.rowLabels(
            for: top,
            location: labels.location(top),
            libraryName: harbor.displayName,
            repeatedNames: repeated
        )
        let nestedRow = LinkChoiceView.rowLabels(
            for: nested,
            location: labels.location(nested),
            libraryName: harbor.displayName,
            repeatedNames: repeated
        )
        XCTAssertEqual(topRow.title, "Top level of Harbor")
        XCTAssertEqual(topRow.accessibilityLabel, "Top level of Harbor, Cove.md")
        XCTAssertEqual(nestedRow.title, "Trips")
        XCTAssertEqual(nestedRow.accessibilityLabel, "Trips, Trips/Cove.md")

        let cloudItem = file(nested.relativePath, in: harbor, title: "Cove", isCloudOnly: true)
        let localItem = file(top.relativePath, in: harbor, title: "Cove")

        let cloudLabel = DocumentListView.rowAccessibilityLabel(for: cloudItem, libraryName: "Harbor")
        let cloudHint = DocumentListView.rowAccessibilityHint(for: cloudItem)
        XCTAssertEqual(cloudLabel, "Cove.md, Markdown document, in Harbor, path Trips/Cove.md, in iCloud")
        XCTAssertEqual(cloudHint, "Download and open")

        let localLabel = DocumentListView.rowAccessibilityLabel(for: localItem, libraryName: "Harbor")
        let localHint = DocumentListView.rowAccessibilityHint(for: localItem)
        XCTAssertEqual(localLabel, "Cove.md, Markdown document, in Harbor, path Cove.md")
        XCTAssertEqual(localHint, "Open document in the reader")

        let announcement = try XCTUnwrap(DocumentListView.selectionAnnouncement(
            for: cloudItem,
            from: 0,
            to: 1,
            count: 2,
            libraryName: "Harbor",
            isDuplicate: true,
            isAllLibraries: false
        ))
        XCTAssertEqual(announcement.components(separatedBy: "iCloud").count - 1, 1, announcement)
    }
}
