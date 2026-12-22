import Foundation

/// Progress through one library's inventory, including files already in the index.
/// A nil update ends the operation, whether it committed, failed or was cancelled.
public struct SearchIndexProgress: Equatable, Sendable {
    public typealias Handler = @Sendable (SearchIndexProgress?) -> Void

    public let libraryID: UUID
    public let completed: Int
    public let total: Int
    public var fraction: Double { Double(completed) / Double(total) }
}

/// Keep fast launches silent and bound the main-thread work during long imports.
struct SearchIndexProgressReporter {
    private let publish: SearchIndexProgress.Handler?
    private var nextUpdate: ContinuousClock.Instant
    private var visibleLibraryID: UUID?

    init(_ publish: SearchIndexProgress.Handler?, start: ContinuousClock.Instant = .now) {
        self.publish = publish
        self.nextUpdate = start + .milliseconds(500)
    }

    mutating func update(libraryID: UUID, completed: Int, total: Int, now: ContinuousClock.Instant = .now) {
        guard let publish, total > 0 else { return }
        let switchingLibrary = visibleLibraryID != nil && libraryID != visibleLibraryID
        guard switchingLibrary || now >= nextUpdate,
              visibleLibraryID != nil || completed < total else { return }
        visibleLibraryID = libraryID
        nextUpdate = now + .milliseconds(100)
        publish(SearchIndexProgress(libraryID: libraryID, completed: completed, total: total))
    }

    func finish() {
        if visibleLibraryID != nil { publish?(nil) }
    }
}
