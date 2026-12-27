import Foundation
import NeonInkCore

/// Keep the open note and any edits still in the debounce interval. Scrolling never
/// mutates an observable library record or schedules a workspace save.
@MainActor
final class ReadingPositions {
    let database: ReadingPositionStore
    var onWriteError: ((Error) -> Void)?
    private var cached: (id: DocumentID, anchor: ReadingAnchor?)?
    private var pending: [DocumentID: ReadingAnchor] = [:]
    private var delay: Task<Void, Never>?
    private var generation: UInt64 = 0
    private final class Move {
        var depth = 0
        var paths: Set<DocumentID> = []
        var readers: [CheckedContinuation<Void, Never>] = []

        func wakeReaders() {
            for reader in readers { reader.resume() }
            readers.removeAll()
        }
    }

    private var moving: [UUID: Move] = [:]
    private struct Blocked {
        var paths: Set<DocumentID> = []
        var retry: ReadingPositionStore.Rename?
    }

    private var blocked: [UUID: Blocked] = [:]
    private var checkedForRecovery: Set<UUID> = []

    init(persistence: PersistenceStore) {
        database = ReadingPositionStore(databaseURL: persistence.positionsDatabaseURL)
    }

    func record(_ anchor: ReadingAnchor, for id: DocumentID) {
        if cached?.id == id, cached?.anchor == anchor { return }
        generation &+= 1
        cached = (id, anchor)
        pending[id] = anchor
        delay?.cancel()
        delay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            self?.flush()
        }
    }

    func flush() {
        delay?.cancel()
        delay = nil
        let changes: [DocumentID: ReadingAnchor]
        if moving.isEmpty, blocked.isEmpty {
            changes = pending
            pending = [:]
        } else {
            changes = pending.filter { !isMoving($0.key) && !isBlocked($0.key) }
            for id in changes.keys { pending[id] = nil }
        }
        database.enqueue(changes) { [weak self] error in self?.onWriteError?(error) }
    }

    /// At quit there may be no more scans to retry a failed SQLite move. The
    /// move must commit before any subsequent scroll can replace a source row.
    func finishWriting() {
        for (libraryID, failure) in blocked where moving[libraryID] == nil {
            guard let retry = failure.retry else { continue }
            let held = pending.filter { $0.key.libraryID == libraryID }
            guard !held.isEmpty else { continue }
            for id in held.keys { pending[id] = nil }
            database.enqueue(held, after: retry) { [weak self] error in self?.onWriteError?(error) }
        }
        database.waitForWrites()
    }

    func anchor(for id: DocumentID) async throws -> ReadingAnchor? {
        while true {
            try await waitForMove(of: id)
            if let pending = pending[id] { return pending }
            guard !isBlocked(id) else { throw CocoaError(.fileReadUnknown) }
            if let cached, cached.id == id { return cached.anchor }
            let previous = generation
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

    /// Publication remaps navigation synchronously. Reads and samples under the new
    /// paths wait for the corresponding Inbox operation to commit its SQLite move.
    func beginMove(_ renames: [DocumentID: DocumentID], in libraryID: UUID) {
        flush()
        invalidate(in: libraryID)
        let move = moving[libraryID] ?? Move()
        move.depth += 1
        move.paths.formUnion(renames.keys)
        move.paths.formUnion(renames.values)
        moving[libraryID] = move
    }

    func endMove(in libraryID: UUID) {
        moving[libraryID]?.depth -= 1
        guard moving[libraryID]?.depth == 0, let move = moving.removeValue(forKey: libraryID) else { return }
        move.wakeReaders()
        if !pending.isEmpty { flush() }
    }

    private func isMoving(_ id: DocumentID) -> Bool {
        moving[id.libraryID]?.paths.contains(id) == true
    }

    private func isBlocked(_ id: DocumentID) -> Bool {
        blocked[id.libraryID]?.paths.contains(id) == true
    }

    func holdChanges(_ moves: [DocumentID: DocumentID], in libraryID: UUID, retry: ReadingPositionStore.Rename? = nil) {
        guard !moves.isEmpty else { return }
        // Until the receipt can be retried, writing a new sample at B could
        // destroy the only copy of B's pre-swap position, which belongs at A.
        let paths = Set(moves.keys).union(moves.values)
        var failure = blocked[libraryID] ?? Blocked()
        failure.paths.formUnion(paths)
        // More than one outstanding receipt requires the Inbox to order them.
        failure.retry = failure.paths == paths ? retry : nil
        blocked[libraryID] = failure
        checkedForRecovery.remove(libraryID)
    }

    private func waitForMove(of id: DocumentID) async throws {
        while isMoving(id) {
            await withCheckedContinuation { moving[id.libraryID]?.readers.append($0) }
        }
        try Task.checkCancellation()
    }

    /// The launch document can open before the first reconciliation. Finish the
    /// position part of an interrupted swap before looking up either of its paths.
    func recoverIfNeeded(in libraryID: UUID, inbox: ReviewInboxStore?) async throws {
        guard let inbox, !checkedForRecovery.contains(libraryID), moving[libraryID] == nil else { return }
        let previous = generation
        let receipt = await inbox.pendingRename(for: libraryID)
        try Task.checkCancellation()
        guard previous == generation else { return }
        if let receipt, let operationID = receipt.renameOperationID, !receipt.renamedDocuments.isEmpty {
            var moves: [DocumentID: DocumentID] = [:]
            for move in receipt.renamedDocuments { moves[move.from] = move.to }
            try await applyRenames(moves, in: libraryID, operationID: operationID, stagedAt: receipt.renameStagedAt)
        }
        checkedForRecovery.insert(libraryID)
    }

    func applyRenames(_ moves: [DocumentID: DocumentID], in libraryID: UUID, operationID: UUID?, stagedAt: Date?) async throws {
        beginMove(moves, in: libraryID)
        let move = moving[libraryID]
        let rename = ReadingPositionStore.Rename(moves, in: libraryID, operationID: operationID, stagedAt: stagedAt)
        defer { if moving[libraryID] === move { endMove(in: libraryID) } }
        do {
            try await database.applyRenames(rename)
            guard let move, moving[libraryID] === move else { return }
            if var failure = blocked[libraryID] {
                failure.paths.subtract(moves.keys)
                failure.paths.subtract(moves.values)
                failure.retry = nil
                blocked[libraryID] = failure.paths.isEmpty ? nil : failure
            }
            // A live move has caught up with the published paths. New samples
            // can now flush, even if the rest of reconciliation is still busy.
            // An older receipt may precede another move of the same paths.
            if stagedAt == nil {
                move.paths.subtract(moves.keys)
                move.paths.subtract(moves.values)
                move.wakeReaders()
                if !pending.isEmpty { flush() }
            }
        } catch {
            guard moving[libraryID] === move else { throw error }
            holdChanges(moves, in: libraryID, retry: rename)
            throw error
        }
    }

    func invalidate(in libraryID: UUID) {
        generation &+= 1
        if cached?.id.libraryID == libraryID { cached = nil }
    }

    func discard(in libraryID: UUID) {
        invalidate(in: libraryID)
        pending = pending.filter { $0.key.libraryID != libraryID }
        blocked[libraryID] = nil
        checkedForRecovery.remove(libraryID)
        moving.removeValue(forKey: libraryID)?.wakeReaders()
    }

    func removeLibrary(_ id: UUID) async throws {
        discard(in: id)
        try await database.removeLibrary(id)
        invalidate(in: id)
    }
}

extension AppStore {
    func persistCurrentAnchor(for id: DocumentID) {
        guard id == currentDocumentID, let library = library(for: id.libraryID), library.pendingReviewReset == nil,
              workspaceError == nil else { return }
        readingPositions.record(currentLiveAnchor, for: id)
    }

    func flushReadingPositions(leavingDocument: Bool = false) {
        passageSelection.flushReadingPosition()
        sourceEditor.readingPosition.flush()
        // Never turn the fallback after a failed read into a new saved position.
        // An actual scroll to the very top has already been recorded by the view.
        if leavingDocument, let id = currentDocumentID, loadedDocument?.id == id, currentLiveAnchor != ReadingAnchor() {
            persistCurrentAnchor(for: id)
        }
        readingPositions.flush()
    }

    func prepareReadingPosition(for id: DocumentID, token: UInt64, explicitAnchor: Bool = false, heading: Bool = false) async -> Bool {
        let anchor: ReadingAnchor?
        do {
            try await readingPositions.recoverIfNeeded(in: id.libraryID, inbox: reviewInboxStore)
            if explicitAnchor { return !Task.isCancelled && activeLoadToken == token && currentDocumentID == id }
            anchor = try await readingPositions.anchor(for: id)
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled, activeLoadToken == token, currentDocumentID == id else { return false }
            CrashReporting.record(error, operation: "reading_positions.load")
            showBanner("Neon Ink couldn’t restore your place. Reopen this note to try again.", kind: .warning)
            return true
        }
        guard !Task.isCancelled, activeLoadToken == token, currentDocumentID == id else { return false }
        currentLiveAnchor = anchor ?? ReadingAnchor()
        if !heading { pendingScrollTarget = anchor.map(ScrollTarget.anchor) ?? .characterOffset(0) }
        return true
    }

    func hasReadingPosition(_ id: DocumentID) async throws -> Bool {
        do {
            try await readingPositions.recoverIfNeeded(in: id.libraryID, inbox: reviewInboxStore)
            return try await readingPositions.contains(id)
        } catch {
            throw ItemOperationError.unavailable
        }
    }
}
