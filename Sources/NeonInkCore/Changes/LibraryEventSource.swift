import Foundation

/// A source filters changes against the canonical root and normalized exclusions.
public enum LibraryInvalidation: Equatable, Sendable {
    case ignore
    case rescanPaths(Set<String>)
    case fullRescan(rootChanged: Bool)
}

public protocol LibraryObservation: Sendable {
    func stop()
}

public protocol LibraryEventSource: Sendable {
    /// Captured before scanning so a replay-capable source can cover changes during the scan.
    func currentEventID() -> UInt64?

    /// Return nil if observation fails. The monitor rechecks the root and retries with
    /// a capped delay without waiting for another scan, then verifies the library on attachment.
    /// A nil event ID requests observation from now on.
    func observe(
        rootPath: String,
        libraryID: UUID,
        normalizedExclusions: [String],
        sinceEventID: UInt64?,
        onChange: @escaping @Sendable (LibraryInvalidation) -> Void
    ) -> (any LibraryObservation)?
}

func defaultLibraryEventSource(configuration: LibraryChangeMonitorConfiguration) -> (any LibraryEventSource)? {
    #if os(macOS)
        FSEventsSource(latency: configuration.fsEventsLatency)
    #else
        nil
    #endif
}
