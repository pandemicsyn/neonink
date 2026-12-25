import Foundation
import os

protocol SearchBatchInput: Sendable {
    var fileSize: Int64 { get }
}

extension DocumentItem: SearchBatchInput {}
extension PinnedFileAccess.DiscoveredFile: SearchBatchInput {}

/// Only the caller writes SQLite or collects MCP results, in discovery order.
/// Parallel workers prepare bounded batches and join before a pinned root closes.
enum SearchDocumentBatches {
    static let maximumCount = 128
    static let byteBudget: Int64 = 8 * 1024 * 1024

    static func endIndex(in items: [some SearchBatchInput], startingAt start: Int) -> Int {
        var remaining = byteBudget
        var end = start
        while end < items.count, end - start < maximumCount {
            let size = max(0, items[end].fileSize)
            if end > start, size > remaining { break }
            remaining -= size
            end += 1
        }
        return end
    }

    static func process<Input: SearchBatchInput, Record: Sendable>(
        _ items: [Input],
        serial: Bool,
        prepare: @Sendable (Input) -> Record,
        write: (Input, Record) throws -> Void
    ) throws {
        let workers = serial ? 1 : min(4, max(1, ProcessInfo.processInfo.activeProcessorCount - 1))
        var start = 0
        while start < items.count {
            if Task.isCancelled { throw LibraryScanError.cancelled }
            let end = endIndex(in: items, startingAt: start)
            let batch = items[start..<end]
            if workers == 1 || batch.count < 4 {
                for item in batch {
                    if Task.isCancelled { throw LibraryScanError.cancelled }
                    try write(item, autoreleasepool { prepare(item) })
                }
            } else {
                // Claim large documents first to avoid leaving one worker with all
                // the long reads at the end of a batch. Each parser is local to a file.
                let pending = OSAllocatedUnfairLock(initialState: batch.indices.sorted { batch[$0].fileSize < batch[$1].fileSize })
                let ready = OSAllocatedUnfairLock(initialState: [(Int, Record)]())
                let drive = ICloudDrive.current
                DispatchQueue.concurrentPerform(iterations: workers) { _ in
                    while let position = pending.withLock({ $0.popLast() }) {
                        let record = ICloudDrive.$current.withValue(drive) { autoreleasepool { prepare(batch[position]) } }
                        ready.withLock { $0.append((position, record)) }
                    }
                }
                for (position, record) in ready.withLock({ $0.sorted { $0.0 < $1.0 } }) {
                    if Task.isCancelled { throw LibraryScanError.cancelled }
                    try write(batch[position], record)
                }
            }
            start = end
        }
        if Task.isCancelled { throw LibraryScanError.cancelled }
    }
}
