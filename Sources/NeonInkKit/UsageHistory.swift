import Darwin
import Foundation
import Observation
import os
import SQLite3

/// Only numeric measurements cross the provider boundary. Child tasks inherit
/// their own request's meter even when several suggestions overlap.
package final class RequestMeter: Sendable {
    @TaskLocal package static var current: RequestMeter?
    struct Reading: Sendable {
        var sent = false
        var tokens: Int?
        var dollars: Double?
    }

    let reading = OSAllocatedUnfairLock(initialState: Reading())
    package func sent() { reading.withLock { $0.sent = true } }

    package func report(tokens: Int?, dollars: Double? = nil, accumulate: Bool = false) {
        reading.withLock {
            if let tokens, (0...1_000_000_000).contains(tokens) { $0.tokens = tokens + (accumulate ? $0.tokens ?? 0 : 0) }
            if let dollars, dollars.isFinite, (0...10000).contains(dollars) { $0.dollars = dollars + (accumulate ? $0.dollars ?? 0 : 0) }
        }
    }
}

package enum UsageMetric: String, Sendable {
    case words, notes, opens, readingSeconds, shown, accepted, acceptedWords
    case recordings, seconds, spokenWords, edits, searches, previews, articles
    case suggestions, voice, utility, tokens, nanoDollars, unpriced
}

package struct UsageRow: Sendable {
    package let day: Int
    package let provider: String
    package let metric: UsageMetric
    package let value: Int
}

@MainActor @Observable
package final class UsageHistory {
    private let file: URL
    private let queue = DispatchQueue(label: "app.neonink.usage", qos: .utility)
    package private(set) var enabled: Bool
    private var writeFailed = false
    private var readFailed = false
    private var settingsFailed = false
    private var clearFailed = false
    package var failed: Bool { writeFailed || readFailed || settingsFailed || clearFailed }
    @ObservationIgnored package private(set) var epoch = 0
    // A pause invalidates ongoing requests but preserves already counted activity.
    @ObservationIgnored private var clearGeneration = 0
    private struct Bucket: Hashable, Sendable {
        let day: Int
        let provider: String
        let metric: UsageMetric
    }

    @ObservationIgnored private var pending: [Bucket: Int] = [:]
    /// Typing updates this counter without publishing changes to the reader.
    @ObservationIgnored private var pendingWords = 0
    @ObservationIgnored private var firstWord = Date.distantPast
    @ObservationIgnored private var timer: Task<Void, Never>?

    package func typed(_ count: Int) {
        guard count > 0, enabled else { return }
        if pendingWords == 0 { firstWord = .now }
        pendingWords += count
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard timer == nil else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.flush()
        }
    }

    private func flush() {
        timer?.cancel()
        timer = nil
        if pendingWords > 0 {
            pending[Bucket(day: Self.day(firstWord), provider: "", metric: .words), default: 0] += pendingWords
            pendingWords = 0
        }
        guard !pending.isEmpty else { return }
        persist(pending)
        pending = [:]
    }

    @ObservationIgnored private var outstanding = 0
    package var needsFlush: Bool { timer != nil || outstanding > 0 }

    package func finish() async {
        flush()
        await withCheckedContinuation { done in
            queue.async { done.resume() }
        }
    }

    package init(stateURL: URL) {
        file = stateURL.deletingLastPathComponent().appendingPathComponent("usage.sqlite")
        enabled = !FileManager.default.fileExists(atPath: file.appendingPathExtension("disabled").path)
    }

    package func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        flush()
        let marker = file.appendingPathExtension("disabled")
        do {
            if value { try UsageDatabase.removeIfPresent(marker) }
            else {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: marker, options: .atomic)
            }
            epoch += 1
            enabled = value
            settingsFailed = false
        } catch { settingsFailed = true }
    }

    package static func day(_ date: Date) -> Int {
        let c = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: date)
        return (c.year ?? 0) * 10000 + (c.month ?? 0) * 100 + (c.day ?? 0)
    }

    package func measure<T>(_ metric: UsageMetric, provider: String, _ work: @MainActor () async throws -> T) async rethrows -> T {
        guard enabled else { return try await work() }
        let generation = epoch
        let meter = RequestMeter()
        defer {
            let result = meter.reading.withLock { $0 }
            if generation == epoch, result.sent {
                var values = [metric: 1]
                values[.tokens] = result.tokens
                if let dollars = result.dollars {
                    values[.nanoDollars] = Int((dollars * 1e9).rounded())
                } else if provider.hasPrefix("OpenRouter") { values[.unpriced] = 1 }
                record(values, provider: provider)
            }
        }
        return try await RequestMeter.$current.withValue(meter, operation: work)
    }

    package func record(_ values: [UsageMetric: Int], provider: String = "", at date: Date = .now) {
        guard enabled else { return }
        let day = Self.day(date)
        for (metric, value) in values where value >= 0 {
            pending[Bucket(day: day, provider: provider, metric: metric), default: 0] += value
        }
        scheduleFlush()
    }

    private func persist(_ values: [Bucket: Int]) {
        outstanding += 1
        let generation = clearGeneration
        queue.async { [file, weak self] in
            do {
                try UsageDatabase.access(file) { db in
                    try UsageDatabase.execute(db, "BEGIN IMMEDIATE")
                    for (bucket, value) in values {
                        let sql = "INSERT INTO totals VALUES (?, ?, ?, ?) ON CONFLICT(day, provider, metric) DO UPDATE SET value=value+excluded.value"
                        var stmt: OpaquePointer?
                        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw UsageDatabase.Failure() }
                        defer { sqlite3_finalize(stmt) }
                        sqlite3_bind_int64(stmt, 1, Int64(bucket.day))
                        sqlite3_bind_text(stmt, 2, bucket.provider, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                        sqlite3_bind_text(stmt, 3, bucket.metric.rawValue, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                        sqlite3_bind_int64(stmt, 4, Int64(value))
                        guard sqlite3_step(stmt) == SQLITE_DONE else { throw UsageDatabase.Failure() }
                    }
                    try UsageDatabase.execute(db, "COMMIT")
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    outstanding -= 1
                    guard clearGeneration == generation else { return }
                    writeFailed = false
                }
            } catch {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    outstanding -= 1
                    guard clearGeneration == generation else { return }
                    writeFailed = true
                    pending.merge(values, uniquingKeysWith: +)
                    scheduleFlush()
                }
            }
        }
    }

    package func clear() async {
        pendingWords = 0
        pending = [:]
        flush()
        epoch += 1
        clearGeneration += 1
        outstanding += 1
        defer { outstanding -= 1 }
        let cleared: Bool = await withCheckedContinuation { continuation in
            queue.async { [file] in
                // Every connection is scoped to this serial queue. Removal also
                // works when SQLite cannot open a damaged database.
                do {
                    for suffix in ["-wal", "-shm", "-journal", ""] {
                        try UsageDatabase.removeIfPresent(URL(fileURLWithPath: file.path + suffix))
                    }
                    continuation.resume(returning: true)
                } catch { continuation.resume(returning: false) }
            }
        }
        clearFailed = !cleared
        if cleared { writeFailed = false; readFailed = false }
    }

    package func rows(from start: Date, through end: Date = .now) async -> [UsageRow] {
        flush()
        let first = Self.day(start), last = Self.day(end)
        let rows: [UsageRow]? = await withCheckedContinuation { continuation in
            queue.async { [file] in
                if !FileManager.default.fileExists(atPath: file.path) {
                    continuation.resume(returning: [])
                    return
                }
                continuation.resume(returning: try? UsageDatabase.access(file) { db in
                    var stmt: OpaquePointer?
                    let sql = "SELECT day, provider, metric, value FROM totals WHERE day BETWEEN \(first) AND \(last)"
                    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw UsageDatabase.Failure() }
                    defer { sqlite3_finalize(stmt) }
                    var rows: [UsageRow] = []
                    while true {
                        switch sqlite3_step(stmt) {
                        case SQLITE_DONE: return rows
                        case SQLITE_ROW:
                            guard let key = sqlite3_column_text(stmt, 2), let name = sqlite3_column_text(stmt, 1),
                                  let metric = UsageMetric(rawValue: String(cString: key)) else { continue }
                            rows.append(.init(day: Int(sqlite3_column_int64(stmt, 0)), provider: String(cString: name),
                                              metric: metric, value: Int(sqlite3_column_int64(stmt, 3))))
                        default: throw UsageDatabase.Failure()
                        }
                    }
                })
            }
        }
        readFailed = rows == nil
        return rows ?? []
    }
}

private enum UsageDatabase {
    struct Failure: Error {}

    static func removeIfPresent(_ file: URL) throws {
        if unlink(file.path) != 0, errno != ENOENT { throw Failure() }
    }

    static func access<T>(_ file: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var connection: OpaquePointer?
        defer { sqlite3_close(connection) }
        guard sqlite3_open(file.path, &connection) == SQLITE_OK, let db = connection else { throw Failure() }
        sqlite3_busy_timeout(db, 2000)
        try execute(db, "CREATE TABLE IF NOT EXISTS totals(day INTEGER, provider TEXT, metric TEXT, value INTEGER, PRIMARY KEY(day,provider,metric))")
        return try body(db)
    }

    static func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw Failure() }
    }
}
