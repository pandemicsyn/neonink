import Foundation
import NeonInkMCP
import Synchronization
import XCTest

@MainActor
final class DesktopBridgeTests: XCTestCase {
    func testFramingOversizeRecoveryAndNotifications() async throws {
        let replies = Mutex<[Data]>([])
        let bridge = DesktopBridge(connection: { throw URLError(.cannotConnectToHost) }, output: { data in
            replies.withLock { $0.append(data) }
        })
        await bridge.receive(Data("bad\n{}\n{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"pi".utf8))
        await bridge.receive(Data("ng\"}\r\n{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n".utf8))
        await bridge.receive(Data(repeating: 32, count: 4 * 1024 * 1024 + 1))
        await bridge.receive(Data("bad\n{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"method\":\"ping\"}\n".utf8))
        await bridge.finish()
        let lines = replies.withLock { $0 }
        XCTAssertEqual(lines.count, 5)
        for line in lines {
            XCTAssertEqual(line.filter { $0 == 10 }.count, 1)
            XCTAssertEqual(line.last, 10)
            _ = try JSONSerialization.jsonObject(with: line)
        }
        XCTAssertTrue(String(decoding: lines.last ?? Data(), as: UTF8.self).contains("\"x\""))
    }

    func testConcurrentCancellationEOFAndUnknownOutcomeNeverRetry() async {
        let starts = AsyncStream<String>.makeStream()
        let responses = AsyncStream<Data>.makeStream()
        let cancelled = AsyncStream<Void>.makeStream()
        let calls = Mutex(0)
        let bridge = DesktopBridge(connection: { (4567, String(repeating: "A", count: 43)) },
                                   output: { responses.continuation.yield($0) }, send: { request in
                                       let method = request.value(forHTTPHeaderField: "Mcp-Method") ?? ""
                                       starts.continuation.yield(method)
                                       if method == "tools/list" {
                                           do { try await Task.sleep(for: .seconds(5)) } catch { cancelled.continuation.yield(()) }
                                       } else { calls.withLock { $0 += 1 } }
                                       throw URLError(.networkConnectionLost)
                                   })
        var started = starts.stream.makeAsyncIterator()
        var stopped = cancelled.stream.makeAsyncIterator()
        var replies = responses.stream.makeAsyncIterator()
        let list = Data("{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"id\":1}\n".utf8)
        await bridge.receive(list)
        _ = await started.next()
        await bridge.receive(Data("""
        {"jsonrpc":"2.0","method":"tools/call","id":"1","params":{"name":"create_document","arguments":{}}}
        {"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}

        """.utf8))
        _ = await stopped.next()
        _ = await started.next()
        let line = await replies.next()
        XCTAssertTrue(String(decoding: line ?? Data(), as: UTF8.self).contains("before trying again"))
        XCTAssertEqual(calls.withLock { $0 }, 1)
        await bridge.receive(list)
        _ = await started.next()
        await bridge.finish()
        _ = await stopped.next()
        responses.continuation.finish()
        let extra = await replies.next()
        XCTAssertNil(extra)
    }
}
