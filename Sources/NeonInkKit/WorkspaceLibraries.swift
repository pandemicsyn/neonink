import Foundation
import NeonInkCore

public enum WorkspaceLibraries {
    public enum Candidate {
        case unavailable
        case overlap(LibraryOverlap)
        case available(URL)
    }

    public static func validate(_ url: URL, among libraries: [LibraryRecord], reconnecting id: UUID? = nil) -> Candidate {
        let canonical = LibraryFileSystem.canonicalDirectoryURL(for: url)
        guard LibraryFileSystem.isDirectoryAvailable(canonical) else { return .unavailable }
        if let overlap = LibraryFileSystem.detectOverlap(
            candidateURL: canonical, existingLibraries: libraries, ignoringLibraryID: id
        ) {
            return .overlap(overlap)
        }
        return .available(canonical)
    }

    /// Save the proposed catalog before exposing a new scan policy to readers.
    @MainActor
    public static func changingExclusions(
        _ patterns: [String], for id: UUID, in libraries: [LibraryRecord],
        persist: ([LibraryRecord]) throws -> Void
    ) rethrows -> [LibraryRecord]? {
        guard let index = libraries.firstIndex(where: { $0.id == id }) else { return nil }
        let cleaned = LibraryExclusionsDraft(patterns: patterns).patterns
        guard libraries[index].exclusions != cleaned else { return nil }
        var updated = libraries
        updated[index].exclusions = cleaned
        try persist(updated)
        return updated
    }

    public enum MonitoringChange {
        case added
        case exclusionsChanged
    }

    /// Resolve the current record after subscription and recheck membership after the scan.
    @MainActor
    public static func monitor(
        _ change: MonitoringChange, libraryID: UUID, using monitor: LibraryChangeMonitor,
        after subscription: Task<Void, Never>, baseline: @escaping @MainActor () -> LibraryBaseline? = { nil },
        currentLibrary: @escaping @MainActor () -> LibraryRecord?
    ) -> Task<Void, Never> {
        Task {
            await subscription.value
            guard !Task.isCancelled, let library = currentLibrary(), library.id == libraryID else { return }
            switch change {
            case .added:
                _ = await monitor.startMonitoring(library, baseline: nil)
            case .exclusionsChanged:
                _ = await monitor.updateLibrary(library, baseline: baseline())
            }
            if Task.isCancelled || currentLibrary()?.id != libraryID {
                await monitor.stopMonitoring(libraryID: libraryID)
            }
        }
    }
}
