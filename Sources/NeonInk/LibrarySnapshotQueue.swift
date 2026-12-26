import Foundation

/// A scan builds on the previous scan for its library, even across monitor restarts.
/// A cancelled waiter still takes and releases its turn so successors cannot get stuck.
@MainActor final class LibrarySnapshotQueue {
    private var waiters: [UUID: ArraySlice<CheckedContinuation<Void, Never>>] = [:]

    func withTurn(for libraryID: UUID, perform: @MainActor () async -> Void) async {
        if waiters[libraryID] != nil {
            await withCheckedContinuation { waiters[libraryID]?.append($0) }
        } else {
            waiters[libraryID] = []
        }
        defer {
            if let next = waiters[libraryID]?.popFirst() {
                next.resume()
            } else {
                waiters[libraryID] = nil
            }
        }
        guard !Task.isCancelled else { return }
        await perform()
    }
}
