import Foundation
import NeonInkCore

extension AppStore {
    /// Every scan entry point awaits the same preparation, including manual refresh
    /// and saves from a reader that became interactive before launch finished.
    func restoreCheckpoints(generation: UInt64) async {
        for id in libraries.map(\.id) {
            guard !Task.isCancelled, monitoringGeneration == generation else { return }
            guard let library = library(for: id), libraryBaselines[id] == nil else { continue }
            do {
                let checkpoint = try await checkpoints.load(for: library)
                guard monitoringGeneration == generation, !Task.isCancelled,
                      let current = self.library(for: id), current.rootIdentity == library.rootIdentity,
                      current.rootPath == library.rootPath, current.exclusions == library.exclusions,
                      current.pendingReviewReset == nil, libraryBaselines[id] == nil else { continue }
                guard let checkpoint else {
                    // The registry can survive a lost checkpoint or a change
                    // of exclusions. A verified root still owns its handoff.
                    workspaceMoves[id] = workspaceMoves[id]?.afterCheckpoint(nil)
                    continue
                }
                libraryBaselines[id] = checkpoint.baseline
                checkpointGenerations[id] = checkpoint.generation
                if workspaceMoves[id]?.generation == checkpoint.generation {
                    recoveringMoves.insert(id)
                    needsFullCheckpoint.insert(id)
                } else {
                    workspaceMoves[id] = workspaceMoves[id]?.afterCheckpoint(checkpoint.generation)
                }
            } catch {
                if !Task.isCancelled { CrashReporting.record(error, operation: "checkpoint.load") }
            }
        }
    }

    /// Keep this after scheduling search and updating the reader, within the same
    /// ordered turn. A failed publication leaves the next write in full mode.
    func commitCheckpoint(
        for library: LibraryRecord, previous: LibraryBaseline?, replacements: Set<DocumentID>?,
        currentRoot: @MainActor () -> LibraryRecord?
    ) async {
        let id = library.id
        guard let baseline = libraryBaselines[id] else { return }
        do {
            // Commit navigation first. Its receipt names the last durable inventory.
            // A crash on either side is unambiguous when we reopen the checkpoint.
            if workspaceMoves[id] != nil { try persistCurrentState() }
            let expected = checkpointGenerations[id]
            guard let committed = try await checkpoints.save(baseline, for: library, replacing: expected,
                                                             previous: previous, replacements: replacements),
                checkpointGenerations[id] == expected, let registered = self.library(for: id),
                registered.rootIdentity == library.rootIdentity, registered.pendingReviewReset == nil else { return }
            // The same folder can be reconnected at a different path while SQLite
            // commits. Keep its durable generation even if that turn is superseded.
            checkpointGenerations[id] = committed
            if let receipt = workspaceMoves[id] {
                workspaceMoves[id] = receipt.afterCheckpoint(committed)
                scheduleSave()
            }
            if currentRoot()?.exclusions == library.exclusions { needsFullCheckpoint.remove(id) }
        } catch {
            if !Task.isCancelled { CrashReporting.record(error, operation: "checkpoint.save") }
        }
    }

    func forgetCheckpoint(_ id: UUID) {
        checkpointGenerations[id] = nil
        if workspaceMoves[id]?.deferred.isEmpty == false {
            readingPositions.setDeferred([], in: id)
        }
        workspaceMoves[id] = nil
        needsFullCheckpoint.remove(id)
        recoveringMoves.remove(id)
    }
}
