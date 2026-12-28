import Foundation
import NeonInkCore

/// Libraries whose folders Neon Ink can’t reach, with the words that explain them.
/// Refresh finds the same folder in place and keeps agent access. Choosing a folder
/// in the reconnect panel always turns access off, so say so before anyone commits.
struct OfflineLibraries: Equatable {
    struct Item: Identifiable, Equatable {
        let id: UUID
        let name: String
        var agentAccess = false
        var agentSpending = false
        /// A folder exists at the saved path, but it isn’t known to be the original.
        var unverified = false
    }

    let items: [Item]

    init?(_ items: [Item]) {
        guard !items.isEmpty else { return nil }
        self.items = items
    }

    var single: Item? { items.count == 1 ? items.first : nil }

    var title: String {
        single.map { "“\($0.name)” is offline" } ?? "\(items.count) libraries are offline"
    }

    var guidance: String {
        let access = items.contains(where: \.agentAccess)
        guard let single else {
            return "If the folders are back in the same place, choose Refresh\(access ? " to keep agent access" : "")."
                + (accessWarning.map { " " + $0 } ?? "")
        }
        if single.unverified {
            return "Neon Ink can’t confirm that the folder in its place is the original. Put the original back, then choose Refresh."
                + (accessWarning.map { " " + $0 } ?? "")
        }
        if let accessWarning {
            return "If the folder is back in the same place, choose Refresh to keep agent access. " + accessWarning
        }
        return "If the folder is back in the same place, choose Refresh. If it moved, choose its new location."
    }

    var accessWarning: String? {
        guard items.contains(where: \.agentAccess) else { return nil }
        let access = items.contains(where: \.agentSpending) ? "agent access and Exa spending" : "agent access"
        return "Reconnect Folder turns off \(access) for \(single == nil ? "the library you choose" : "this library")."
    }

    /// Keeps a partial list or count from reading as complete.
    func exclusion(of contents: String) -> String {
        "\(title). \(single == nil ? "Their" : "Its") \(contents) aren’t included here."
    }

    /// Names what an Inbox message does cover while other libraries are offline.
    static func connectedScope(_ libraries: [SearchLibraryOption]) -> String? {
        let connected = libraries.filter { !$0.isOffline }
        guard let first = connected.first, connected.count < libraries.count else { return nil }
        return connected.count == 1 ? first.displayName : "\(connected.count) connected libraries"
    }
}

/// Why the selected note has nothing to show. Check the library before the file.
enum UnloadedNote: Equatable {
    case offline(OfflineLibraries.Item, listOffersRecovery: Bool)
    case checking
    case missing
}

/// The Inbox row in the sidebar. Its badge works like a notification badge, so it never shows a zero
/// that could pass for an all-clear while libraries are offline, loading or unreadable.
struct InboxSidebarStatus: Equatable {
    let counts: ReviewInboxPresentationCounts
    var offline: OfflineLibraries?
    var isChecking = false
    /// An update failed, but the requests already loaded can still be read.
    var hasError = false
    /// The review store couldn’t be opened.
    var isUnavailable = false

    var badge: Int? { counts.needsReview > 0 ? counts.needsReview : nil }

    var accessibilityLabel: String {
        var parts = ["Inbox"]
        if counts.needsReview > 0 { parts.append("\(counts.needsReview) to review") }
        if counts.unreadNeedsReview > 0 { parts.append("\(counts.unreadNeedsReview) unread") }
        if counts.readNeedsReview > 0 { parts.append("\(counts.readNeedsReview) already opened") }
        if isUnavailable {
            parts.append("unavailable")
        } else if hasError {
            parts.append("may be out of date")
        } else if isChecking {
            parts.append("checking for requests")
        }
        if let offline { parts.append(offline.title) }
        return parts.joined(separator: ", ")
    }
}

@MainActor
extension AppStore {
    var inboxSidebarStatus: InboxSidebarStatus {
        let hasConnectedLibrary = libraries.contains { !offlineLibraryIDs.contains($0.id) }
        // The first scan decides what belongs in Inbox. Until then an empty list says nothing.
        let awaitingBaseline = hasConnectedLibrary && !reviewBaselineEstablished && inbox.counts.total == 0
        return InboxSidebarStatus(
            counts: inbox.sidebarCounts, offline: offlineLibraries(),
            isChecking: isRefreshingReviewInbox || !scanningLibraryIDs.isEmpty || awaitingBaseline
                || !inbox.awaitingInitialScan.isSubset(of: offlineLibraryIDs),
            hasError: reviewStoreErrorMessage?.isEmpty == false, isUnavailable: reviewInboxStore == nil
        )
    }

    func offlineLibrary(_ id: UUID) -> OfflineLibraries.Item? {
        guard offlineLibraryIDs.contains(id), library(for: id) != nil else { return nil }
        let access = mcpGrantStatus(for: id).configuredLevel != .off
        return .init(id: id, name: libraryLabel(for: id), agentAccess: access,
                     agentSpending: access && researchService.agentsEnabled(for: id, sharingID: mcpSharingIDsByLibrary[id]),
                     unverified: blockedMismatchedRootByLibrary[id] != nil)
    }

    /// Offline libraries that `scope` would otherwise include.
    func offlineLibraries(in scope: UUID? = nil) -> OfflineLibraries? {
        OfflineLibraries(libraries.compactMap { scope == nil || scope == $0.id ? offlineLibrary($0.id) : nil })
    }

    /// An empty result cannot establish that nothing matched if no folder was searchable.
    var offlineSearchLibraries: OfflineLibraries? {
        guard case .results(let rows) = searchState, rows.isEmpty, !offlineLibraryIDs.isEmpty else { return nil }
        let scope = FullTextSearchPresentation.resolvedScope(searchScope, availableLibraries: searchLibraryOptions)
        if scope == .allLibraries, libraries.contains(where: { !offlineLibraryIDs.contains($0.id) }) { return nil }
        return offlineLibraries(in: scope.libraryID)
    }

    func unloadedNote(_ id: DocumentID) -> UnloadedNote {
        if let library = offlineLibrary(id.libraryID) {
            return .offline(library, listOffersRecovery: listOffersRecovery(for: id.libraryID))
        }
        if hasPendingReaderOpen || scanningLibraryIDs.contains(id.libraryID) || reconnecting[id.libraryID] != nil { return .checking }
        // The folder is back and holds this note. Its load starts once the scan finishes publishing.
        if isPublishingSnapshot(for: id.libraryID), latestSnapshotsByLibrary[id.libraryID]?.documents[id] != nil {
            return .checking
        }
        return .missing
    }

    /// The catalog keeps an offline library’s notes so they return with the folder. Lists and counts leave them out.
    var connectedDocuments: [UUID: [DocumentItem]] {
        offlineLibraryIDs.isEmpty ? documentsByLibrary : documentsByLibrary.filter { !offlineLibraryIDs.contains($0.key) }
    }

    var connectedDocumentCount: Int {
        let documents = connectedDocuments
        return libraries.reduce(0) { $0 + (documents[$1.id]?.count ?? 0) }
    }

    /// All Libraries has nothing left to list. With no note open, the reader explains this instead.
    var allLibrariesOffline: OfflineLibraries? {
        guard documentScope == .allLibraries, libraries.allSatisfy({ offlineLibraryIDs.contains($0.id) }), restingReader == nil else { return nil }
        return offlineLibraries()
    }

    /// True while the middle pane explains this offline library and offers to reconnect it.
    /// The reader then shows its status without repeating the action.
    func listOffersRecovery(for id: UUID) -> Bool {
        guard !isDistractionFree, offlineLibraryIDs.contains(id) else { return false }
        switch middlePane {
        case .documents:
            guard noteDrafts.active == nil else { return false }
            if let search = activeCollection {
                return (search.scope.libraryID == nil || search.scope.libraryID == id)
                    && search.connected(libraries, offline: offlineLibraryIDs).isEmpty
            }
            return documentScope.libraryID == id || allLibrariesOffline != nil
        case .reviewInbox:
            let scope = FullTextSearchPresentation.resolvedScope(reviewInboxScope, availableLibraries: searchLibraryOptions).libraryID
            return scope == nil || scope == id
        case .recentlyChanged, .search:
            return false
        }
    }

    /// True while the visible reader offers it, either for a waiting note or with nothing selected.
    /// A draft, an editor or What’s New covers those views.
    func readerOffersRecovery(for id: UUID) -> Bool {
        guard offlineLibraryIDs.contains(id), noteDrafts.active == nil, !isPresentingWhatsNew, !sourceEditor.isEditing else { return false }
        guard let note = currentDocumentID else { return restingReader == .reconnect(id) }
        return note.libraryID == id && loadedDocument == nil && !listOffersRecovery(for: id)
    }

    /// Looks for the original folder at its saved path. Never changes its registration or agent access.
    func refreshOfflineLibraries(_ ids: [UUID]) {
        for id in ids where offlineLibraryIDs.contains(id) && !scanningLibraryIDs.contains(id) {
            scanLibrary(id: id, onFinish: { [weak self] found in
                guard let self, let library = offlineLibrary(id) else { return }
                // A failed replacement reset already explains how to retry.
                guard cleanReplacementResetState[id] != .needsReviewResetAndBaseline else { return }
                // The monitor rejects an unrelated directory before reading its files.
                // Repeat why it stays offline even when the scan itself failed.
                if let blocked = blockedMismatchedRootByLibrary[id], let record = self.library(for: id) {
                    switch LibraryRootIdentity.evaluateReconnect(for: record, candidateURL: record.rootURL).match {
                    case .mismatched, .unverifiable:
                        showBanner(blocked.message, kind: .warning)
                        return
                    case .matched: return
                    case .missing: break
                    }
                }
                guard !found else { return }
                showBanner("Neon Ink still can’t reach “\(library.name)”. Connect its drive or choose Reconnect Folder.", kind: .warning)
            })
        }
    }

    func reconnectPanelMessage(for id: UUID) -> String {
        let access = mcpGrantStatus(for: id).configuredLevel != .off
        let warning = OfflineLibraries([.init(
            id: id, name: libraryLabel(for: id), agentAccess: access,
            agentSpending: access && researchService.agentsEnabled(for: id, sharingID: mcpSharingIDsByLibrary[id])
        )])?.accessWarning
        return ["Choose this library’s folder in its current location.", warning].compactMap { $0 }.joined(separator: " ")
    }
}
