import Foundation
import NeonInkCore

/// A second enqueue may return while the first worker is still draining both
/// scans. Keep the earliest metadata for each path until all enqueues settle.
@MainActor
final class LibraryIndexUpdates {
    /// Use a common clock so a multi-library query can watch its newest
    /// relevant update without enumerating the notes in its result.
    struct Revisions {
        var content = 0
        var dates = 0
        var tags = 0
        var aliases = 0

        mutating func record(_ changes: Changes, at version: Int) {
            if changes.content { content = version }
            if changes.dates { dates = version }
            if changes.tags { tags = version }
            if changes.aliases { aliases = version }
        }

        func revision(for query: DocumentSearchQuery) -> Int {
            max(Changes(content: true).affects(query) ? content : 0,
                Changes(dates: true).affects(query) ? dates : 0,
                Changes(tags: true).affects(query) ? tags : 0)
        }
    }

    struct Changes {
        var content = false
        var dates = false
        var tags = false
        var aliases = false
        var links = false

        static let all = Changes(content: true, dates: true, tags: true, aliases: true, links: true)
        var hasChanges: Bool { content || dates || tags || aliases || links }

        func affects(_ query: DocumentSearchQuery) -> Bool {
            if tags && (query.untagged || !query.requiredTags.isEmpty || !query.excludedTags.isEmpty) { return true }
            if dates && query.hasDateFilter { return true }
            return content && (!query.text.isEmpty || query.predicates.contains {
                switch $0 {
                case .attachment, .task: true
                case .modified: false
                }
            })
        }
    }

    private var before: [DocumentID: IndexedNoteMetadata]? = [:]
    private var effects = Changes()
    private var generation = 0
    private var failed = false
    private var issued: Task<Task<Void, Never>?, Never>?
    private var settled: Task<Void, Never>?

    func schedule(
        _ coordinator: SearchIndexCoordinator, previousRevisions: [DocumentID: String]?, contentChanged: Bool, datesChanged: Bool,
        enqueue: @escaping @MainActor (@escaping @MainActor () -> Void) -> Task<Void, Never>?,
        publish: @escaping @MainActor (Changes, Bool) -> Void
    ) -> Task<Void, Never> {
        generation &+= 1
        let token = generation
        effects.content = effects.content || contentChanged
        effects.dates = effects.dates || datesChanged
        if previousRevisions == nil { before = nil }

        // Serialize only the metadata read and handoff. The coordinator still
        // receives new work during a sync and can coalesce overlapping batches.
        let earlier = issued
        var succeeded = false
        let issue = Task {
            _ = await earlier?.value
            if let previousRevisions, let prior = before {
                let missing = Set(previousRevisions.keys).subtracting(prior.keys)
                if !missing.isEmpty {
                    // A previous worker can read ahead of the watcher. Equal
                    // metadata then says nothing about the published catalog.
                    if let next = try? await coordinator.currentIndex()?.metadata(for: missing),
                       missing.allSatisfy({ next[$0]?.revision == previousRevisions[$0] }) {
                        before?.merge(next) { first, _ in first }
                    } else {
                        before = nil
                    }
                }
            }
            return enqueue { succeeded = true }
        }
        issued = issue
        let previous = settled
        let finish = Task {
            let task = await issue.value
            await task?.value
            await previous?.value
            if !succeeded { failed = true }
            guard generation == token else { return }
            if let before, !failed, let after = try? await coordinator.currentIndex()?.metadata(for: Set(before.keys)) {
                effects.tags = before.contains { after[$0.key]?.tags != $0.value.tags }
                effects.aliases = before.contains { after[$0.key]?.aliases != $0.value.aliases }
                // Even a surviving link can have a new excerpt or source revision.
                effects.links = effects.content && (before.values.contains(where: \.hasLinks) || after.values.contains(where: \.hasLinks))
            } else {
                // Discovery, recovery or an unavailable metadata read.
                effects = .all
            }
            guard generation == token else { return }
            publish(effects, failed)
        }
        settled = finish
        return finish
    }
}
