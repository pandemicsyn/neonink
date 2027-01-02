import Foundation
import MCP
import NeonInkCore
@testable import NeonInkDesktop
import NeonInkMCP
import Synchronization
import XCTest

@MainActor
final class DesktopBridgeTests: XCTestCase {
    func testAskBridgeRestrictsDiscoveryAndChecksCallsBeforeForwarding() async throws {
        let library = UUID()
        let replies = Mutex<[Data]>([])
        let forwarded = Mutex<[String]>([])
        let done = expectation(description: "Every request gets a reply")
        done.expectedFulfillmentCount = 8
        let bridge = DesktopBridge(client: .configured, askLibraries: [library],
                                   connection: { (4567, String(repeating: "A", count: 43)) },
                                   output: { data in
                                       replies.withLock { $0.append(data) }
                                       done.fulfill()
                                   }, send: { request in
                                       let rpc = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                                       let method = request.value(forHTTPHeaderField: "Mcp-Name") ?? "list"
                                       forwarded.withLock { $0.append(method) }
                                       let tools: [[String: Any]] = ["search", "move_document", "unknown"].map { ["name": $0, "inputSchema": [String: String]()] }
                                       return try (JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": rpc?["id"] as? String ?? "", "result": ["tools": tools]]), 200)
                                   })
        await bridge.receive(Data("""
        {"jsonrpc":"2.0","method":"tools/list","id":1}
        {"jsonrpc":"2.0","method":"tools/call","id":2,"params":{"name":"search","arguments":{"library_id":"\(library)"}}}
        {"jsonrpc":"2.0","method":"tools/call","id":3,"params":{"name":"search","arguments":{}}}
        {"jsonrpc":"2.0","method":"tools/call","id":4,"params":{"name":"read_document","arguments":{"library_id":"\(UUID())"}}}
        {"jsonrpc":"2.0","method":"tools/call","id":5,"params":{"name":"move_document","arguments":{"library_id":"\(library)"}}}
        {"jsonrpc":"2.0","method":"tools/call","id":6,"params":{"name":"unknown","arguments":{"library_id":"\(library)"}}}
        {"jsonrpc":"2.0","method":"tools/call","id":7,"params":{"name":"list_libraries","arguments":{}}}
        {"jsonrpc":"2.0","method":"server/discover","id":8}

        """.utf8))
        await fulfillment(of: [done], timeout: 5)
        await bridge.finish()
        XCTAssertEqual(forwarded.withLock { $0.sorted() }, ["list", "search"])
        let messages = try replies.withLock { $0 }.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        XCTAssertEqual(messages.filter { $0["error"] != nil }.count, 6)
        let result = try XCTUnwrap(messages.first { $0["id"] as? Int == 1 }?["result"] as? [String: Any])
        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["search"])
        let schema = try XCTUnwrap(tools.first?["inputSchema"] as? [String: Any])
        XCTAssertEqual(schema["required"] as? [String], ["library_id"])
    }

    func testDesktopWorkspaceRoundTripKeepsExistingInstallsAndSeparatesDemos() throws {
        let standard = DesktopWorkspace(state: DesktopEndpoint.defaultState)
        XCTAssertEqual(standard.environment, [:])
        XCTAssertEqual(try DesktopWorkspace(environment: [:]).state, DesktopEndpoint.defaultState)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let first = DesktopWorkspace(state: root.appendingPathComponent("one/state.json"))
        let second = DesktopWorkspace(state: root.appendingPathComponent("two/state.json"))
        XCTAssertEqual(first.environment.count, 1)
        XCTAssertEqual(try DesktopWorkspace(environment: first.environment).state, first.state)
        XCTAssertNotEqual(first.state, second.state)
        XCTAssertNotEqual(first.state, standard.state)
        XCTAssertFalse(first.state.path.contains(root.lastPathComponent))
        let variable = try XCTUnwrap(first.environment.keys.first)
        let identifier = try XCTUnwrap(first.environment[variable])
        for invalid in ["", "..", "state-../../credentials", String(identifier.dropLast()), identifier + "/state.json", identifier.uppercased()] {
            XCTAssertThrowsError(try DesktopWorkspace(environment: [variable: invalid]))
        }
    }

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
        var outcomes: [String] = []
        for line in lines {
            XCTAssertEqual(line.filter { $0 == 10 }.count, 1)
            XCTAssertEqual(line.last, 10)
            let reply = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
            if let error = reply["error"] as? [String: Any] {
                XCTAssertTrue(reply["id"] is NSNull)
                outcomes.append("error \(try XCTUnwrap(error["code"] as? Int))")
            } else {
                XCTAssertNotNil(reply["result"])
                try outcomes.append((reply["id"] as? String).map { "string \($0)" } ?? "number \(XCTUnwrap(reply["id"] as? Int))")
            }
        }
        // Bad JSON, an invalid request, the ping split across two reads, the oversized line, then the last ping.
        XCTAssertEqual(outcomes, ["error -32700", "error -32600", "number 1", "error -32600", "string x"])
    }

    func testConcurrentCancellationEOFAndUnknownOutcomeNeverRetry() async throws {
        let listStarted = [XCTestExpectation(description: "First list started"), XCTestExpectation(description: "Second list started")]
        let listCancelled = [XCTestExpectation(description: "First list cancelled"), XCTestExpectation(description: "Second list cancelled")]
        let callStarted = XCTestExpectation(description: "Tool call started")
        let replied = XCTestExpectation(description: "Tool call replied")
        let output = Mutex<[Data]>([])
        let lists = Mutex(0)
        let calls = Mutex(0)
        // Holds the last request's error until the bridge has finished, even though its task is cancelled.
        // Every wait before the gate opens is bounded, so a missed cancellation fails instead of hanging.
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let release = Task { for await _ in gate.stream { break } }
        var bridge: DesktopBridge? = DesktopBridge(
            connection: { (4567, String(repeating: "A", count: 43)) },
            output: { data in
                output.withLock { $0.append(data) }
                replied.fulfill()
            },
            send: { request in
                if request.value(forHTTPHeaderField: "Mcp-Method") == "tools/list" {
                    let attempt = lists.withLock { count in
                        defer { count += 1 }
                        return count
                    }
                    if attempt < 2 {
                        listStarted[attempt].fulfill()
                        do { try await Task.sleep(for: .seconds(5)) } catch { listCancelled[attempt].fulfill() }
                    }
                    if attempt == 1 { await release.value }
                } else {
                    calls.withLock { $0 += 1 }
                    callStarted.fulfill()
                }
                throw URLError(.networkConnectionLost)
            }
        )
        let list = Data("{\"jsonrpc\":\"2.0\",\"method\":\"tools/list\",\"id\":1}\n".utf8)
        await bridge?.receive(list)
        await fulfillment(of: [listStarted[0]], timeout: 5)
        await bridge?.receive(Data("""
        {"jsonrpc":"2.0","method":"tools/call","id":"1","params":{"name":"create_document","arguments":{}}}
        {"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}

        """.utf8))
        await fulfillment(of: [listCancelled[0], callStarted, replied], timeout: 5)
        await bridge?.receive(list)
        await fulfillment(of: [listStarted[1]], timeout: 5)
        await bridge?.finish()
        await fulfillment(of: [listCancelled[1]], timeout: 5)

        // Each request's task keeps the bridge alive. Once the bridge is gone, every request has
        // ended and nothing more can be written.
        weak let released = bridge
        bridge = nil
        XCTAssertNotNil(released, "The last request must still be running when the bridge finishes.")
        gate.continuation.finish()
        let deadline = ContinuousClock.now + .seconds(5)
        while released != nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNil(released, "Every request must end after the bridge finishes.")

        let written = try output.withLock { $0 }.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
        XCTAssertEqual(written.count, 1, "Cancelled requests must not reply, even after the bridge finishes.")
        XCTAssertEqual(written.first?["id"] as? String, "1")
        let message = (written.first?["error"] as? [String: Any])?["message"] as? String
        XCTAssertEqual(message?.contains("before trying again"), true)
        XCTAssertEqual(calls.withLock { $0 }, 1)
        XCTAssertEqual(lists.withLock { $0 }, 2)
    }

    func testWireConstantsMatchServerSDKAndDefaultProfile() {
        XCTAssertEqual(DesktopBridge.version, MCPServerConfiguration.protocolVersion)
        XCTAssertEqual(DesktopBridge.handshakes, Version.handshake)
        XCTAssertEqual(DesktopEndpoint.defaultState.standardizedFileURL, PersistenceStore().fileURL.standardizedFileURL)
    }

    func testCancellationAndPingWhileKeychainIsBlocked() async {
        let release = DispatchSemaphore(value: 0)
        let started = AsyncStream<Void>.makeStream()
        let responses = AsyncStream<Data>.makeStream()
        let lookups = Mutex(0)
        let sent = Mutex<[String]>([])
        let bridge = DesktopBridge(connection: {
            if lookups.withLock({ count in count += 1; return count }) == 1 {
                started.continuation.yield(())
                if release.wait(timeout: .now() + 5) == .timedOut { XCTFail("Ping blocked behind Keychain") }
            }
            return (4567, String(repeating: "A", count: 43))
        }, output: { responses.continuation.yield($0) }, send: { request in
            sent.withLock { $0.append(request.value(forHTTPHeaderField: "Mcp-Method") ?? "") }
            throw URLError(.timedOut)
        })
        var events = started.stream.makeAsyncIterator()
        var replies = responses.stream.makeAsyncIterator()
        await bridge.receive(Data("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}\n".utf8))
        _ = await events.next()
        let queued = AsyncStream<Void>.makeStream()
        await bridge.observeQueuedLookupsForTesting { queued.continuation.yield(()) }
        var enqueued = queued.stream.makeAsyncIterator()
        await bridge.receive(Data("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}\n".utf8))
        _ = await enqueued.next()
        await bridge.receive(Data("""
        {"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":3}}
        {"jsonrpc":"2.0","method":"notifications/cancelled","params":{"requestId":1}}
        {"jsonrpc":"2.0","method":"ping","id":2}

        """.utf8))
        let ping = await replies.next()
        XCTAssertTrue(String(decoding: ping ?? Data(), as: UTF8.self).contains("\"id\":2"))
        await bridge.receive(Data("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"create_document\"}}\n".utf8))
        _ = await enqueued.next()
        release.signal()
        let timeout = await replies.next()
        XCTAssertTrue(String(decoding: timeout ?? Data(), as: UTF8.self).contains("before trying again"))
        await bridge.finish()
        XCTAssertEqual(lookups.withLock { $0 }, 2)
        XCTAssertEqual(sent.withLock { $0 }, ["tools/call"])
    }

    func testStreamingBodyCapAppliesWithoutContentLength() async throws {
        func stream(_ count: Int) -> AsyncThrowingStream<UInt8, Error> {
            AsyncThrowingStream { continuation in
                for _ in 0..<count { continuation.yield(65) }
                continuation.finish()
            }
        }
        let data = try await DesktopBridge.boundedBody(stream(8), limit: 8)
        XCTAssertEqual(data.count, 8)
        do {
            _ = try await DesktopBridge.boundedBody(stream(9), limit: 8)
            XCTFail("Oversized reply was accepted")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .dataLengthExceedsMaximum)
        }
    }
}
