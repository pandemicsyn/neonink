import Foundation
import NeonInkCore

extension ReviewInboxController {
    /// Recheck registrations after each suspension. A root may have been blocked or removed during a scan.
    func startRefresh(
        ready: Task<Void, Never>, monitor: LibraryChangeMonitor, libraryIDs: [UUID],
        isCurrent: @escaping () -> Bool,
        registration: @escaping (UUID) -> (LibraryRecord, LibraryBaseline?)?,
        isRegistered: @escaping (UUID) -> Bool,
        drain: @escaping () async -> Void,
        refresh: @escaping () async -> Void
    ) {
        refreshTask?.cancel()
        isRefreshing = true
        refreshTask = Task { [weak self] in
            defer {
                if !Task.isCancelled, isCurrent() { self?.isRefreshing = false }
            }
            await ready.value
            for id in libraryIDs {
                guard !Task.isCancelled, isCurrent() else { return }
                guard registration(id) != nil else { continue }
                let monitored = await monitor.isMonitoring(libraryID: id)
                guard !Task.isCancelled, isCurrent() else { return }
                guard let (library, baseline) = registration(id) else { continue }
                if monitored {
                    _ = await monitor.rescan(libraryID: id, forceFullHash: true)
                } else {
                    _ = await monitor.startMonitoring(library, baseline: baseline)
                }
                // A superseding refresh shares the same monitor registration.
                if !isCurrent() || !isRegistered(id) { await monitor.stopMonitoring(libraryID: id) }
                guard !Task.isCancelled, isCurrent() else { return }
            }
            guard !Task.isCancelled, isCurrent() else { return }
            await drain()
            guard !Task.isCancelled, isCurrent() else { return }
            await refresh()
        }
    }
}
