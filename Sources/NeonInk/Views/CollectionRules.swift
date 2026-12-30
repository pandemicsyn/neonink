import NeonInkCore
import NeonInkRendering
import SwiftUI

extension SavedSearch {
    /// The rules in plain language, without the library.
    var ruleSummary: String {
        var rules = DocumentSearchQuery(parsing: query).summary()
        if reading.status != .any { rules.append(reading.status.title) }
        if reading.favoritesOnly { rules.append("Favorites only") }
        return rules.isEmpty ? "All notes" : rules.joined(separator: " · ")
    }
}

/// How many notes a collection holds right now. Every state that can’t see
/// all of the notes has its own case, so none of them can pass for zero.
enum CollectionCount: Equatable {
    case counting, offline, preparing, unavailable
    case ready(Int)

    var label: String {
        switch self {
        case .counting: "Counting matches…"
        case .offline: "We can’t count every match while a library is offline."
        case .preparing: "We’ll count the matches when your notes are ready."
        case .unavailable: "We can’t count the matches right now."
        case .ready(0): "No notes match yet"
        case .ready(1): "1 note matches now"
        case .ready(let count): "\(count.formatted()) notes match now"
        }
    }
}

extension AppStore {
    func scopeLabel(for search: SavedSearch) -> String {
        guard let id = search.scope.libraryID else { return "All Libraries" }
        return library(for: id)?.isSample != false ? "Library unavailable" : libraryLabel(for: id)
    }

    /// Why a count would be wrong at the moment, or nil when it can be trusted.
    func countObstacle(for search: SavedSearch) -> CollectionCount? {
        let scoped = personalLibraries.filter { search.scope.libraryID == nil || search.scope.libraryID == $0.id }
        if scoped.isEmpty { return .unavailable }
        if scoped.contains(where: { offlineLibraryIDs.contains($0.id) || blockedMismatchedRootByLibrary[$0.id] != nil }) { return .offline }
        if search.reading.status != .any, reviewInboxStore == nil { return .unavailable }
        if waitingForHistory(search) { return .preparing }
        for library in scoped {
            guard !scanningLibraryIDs.contains(library.id), !isPublishingSnapshot(for: library.id),
                  let snapshot = latestSnapshotsByLibrary[library.id], SearchLibraryScope(library).accepts(snapshot) else { return .preparing }
        }
        if search.needsIndex, isRebuildingSearchIndex || scoped.contains(where: { indexingProgress(for: $0.id) != nil }) ||
            scoped.contains(where: { $0.pendingCollectionIndex != nil }) { return .preparing }
        return nil
    }

    func countMatches(_ search: SavedSearch, time: SearchTime = .live) async -> CollectionCount {
        if let obstacle = countObstacle(for: search) { return obstacle }
        let scope = collectionScope(for: search)
        let token = collectionResults.token
        let revision = collectionIndexRevision(for: search)
        let calendar = collectionResults.calendarRevision
        let ids = scope.connected.map(\.id)
        var matches = Set<DocumentID>()
        if search.needsIndex {
            let connected = collectionLibraries(for: search)
            // Don't count a partially rewritten collection while the open list
            // is intentionally still showing its previous membership.
            guard !Task.isCancelled, !collectionResults.rewritten.keys.contains(where: { ids.contains($0.libraryID) }),
                  await !searchCoordinator.isUpdatingCollections(in: ids) else { return .preparing }
            do {
                guard let found = try await searchCoordinator.collectionMatches(search.query, in: connected, time: time) else {
                    return .preparing
                }
                matches = found
            } catch is CancellationError { return .preparing }
            catch { return .unavailable }
            guard await !searchCoordinator.isUpdatingCollections(in: ids) else { return .preparing }
        }
        // A folder can disappear or be replaced before the monitor notices.
        let reachable = await Task.detached { scope.connected.allSatisfy(\.isReachable) }.value
        if let obstacle = countObstacle(for: search) { return obstacle }
        guard !Task.isCancelled, scope == collectionScope(for: search), token == collectionResults.token,
              calendar == collectionResults.calendarRevision, revision == collectionIndexRevision(for: search) else { return .preparing }
        guard reachable else { return .offline }
        return .ready(members(of: search, matches: matches).count)
    }
}

struct CollectionMatchCount: View {
    private struct Request: Equatable {
        let query: [UInt8]
        let scope: CollectionResults.Scope
        let reading: ReadingFilter
        let obstacle: CollectionCount?
        let index: Int
        let favoriteSnapshot: UInt64
        let calendar: Int
        let read: Set<DocumentID>
        let changed: Set<DocumentID>
        let favorites: [DocumentID: DocumentFavorite]
    }

    let store: AppStore
    let search: SavedSearch
    @State private var count = CollectionCount.counting

    var body: some View {
        let obstacle = store.countObstacle(for: search)
        let reading = search.reading.status != .any
        let starred = search.reading.favoritesOnly
        Text((obstacle ?? count).label)
            .onAppear { store.checkCollectionDay() }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in store.checkCollectionDay() }
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in store.checkCollectionDay() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in store.checkCollectionDay() }
            .task(id: Request(query: Array(search.query.utf8), scope: store.collectionScope(for: search), reading: search.reading, obstacle: obstacle,
                              index: store.collectionIndexRevision(for: search), favoriteSnapshot: starred ? store.favoriteSnapshotRevision : 0, calendar: store.collectionResults.calendarRevision,
                              read: reading ? store.inbox.readDocuments : [],
                              changed: reading ? store.changedSinceReading : [], favorites: starred ? store.favorites : [:])) {
                count = .counting
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled else { return }
                repeat {
                    let result = await store.countMatches(search)
                    guard !Task.isCancelled else { return }
                    count = result
                    // An index pass that changes nothing sends no update, so look again.
                    if result == .preparing { try? await Task.sleep(for: .milliseconds(500)) }
                } while count == .preparing && !Task.isCancelled
            }
    }
}

/// The saved rules above a collection’s notes. Clicking them edits the rules.
/// The name filter below stays temporary.
struct CollectionRuleButton: View {
    let store: AppStore
    let search: SavedSearch
    let colors: ThemePaletteColors
    let edit: () -> Void

    var body: some View {
        let scope = store.scopeLabel(for: search)
        let rules = search.ruleSummary
        Button(action: edit) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(scope).font(.caption.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                    Text(rules).font(.callout).lineLimit(2).multilineTextAlignment(.leading)
                        .foregroundStyle(colors.text.swiftUIColor)
                }
                Spacer(minLength: 0)
                Image(systemName: "slider.horizontal.3").font(.callout).foregroundStyle(colors.accent.swiftUIColor)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Edit Collection · \(scope) · \(rules)")
        .accessibilityLabel("Edit Collection")
        .accessibilityValue("\(scope), \(rules)")
    }
}

/// Shown under the open note after its last task leaves nothing else to do.
struct FinishedCollectionNotice: View {
    let name: String
    let colors: ThemePaletteColors

    var body: some View {
        VStack(spacing: 6) {
            Text("Nothing left to finish").font(.headline).foregroundStyle(colors.text.swiftUIColor)
            Text("\(name) is still open. Uncheck a task to bring it back to the collection.")
                .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(20)
    }
}
