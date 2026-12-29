import Foundation
import NeonInkCore

/// Keep the open note and any edits still in the debounce interval. Scrolling never
/// mutates an observable library record or schedules a workspace save.
@MainActor
final class ReadingPositions {
    let database: ReadingPositionStore
    var onWriteError: ((Error) -> Void)?
    private var cached: (id: DocumentID, anchor: ReadingAnchor?)?
    private var pending: [DocumentID: ReadingPositionStore.Sample] = [:]
    private var delay: Task<Void, Never>?
    private var generation: UInt64 = 0
    private typealias Rename = ReadingPositionStore.Rename

    /// A scan publishes paths synchronously, then awaits the Inbox transaction.
    /// Only a committed position receipt can release those paths. Ending the
    /// publication (including cancellation) merely wakes readers to retry.
    private final class Moves {
        var publishing: Rename?
        var published: [Rename] = []
        var deferred: [Rename] = []
        var retry: [Rename] = []
        var restored: [Rename] = []
        var blocked: Set<DocumentID> = []
        var readers: [CheckedContinuation<Void, Never>] = []
        var checked = false
        var loadedHeld = false
        var revision: UInt64 = 0

        /// A newer publication can reuse a path from an earlier launch.
        var unresolved: [Rename] { restored + retry + deferred + published }

        func refresh() {
            let outstanding = unresolved
            blocked.removeAll(keepingCapacity: !outstanding.isEmpty)
            for move in outstanding {
                blocked.formUnion(move.paths.keys)
                blocked.formUnion(move.paths.values)
                if let published = move.published {
                    blocked.formUnion(published.keys)
                    blocked.formUnion(published.values)
                }
            }
            checked = false
        }

        func wakeReaders() {
            publishing = nil
            for reader in readers { reader.resume() }
            readers.removeAll()
        }

        func barrier(for id: DocumentID) -> Rename? {
            unresolved.last { $0.touches(id) }
        }

        /// Replace a provisional publication with the durable receipt before
        /// dispatching it. Quit can run while the SQLite callback is in flight.
        func receive(_ ordered: [Rename], live: UUID?) {
            let ids = Set(ordered.compactMap(\.operationID))
            func covered(_ move: Rename) -> Bool {
                if let id = move.operationID { return ids.contains(id) }
                // An older receipt can describe the same swap as a new scan
                // that has published but has not staged its own operation yet.
                return ordered.contains { receipt in
                    guard receipt.operationID == live || publishing?.paths != move.paths else { return false }
                    return move.paths.allSatisfy { receipt.paths[$0.key] == $0.value }
                }
            }
            retry = ordered
            restored.removeAll(where: covered)
            published.removeAll(where: covered)
            deferred.removeAll(where: covered)
            if let active = publishing, active.operationID == nil, covered(active),
               let receipt = ordered.first(where: { $0.operationID == live }) {
                publishing = receipt
            }
            refresh()
        }
    }

    private var moves: [UUID: Moves] = [:]

    private func state(in libraryID: UUID) -> Moves {
        if let state = moves[libraryID] { return state }
        let state = Moves()
        moves[libraryID] = state
        return state
    }

    init(persistence: PersistenceStore) {
        database = ReadingPositionStore(databaseURL: persistence.positionsDatabaseURL)
    }

    func record(_ anchor: ReadingAnchor, for id: DocumentID) {
        if cached?.id == id, cached?.anchor == anchor { return }
        generation &+= 1
        cached = (id, anchor)
        pending[id] = (anchor, Date())
        delay?.cancel()
        delay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            self?.flush()
        }
    }

    func flush() {
        delay?.cancel()
        delay = nil
        let changes = pending.filter { !isBlocked($0.key) }
        for id in changes.keys { pending[id] = nil }
        database.enqueue(samples: changes) { [weak self] error in self?.onWriteError?(error) }
    }

    /// A quit can race both receipt creation and the position transaction. A
    /// sample already belongs to its published path, even for a failed swap.
    func finishWriting() {
        flush()
        for libraryID in Set(pending.keys.map(\.libraryID)) {
            guard let state = moves[libraryID] else { continue }
            var held: [DocumentID: ReadingPositionStore.Held] = [:]
            for (id, sample) in pending where id.libraryID == libraryID {
                if let barrier = state.barrier(for: id) { held[id] = (sample, barrier) }
            }
            database.enqueueHeld(held, retrying: state.retry) { [weak self] error in self?.onWriteError?(error) }
        }
        database.waitForWrites()
    }

    func anchor(for id: DocumentID) async throws -> ReadingAnchor? {
        while true {
            try await waitForMove(of: id)
            if let pending = pending[id] { return pending.anchor }
            let previous = generation
            if isBlocked(id), let barrier = moves[id.libraryID]?.barrier(for: id) {
                let held = try await database.heldAnchor(for: id, after: barrier)
                try Task.checkCancellation()
                guard previous == generation else { continue }
                guard let held else { throw CocoaError(.fileReadUnknown) }
                return held
            }
            if let cached, cached.id == id { return cached.anchor }
            let anchor = try await database.anchor(for: id)
            try Task.checkCancellation()
            guard previous == generation else { continue }
            cached = (id, anchor)
            return anchor
        }
    }

    func contains(_ id: DocumentID) async throws -> Bool {
        while true {
            try await waitForMove(of: id)
            if isBlocked(id) || pending[id] != nil || (cached?.id == id && cached?.anchor != nil) { return true }
            let previous = generation
            let occupied = try await database.contains(id)
            guard previous == generation else { continue }
            return occupied
        }
    }

    /// Include held rows even before the first reader restore of this launch.
    /// Recovery itself is a write and must never run during an agent preview.
    func conflicts(with paths: NoteMovePaths) async throws -> Bool {
        let stored = try await database.conflicts(with: paths)
        return stored || pending.keys.contains(where: paths.occupiesDestination)
            || (cached.map { $0.anchor != nil && paths.occupiesDestination($0.id) } ?? false)
            || moves[paths.libraryID]?.blocked.contains(where: { paths.contains($0.relativePath) }) == true
    }

    fileprivate func hasPendingSample(for id: DocumentID) -> Bool {
        pending[id] != nil
    }

    func beginMove(_ renames: [DocumentID: DocumentID], in libraryID: UUID, operationID: UUID? = nil) {
        flush()
        // Only held samples survive flush. Follow navigation once, simultaneously,
        // before any callback can report the new path. Replaying SQLite never
        // remaps these samples a second time.
        var relocated: [DocumentID: ReadingPositionStore.Sample] = [:]
        for (source, target) in renames { relocated[target] = pending.removeValue(forKey: source) }
        for target in renames.values { pending[target] = relocated[target] }
        invalidate(in: libraryID)
        let state = state(in: libraryID)
        let move = Rename(renames, in: libraryID, operationID: operationID, stagedAt: nil)
        state.publishing = move
        state.published.append(move)
        state.revision &+= 1
        state.refresh()
    }

    func endMove(in libraryID: UUID) {
        guard let state = moves[libraryID] else { return }
        state.revision &+= 1
        state.wakeReaders()
        if !pending.isEmpty { flush() }
    }

    private func isBlocked(_ id: DocumentID) -> Bool {
        moves[id.libraryID]?.blocked.contains(id) == true
    }

    func holdChanges(_ paths: [DocumentID: DocumentID], in libraryID: UUID) {
        guard !paths.isEmpty else { return }
        let state = state(in: libraryID)
        guard state.published.last?.paths != paths else { return }
        state.published.append(Rename(paths, in: libraryID, operationID: nil, stagedAt: nil))
        state.revision &+= 1
        state.refresh()
        invalidate(in: libraryID)
    }

    /// The registry can know about a move before the Inbox is writable.
    func setDeferred(_ receipts: [ReviewReconcileSummary], in libraryID: UUID) {
        let state = state(in: libraryID)
        state.deferred = receipts.compactMap(Self.rename)
        state.revision &+= 1
        state.refresh()
        invalidate(in: libraryID)
    }

    private func waitForMove(of id: DocumentID) async throws {
        while let state = moves[id.libraryID], let active = state.publishing,
              active.paths[id] != nil || active.paths.values.contains(id) {
            await withCheckedContinuation { state.readers.append($0) }
        }
        try Task.checkCancellation()
    }

    private static func rename(_ summary: ReviewReconcileSummary) -> Rename? {
        guard !summary.renamedDocuments.isEmpty || summary.publishedPositionPaths?.isEmpty == false else { return nil }
        var paths: [DocumentID: DocumentID] = [:]
        for move in summary.renamedDocuments { paths[move.from] = move.to }
        return Rename(paths, in: summary.libraryID, operationID: summary.renameOperationID,
                      stagedAt: summary.renameStagedAt, published: summary.publishedPositionPaths)
    }

    /// Read the entire ordered queue before opening the launch note. A failed
    /// move only prevents reading its paths. Other notes can still restore.
    func recoverIfNeeded(in libraryID: UUID, inbox: ReviewInboxStore?, for document: DocumentID? = nil,
                         reconciling summary: ReviewReconcileSummary? = nil, recovering: Bool = false) async throws {
        let state = state(in: libraryID)
        guard !state.checked || summary != nil else { return }
        while true {
            try Task.checkCancellation()
            let previous = generation
            let revision = state.revision
            let receipts = await inbox?.pendingRenames(for: libraryID) ?? []
            try Task.checkCancellation()
            guard moves[libraryID] === state else { throw CancellationError() }
            guard previous == generation, revision == state.revision else { continue }
            let ordered = receipts.compactMap(Self.rename)
            do {
                if !ordered.isEmpty {
                    try await apply(ordered, in: libraryID, state: state, live: recovering ? nil : summary?.renameOperationID)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // A later failure needn't hold up acknowledgement of the head.
                if let operation = summary?.renameOperationID,
                   ordered.contains(where: { $0.operationID == operation }),
                   !state.retry.contains(where: { $0.operationID == operation }) { return }
                // anchor() and contains() check the remaining blocked paths.
                if document != nil, !state.blocked.isEmpty { return }
                throw error
            }
            guard moves[libraryID] === state else { throw CancellationError() }
            guard revision == state.revision else { continue }
            // The app can stop after the Inbox acknowledged a workspace
            // receipt but before the registry retired its copy.
            if !state.deferred.isEmpty {
                let version = generation
                let completed = try await database.completedMoves(in: libraryID, among: state.deferred.compactMap(\.operationID))
                try Task.checkCancellation()
                guard moves[libraryID] === state else { throw CancellationError() }
                guard version == generation, revision == state.revision else { continue }
                state.deferred.removeAll { move in move.operationID.map(completed.contains) == true }
                state.refresh()
            }
            if !state.loadedHeld {
                let version = generation
                let held = try await database.heldMoves(in: libraryID)
                try Task.checkCancellation()
                guard moves[libraryID] === state else { throw CancellationError() }
                guard version == generation, revision == state.revision else { continue }
                state.loadedHeld = true
                state.restored = held
                state.refresh()
            }
            state.checked = inbox != nil && state.blocked.isEmpty
            return
        }
    }

    func applyRenames(_ paths: [DocumentID: DocumentID], in libraryID: UUID, operationID: UUID?, stagedAt: Date?) async throws {
        guard let operationID else {
            holdChanges(paths, in: libraryID)
            throw CocoaError(.fileReadCorruptFile)
        }
        let state = state(in: libraryID)
        let receipt = Rename(paths, in: libraryID, operationID: operationID, stagedAt: stagedAt)
        var ordered = state.retry
        if let index = ordered.firstIndex(where: { $0.operationID == operationID }) {
            ordered[index] = receipt
        } else {
            ordered.append(receipt)
        }
        try await apply(ordered, in: libraryID, state: state, live: operationID)
    }

    private func apply(_ ordered: [Rename], in libraryID: UUID, state: Moves, live: UUID?) async throws {
        // Block the whole queue before the first suspension. A source appearing
        // in two receipts cannot be released between their transactions.
        state.receive(ordered, live: live)
        invalidate(in: libraryID)
        for receipt in ordered {
            guard let operation = receipt.operationID else { throw CocoaError(.fileReadCorruptFile) }
            try await database.applyRenames(receipt)
            guard moves[libraryID] === state else { throw CancellationError() }
            state.retry.removeAll { $0.operationID == operation }
            state.deferred.removeAll { $0.operationID == operation }
            if state.publishing?.operationID == operation { state.wakeReaders() }
            state.refresh()
            invalidate(in: libraryID)
            if !pending.isEmpty { flush() }
        }
    }

    func invalidate(in libraryID: UUID) {
        generation &+= 1
        if cached?.id.libraryID == libraryID { cached = nil }
    }

    func discard(in libraryID: UUID) {
        invalidate(in: libraryID)
        pending = pending.filter { $0.key.libraryID != libraryID }
        moves.removeValue(forKey: libraryID)?.wakeReaders()
    }

    func removeLibrary(_ id: UUID) async throws {
        discard(in: id)
        try await database.removeLibrary(id)
        invalidate(in: id)
    }
}

extension AppStore {
    func readerDidScroll(_ id: DocumentID, token: UInt64, source: Bool) {
        guard token == activeLoadToken, loadedDocument?.id == id, !sourceEditor.isEditing,
              !isPresentingWhatsNew, source == showSourceView else { return }
        readingPositionUnresolved = false
    }

    func persistCurrentAnchor(for id: DocumentID) {
        guard !readingPositionUnresolved, id == currentDocumentID, let library = library(for: id.libraryID), library.pendingReviewReset == nil,
              workspaceError == nil else { return }
        readingPositions.record(currentLiveAnchor, for: id)
    }

    func flushReadingPositions(leavingDocument: Bool = false) {
        passageSelection.flushReadingPosition()
        sourceEditor.readingPosition.flush()
        // Never turn the fallback after a failed read into a new saved position.
        // An actual scroll to the very top has already been recorded by the view.
        if leavingDocument, let id = currentDocumentID, displayedReadingDocument == id, currentLiveAnchor != ReadingAnchor() {
            persistCurrentAnchor(for: id)
        }
        readingPositions.flush()
    }

    func prepareReadingPosition(for id: DocumentID, token: UInt64, explicitAnchor: Bool = false, heading: Bool = false) async -> Bool {
        let anchor: ReadingAnchor?
        do {
            try await readingPositions.recoverIfNeeded(in: id.libraryID, inbox: reviewInboxStore, for: id)
            if explicitAnchor { return !Task.isCancelled && activeLoadToken == token && currentDocumentID == id }
            anchor = try await readingPositions.anchor(for: id)
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled, activeLoadToken == token, currentDocumentID == id else { return false }
            readingPositionUnresolved = true
            CrashReporting.record(error, operation: "reading_positions.load")
            showBanner("Neon Ink couldn’t restore your place. Reopen this note to try again.", kind: .warning)
            return true
        }
        guard !Task.isCancelled, activeLoadToken == token, currentDocumentID == id else { return false }
        readingPositionUnresolved = false
        currentLiveAnchor = anchor ?? ReadingAnchor()
        if !heading { pendingScrollTarget = anchor.map(ScrollTarget.anchor) ?? .characterOffset(0) }
        return true
    }

    func hasReadingPosition(_ id: DocumentID) async throws -> Bool {
        if readingPositions.hasPendingSample(for: id) { return true }
        do {
            try await readingPositions.recoverIfNeeded(in: id.libraryID, inbox: reviewInboxStore, for: id)
            return try await readingPositions.contains(id)
        } catch {
            throw ItemOperationError.unavailable
        }
    }
}
