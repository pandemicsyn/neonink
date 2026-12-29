import Foundation
@testable import NeonInkKit
import XCTest

@MainActor
final class UsageHistoryTests: XCTestCase {
    func testBatchingPeriodsAndPrivacyControls() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state.json")
        let history = UsageHistory(stateURL: state)
        for _ in 0..<1000 { history.typed(1) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let start = Calendar.current.date(byAdding: .day, value: -6, to: .now)!
        history.record([.notes: 1], at: start)
        history.record([.notes: 2], at: Calendar.current.date(byAdding: .day, value: -1, to: start)!)
        let week = await history.rows(from: start)
        XCTAssertEqual(week.first { $0.metric == .words }?.value, 1000)
        XCTAssertEqual(week.filter { $0.metric == .notes }.map(\.value), [1])
        history.setEnabled(false)
        history.typed(3)
        history.record([.notes: 4])
        let reopened = UsageHistory(stateURL: state)
        XCTAssertFalse(reopened.enabled)
        let rows = await reopened.rows(from: start)
        XCTAssertEqual(rows.map(\.value).sorted(), [1, 1000])
        reopened.setEnabled(true)
        reopened.typed(10)
        await reopened.clear()
        let empty = await reopened.rows(from: .distantPast)
        XCTAssertTrue(empty.isEmpty)
        XCTAssertFalse(reopened.failed)
    }

    func testMeterUsesReportedCostAndNeverRecordsContent() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = UsageHistory(stateURL: root.appendingPathComponent("state.json"))
        let client = OpenRouterClient { _ in
            (Data(#"{"usage":{"cost":0.00001234,"total_tokens":123},"choices":[{"message":{"content":"private phrase"}}]}"#.utf8), 200)
        }
        for _ in 0..<2 {
            _ = try await history.measure(.voice, provider: "OpenRouter · model") {
                try await client.complete(URLRequest(url: OpenRouterClient.base))
            }
        }
        await history.measure(.suggestions, provider: "Codex") {
            RequestMeter.current?.sent()
            RequestMeter.current?.report(tokens: 12)
            RequestMeter.current?.report(tokens: 30)
        }
        await history.measure(.suggestions, provider: "OpenRouter") { RequestMeter.current?.sent() }
        let rows = await history.rows(from: .now)
        XCTAssertEqual(rows.first { $0.metric == .nanoDollars }?.value, 24680)
        XCTAssertEqual(rows.first { $0.metric == .voice }?.value, 2)
        XCTAssertEqual(rows.filter { $0.metric == .tokens }.map(\.value).sorted(), [30, 246])
        XCTAssertEqual(rows.first { $0.metric == .unpriced }?.value, 1)
        let data = try Data(contentsOf: root.appendingPathComponent("usage.sqlite"))
        XCTAssertNil(data.range(of: Data("private phrase".utf8)))
    }

    func testFailureRetriesTheBatchAfterStorageRecovers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root)
        let history = UsageHistory(stateURL: root.appendingPathComponent("state.json"))
        history.record([.notes: 3])
        _ = await history.rows(from: .now)
        XCTAssertTrue(history.failed)
        try FileManager.default.removeItem(at: root)
        await Task.yield()
        let recovered = await history.rows(from: .now)
        XCTAssertEqual(recovered.first?.value, 3)
        XCTAssertFalse(history.failed)
    }

    func testPauseRetainsFailedFlushWithoutCountingNewActivity() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("usage.sqlite")
        try FileManager.default.createDirectory(at: database, withIntermediateDirectories: true)
        let history = UsageHistory(stateURL: root.appendingPathComponent("state.json"))
        history.typed(12)
        history.setEnabled(false)
        history.typed(7)
        _ = await history.rows(from: .now)
        XCTAssertTrue(history.failed)
        try FileManager.default.removeItem(at: database)
        for _ in 0..<10 where history.failed {
            try await Task.sleep(for: .milliseconds(10))
            _ = await history.rows(from: .now)
        }
        let rows = await history.rows(from: .now)
        XCTAssertEqual(rows.first?.value, 12)
        XCTAssertFalse(history.failed)
        XCTAssertFalse(history.enabled)
    }

    func testClearRepairsCorruptionAndKeepsPauseChoice() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = root.appendingPathComponent("usage.sqlite")
        let state = root.appendingPathComponent("state.json")
        let history = UsageHistory(stateURL: state)
        history.setEnabled(false)
        try Data("broken database".utf8).write(to: database)
        _ = await history.rows(from: .now)
        XCTAssertTrue(history.failed)
        await history.clear()
        _ = await history.rows(from: .now)
        XCTAssertFalse(history.failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: database.path))
        XCTAssertFalse(UsageHistory(stateURL: state).enabled)
        try FileManager.default.removeItem(at: database.appendingPathExtension("disabled"))
        history.setEnabled(true)
        XCTAssertTrue(history.enabled)
        history.typed(4)
        XCTAssertTrue(history.needsFlush)
        await history.finish()
        let recovered = await UsageHistory(stateURL: state).rows(from: .now)
        XCTAssertEqual(recovered.first?.value, 4)
    }

    func testOnlyAmbiguousFailuresMayHaveCostMoney() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = UsageHistory(stateURL: root.appendingPathComponent("state.json"))
        for client in [OpenRouterClient { _ in throw URLError(.notConnectedToInternet) },
                       OpenRouterClient { _ in (Data(), 401) },
                       OpenRouterClient { _ in (Data(), 402) },
                       OpenRouterClient { _ in throw URLError(.timedOut) }] {
            _ = try? await history.measure(.voice, provider: "OpenRouter") {
                try await client.complete(URLRequest(url: OpenRouterClient.base))
            }
        }
        let rows = await history.rows(from: .now)
        XCTAssertEqual(rows.first { $0.metric == .unpriced }?.value, 1)
    }

    func testClearingDiscardsInFlightRequest() async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let history = UsageHistory(stateURL: root.appendingPathComponent("state.json"))
        await history.measure(.voice, provider: "Codex") {
            RequestMeter.current?.sent()
            await history.clear()
        }
        let rows = await history.rows(from: .now)
        XCTAssertTrue(rows.isEmpty)
    }
}
