import Foundation
import os

/// In-memory ordering within one registration. A reconnect or restart starts a new session.
public struct LibraryChangeVersion: Equatable, Sendable {
    public let sessionID: UUID
    public let number: UInt64
}

/// Allows a consumer to check a queued delivery again immediately before publication.
final class LibraryChangeSession: Sendable {
    let id = UUID()
    private let active = OSAllocatedUnfairLock(initialState: true)
    var isActive: Bool { active.withLock { $0 } }
    func invalidate() { active.withLock { $0 = false } }
}

/// A delta is valid only against the snapshot from which it was computed. A subscriber
/// can supply its actual last publication even if it rejected an earlier delivery.
public struct LibraryChangeUpdate: Sendable {
    public let version: LibraryChangeVersion
    public let predecessor: LibraryChangeVersion?
    public var libraryID: UUID { change.libraryID }
    public var isCurrentSession: Bool { session.isActive }
    public internal(set) var isRecovery = false

    package internal(set) var change: LibraryChangeEvent
    var coldStartBaseline: LibraryBaseline?
    let session: LibraryChangeSession
    let rootPath: String
    let rootIdentity: LibraryRootIdentity?
    let exclusions: [String]

    package func matches(_ library: LibraryRecord) -> Bool {
        if let registered = library.rootIdentity, let rootIdentity, !registered.matches(rootIdentity) { return false }
        return isCurrentSession && library.id == libraryID && library.rootPath == rootPath
            && LibraryFileSystem.normalizedExclusions(library.exclusions) == exclusions
    }

    /// Reconcile gaps against the consumer's own inventory. With no inventory, an
    /// incremental replay is a fresh baseline and must never carry an old rename.
    @concurrent
    public func event(after previous: LibrarySnapshot?, baseline: LibraryBaseline? = nil) async -> LibraryChangeEvent? {
        if case .stopped = change { return change }
        guard isCurrentSession else { return nil }
        if let applied = previous?.monitorVersion, applied.sessionID == version.sessionID,
           applied.number >= version.number { return nil }
        guard var snapshot = change.snapshot else { return change }
        if let previous, previous.libraryID == libraryID {
            // An independently scanned snapshot can be newer than this queued delivery.
            if previous.monitorVersion == nil, previous.capturedAt >= snapshot.capturedAt { return nil }
            if case .baseline = change, !isRecovery { return change }
            // The device number can change on remount, or be reused by a different
            // volume. Only use the UUID when both observations verified the root.
            if let oldRoot = previous.verifiedRootIdentity, let newRoot = snapshot.verifiedRootIdentity {
                guard oldRoot.matches(newRoot) else { return .baseline(snapshot) }
            } else if let oldRoot = previous.scannedRootIdentity, oldRoot != snapshot.scannedRootIdentity {
                return .baseline(snapshot)
            }
            if let predecessor, predecessor == previous.monitorVersion, !isRecovery, !previous.hasSubscriberCloudHistory {
                return change
            }
            let baseline = LibraryBaseline(reconciling: previous, with: snapshot)
            snapshot.recoverCloudHistory(from: baseline)
            return .updated(snapshot: snapshot, reconciliation: LibraryReconciler.reconcile(baseline: baseline, current: snapshot))
        }
        if let baseline, baseline.libraryID == libraryID {
            if baseline == coldStartBaseline { return change }
            snapshot.recoverCloudHistory(from: baseline)
            return .coldStart(snapshot: snapshot, reconciliation: LibraryReconciler.reconcile(baseline: baseline, current: snapshot))
        }
        if case .coldStart = change, !isRecovery || change.reconciliation?.renamed.isEmpty == true {
            return change
        }
        return .baseline(snapshot)
    }
}

private extension LibrarySnapshot {
    mutating func recoverCloudHistory(from baseline: LibraryBaseline) {
        guard !unlistedFolders.isEmpty || !pendingPaths.isEmpty else { return }
        // Keep the subscriber's last published revision for the eventual listing.
        // A revision seen only by the monitor must not hide an intervening edit.
        let latest = pendingPaths
        rememberCloudHistory(from: baseline)
        // Keep each revision paired with the identity seen by that subscriber.
        pendingPaths.merge(latest) { known, newer in known.lastRevision == nil ? newer : known }
        // Until the listings agree, the monitor's next delta can still miss a
        // previously known child or its last downloaded revision.
        hasSubscriberCloudHistory = pendingPaths != latest
    }
}

/// The wake stream carries no data. One pending wake suffices, even if an overflow
/// was the last notification. Drain the bounded FIFO first, promoting one coalesced
/// current state per affected library as room opens so a busy neighbor cannot starve it.
final class LibraryChangeSubscription: Sendable {
    private struct Pending {
        var events: [LibraryChangeUpdate] = []
        var overflow: [UUID: LibraryChangeUpdate] = [:]
        var order: ArraySlice<UUID> = []

        mutating func enqueue(_ update: LibraryChangeUpdate, limit: Int) -> Bool {
            if events.count < limit {
                events.append(update)
                return false
            }
            var recovery = update
            recovery.isRecovery = true
            if overflow.updateValue(recovery, forKey: update.libraryID) == nil {
                order.append(update.libraryID)
            }
            return true
        }

        mutating func dequeue() -> LibraryChangeUpdate? {
            guard !events.isEmpty else { return nil }
            let update = events.removeFirst()
            if let id = order.popFirst(), let recovery = overflow.removeValue(forKey: id) {
                events.append(recovery)
            }
            return update
        }
    }

    let libraryFilter: UUID?
    let wake: AsyncStream<Void>.Continuation
    private let limit: Int
    private let pending = OSAllocatedUnfairLock(initialState: Pending())

    init(libraryFilter: UUID?, limit: Int, wake: AsyncStream<Void>.Continuation) {
        self.libraryFilter = libraryFilter
        self.limit = limit
        self.wake = wake
    }

    /// Each overflow requests verification, even if we can reuse the same recovery slot.
    func send(_ update: LibraryChangeUpdate) -> Bool {
        guard libraryFilter == nil || libraryFilter == update.libraryID else { return false }
        let dropped = pending.withLock { $0.enqueue(update, limit: limit) }
        wake.yield(())
        return dropped
    }

    func stream<Output: Sendable>(
        wakes: AsyncStream<Void>,
        transform: @escaping @Sendable (LibraryChangeUpdate) async -> Output?
    ) -> AsyncStream<Output> {
        AsyncStream(unfolding: { [self] in
            var signals = wakes.makeAsyncIterator()
            while !Task.isCancelled {
                if let update = pending.withLock({ $0.dequeue() }) {
                    if !update.isCurrentSession {
                        guard case .stopped = update.change else { continue }
                    }
                    if let result = await transform(update), !Task.isCancelled { return result }
                } else if await signals.next() == nil {
                    return nil
                }
            }
            return nil
        }, onCancel: { [wake] in wake.finish() })
    }
}
