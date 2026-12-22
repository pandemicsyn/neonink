import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkMCP
import Synchronization
import XCTest

@MainActor
final class AgentServerModelTests: XCTestCase {
    private final class MemoryTokens: MCPTokenStore {
        let token = Mutex<String?>(nil)
        let locked = Mutex(false)
        let reads = Mutex(0)

        func load() throws -> String? {
            reads.withLock { $0 += 1 }
            if locked.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
            return token.withLock { $0 }
        }

        func replace() throws -> String {
            let next = LoopbackMCPClient.makeBearerToken()
            token.withLock { $0 = next }
            return next
        }

        func remove() throws {
            token.withLock { $0 = nil }
        }
    }

    private final class Endpoint: AgentEndpoint {
        let port = Mutex<Int?>(nil)
        let updates = Mutex(0)
        let observer: MCPHTTPObserver
        let token: String
        let fail: Bool
        let startupGate: AsyncStream<Void>?
        let shutdownGate: AsyncStream<Void>?

        init(
            token: String, observer: @escaping MCPHTTPObserver, fail: Bool,
            startupGate: AsyncStream<Void>? = nil, shutdownGate: AsyncStream<Void>? = nil
        ) {
            self.token = token
            self.observer = observer
            self.fail = fail
            self.startupGate = startupGate
            self.shutdownGate = shutdownGate
        }

        func start(port: Int) async throws -> Int {
            if fail { throw CocoaError(.fileWriteFileExists) }
            self.port.withLock { $0 = port }
            if let startupGate {
                for await _ in startupGate { break }
            }
            return port
        }

        func stop() async {
            port.withLock { $0 = nil }
            if let shutdownGate {
                for await _ in shutdownGate { break }
            }
        }

        func notifyLibrariesChanged() async { updates.withLock { $0 += 1 } }
        var isRunning: Bool { port.withLock { $0 != nil } }
    }

    /// Exercise the production listener without claiming any configured port.
    private actor LocalEndpoint: AgentEndpoint {
        let service: MCPHTTPService
        private(set) var boundPort: Int?

        init(_ service: MCPHTTPService) {
            self.service = service
        }

        func start(port: Int) async throws -> Int {
            let actual = try await service.start(port: 0)
            boundPort = actual
            return actual
        }

        func stop() async { await service.stop() }
        func notifyLibrariesChanged() async { await service.notifyLibrariesChanged() }
    }

    private func fixture() throws -> (AppStore, UserDefaults, MemoryTokens) {
        let id = "NeonInkTests-\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        let store = AppStore(
            persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")),
            autoLaunchRestore: false
        )
        addTeardownBlock { @MainActor in
            await store.agentServer.shutdown()
            store.shutdownMonitoring()
            UserDefaults.standard.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: root)
        }
        return (store, defaults, MemoryTokens())
    }

    func testOffByDefaultPauseResumeRotateQuitAndRevoke() async throws {
        let (store, defaults, tokens) = try fixture()
        var endpoints: [Endpoint] = []
        let factory: AgentServerModel.Factory = { _, token, observer in
            let endpoint = Endpoint(token: token, observer: observer, fail: false)
            endpoints.append(endpoint)
            return endpoint
        }
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens, makeService: factory)
        store.agentServer = model
        await model.startIfEnabled()
        XCTAssertFalse(model.enabled)
        XCTAssertTrue(endpoints.isEmpty)
        XCTAssertEqual(tokens.reads.withLock { $0 }, 0)
        await model.setEnabled(true)
        let first = try XCTUnwrap(endpoints.first)
        XCTAssertTrue(first.isRunning)
        XCTAssertEqual(first.token, try tokens.load())
        XCTAssertEqual(model.endpoint, "http://127.0.0.1:7483/mcp")
        await model.startIfEnabled()
        XCTAssertEqual(endpoints.count, 1)
        await model.setPort(0)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(first.isRunning)
        await model.setPaused(true)
        XCTAssertFalse(first.isRunning)
        XCTAssertTrue(model.isPaused)
        await model.setPort(8142)
        XCTAssertFalse(model.isRunning)
        await model.setPaused(false)
        XCTAssertEqual(model.endpoint, "http://127.0.0.1:8142/mcp")
        XCTAssertEqual(endpoints.last?.token, first.token)
        await model.rotateToken()
        XCTAssertNotEqual(endpoints.last?.token, first.token)
        XCTAssertEqual(endpoints.filter(\.isRunning).count, 1)
        XCTAssertFalse(defaults.dictionaryRepresentation().description.contains(first.token))
        first.observer(.subscriptions(1))
        await model.shutdown()
        XCTAssertTrue(endpoints.allSatisfy { !$0.isRunning })
        XCTAssertEqual(model.activeSubscriptions, 0)

        let relaunched = AgentServerModel(store: store, defaults: defaults, tokens: tokens, makeService: factory)
        store.agentServer = relaunched
        await relaunched.startIfEnabled()
        XCTAssertTrue(relaunched.isRunning)
        XCTAssertEqual(relaunched.port, 8142)
        await relaunched.revokeToken()
        XCTAssertNil(try tokens.load())
        XCTAssertFalse(relaunched.enabled)
        XCTAssertFalse(relaunched.hasToken)
        XCTAssertTrue(endpoints.allSatisfy { !$0.isRunning })
    }

    func testMissingCredentialsAndBindFailureStopTheListener() async throws {
        let (store, defaults, tokens) = try fixture()
        var attempts = 0
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, observer in
            attempts += 1
            return Endpoint(token: token, observer: observer, fail: attempts == 1)
        }
        store.agentServer = model
        tokens.locked.withLock { $0 = true }
        await model.setEnabled(true)
        XCTAssertFalse(model.isRunning)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(attempts, 0)
        tokens.locked.withLock { $0 = false }
        await model.setEnabled(true)
        XCTAssertFalse(model.isRunning)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(attempts, 1)
        await model.setPort(8123)
        XCTAssertTrue(model.isRunning)
        XCTAssertNil(model.errorMessage)
        try tokens.remove()
        await model.setPaused(true)
        await model.setPaused(false)
        XCTAssertFalse(model.isRunning)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertNil(try tokens.load())
        XCTAssertEqual(attempts, 2)
    }

    func testPrivateLibraryEventsDoNotWakeSubscribersAndActivityIsBounded() async throws {
        let (store, defaults, tokens) = try fixture()
        var endpoint: Endpoint?
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, observer in
            let instance = Endpoint(token: token, observer: observer, fail: false)
            endpoint = instance
            return instance
        }
        store.agentServer = model
        await model.setEnabled(true)
        let live = try XCTUnwrap(endpoint)
        let item = LibraryRecord(displayName: "Test", rootPath: "/unused")
        store.publishSharedCatalogIfChanged([item])
        XCTAssertTrue(store.lastSharedCatalog.isEmpty)
        store.mcpAccessLevelsByLibrary[item.id] = .readOnly
        store.publishSharedCatalogIfChanged([item])
        store.publishSharedCatalogIfChanged([item])
        store.mcpAccessLevelsByLibrary[item.id] = .off
        store.publishSharedCatalogIfChanged([item])
        for _ in 0..<100 where live.updates.withLock({ $0 }) < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(live.updates.withLock { $0 }, 2)
        for _ in 0..<110 {
            model.record(.request(method: "tools/list", tool: nil, client: "Test", status: 200))
        }
        XCTAssertEqual(model.activity.count, 100)
        XCTAssertEqual(model.recentClients, ["Test"])
        model.clearActivity()
        XCTAssertTrue(model.recentClients.isEmpty)
    }

    func testRevokeConfirmedWhileStartingWaitsForShutdownAndClearsToken() async throws {
        let (store, defaults, tokens) = try fixture()
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        var endpoint: Endpoint?
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, observer in
            let instance = Endpoint(token: token, observer: observer, fail: false, startupGate: gate.stream)
            endpoint = instance
            return instance
        }
        store.agentServer = model
        let launch = Task { await model.setEnabled(true) }
        for _ in 0..<100 where endpoint?.isRunning != true {
            try await Task.sleep(for: .milliseconds(10))
        }
        let starting = try XCTUnwrap(endpoint)
        XCTAssertTrue(starting.isRunning)
        XCTAssertTrue(model.isBusy)
        Task { @MainActor in gate.continuation.finish() }
        await model.revokeToken()
        await launch.value
        XCTAssertFalse(model.isBusy)
        XCTAssertFalse(starting.isRunning)
        XCTAssertFalse(model.enabled)
        XCTAssertFalse(model.hasToken)
        XCTAssertNil(try tokens.load())
    }

    func testQuitDuringStopDoesNotStartAKeychainRotation() async throws {
        let (store, defaults, tokens) = try fixture()
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, observer in
            Endpoint(token: token, observer: observer, fail: false, shutdownGate: gate.stream)
        }
        store.agentServer = model
        await model.setEnabled(true)
        let original = try XCTUnwrap(tokens.load())
        let rotation = Task { await model.rotateToken() }
        for _ in 0..<100 where !model.isStopping {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(model.isStopping)
        model.prepareToQuit()
        gate.continuation.finish()
        await model.shutdown()
        await rotation.value
        XCTAssertFalse(model.isRunning)
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(try tokens.load(), original)
    }

    func testKeychainCopyFailureDoesNotResumePausedServerOrHideMissingToken() async throws {
        let (store, defaults, tokens) = try fixture()
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, observer in
            Endpoint(token: token, observer: observer, fail: false)
        }
        store.agentServer = model
        await model.setEnabled(true)
        await model.setPaused(true)
        tokens.locked.withLock { $0 = true }
        let copied = await model.copyToken()
        XCTAssertFalse(copied)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isPaused)
        XCTAssertTrue(model.hasToken)
        tokens.locked.withLock { $0 = false }
        try tokens.remove()
        let missing = await model.copyToken()
        XCTAssertFalse(missing)
        XCTAssertFalse(model.hasToken)
        XCTAssertNil(model.errorMessage)
        XCTAssertTrue(model.isPaused)
        XCTAssertFalse(model.isRunning)
    }

    func testRotatingAndRevokingCredentialsOverLoopback() async throws {
        let (store, defaults, tokens) = try fixture()
        var endpoint: LocalEndpoint?
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { handler, token, observer in
            let local = LocalEndpoint(MCPHTTPService(handler: handler, token: token, onEvent: observer))
            endpoint = local
            return local
        }
        store.agentServer = model
        await model.setEnabled(true)
        let initialPort = await endpoint?.boundPort
        let token = try XCTUnwrap(tokens.load())
        let initial = LoopbackMCPClient(port: try XCTUnwrap(initialPort), token: token)
        defer { initial.invalidate() }
        _ = try await initial.discover()

        await model.rotateToken()
        let port = await endpoint?.boundPort
        let replacement = try XCTUnwrap(tokens.load())
        XCTAssertNotEqual(token, replacement)
        let current = LoopbackMCPClient(port: try XCTUnwrap(port), token: replacement)
        defer { current.invalidate() }
        let rejected = try await current.postRaw(method: "server/discover", authorization: "Bearer \(token)")
        XCTAssertEqual(rejected.statusCode, 401)
        _ = try await current.discover()
        await model.revokeToken()
        XCTAssertNil(try tokens.load())
        XCTAssertFalse(model.enabled)
        do {
            _ = try await current.postRaw(method: "server/discover")
            XCTFail("The retired endpoint accepted a request.")
        } catch let error as URLError {
            XCTAssertTrue([.cannotConnectToHost, .networkConnectionLost].contains(error.code))
        }
    }

    func testChangingSharingPushesAnUpdateAndPausingDisconnectsTheStream() async throws {
        let (store, defaults, tokens) = try fixture()
        let directory = store.persistence.fileURL.deletingLastPathComponent().appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let library = try XCTUnwrap(store.addLibrary(url: directory))

        var endpoint: LocalEndpoint?
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { handler, token, observer in
            let local = LocalEndpoint(MCPHTTPService(handler: handler, token: token, onEvent: observer))
            endpoint = local
            return local
        }
        store.agentServer = model
        await model.setEnabled(true)
        let boundPort = await endpoint?.boundPort
        let port = try XCTUnwrap(boundPort)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/mcp"))
        let token = try XCTUnwrap(tokens.load())
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.allHTTPHeaderFields = [
            "Content-Type": "application/json",
            "Accept": "application/json, text/event-stream",
            "Mcp-Method": "subscriptions/listen",
            "MCP-Protocol-Version": "2026-07-28",
            "Authorization": "Bearer \(token)"
        ]
        request.httpBody = Data("""
        {"jsonrpc":"2.0","id":"live","method":"subscriptions/listen","params":{
          "_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}},
          "notifications":{"resourceSubscriptions":["neonink://libraries"]}}}
        """.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 10
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(response.mimeType, "text/event-stream")
        var methods: [String] = []
        do {
            for try await line in stream.lines where line.hasPrefix("data:") {
                let message = try JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8))
                let event = try XCTUnwrap(message as? [String: Any])
                let method = try XCTUnwrap(event["method"] as? String)
                let params = try XCTUnwrap(event["params"] as? [String: Any])
                let meta = try XCTUnwrap(params["_meta"] as? [String: Any])
                XCTAssertEqual(meta["io.modelcontextprotocol/subscriptionId"] as? String, "live")
                methods.append(method)
                switch method {
                case "notifications/subscriptions/acknowledged":
                    XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: library.id))
                case "notifications/resources/updated":
                    XCTAssertEqual(params["uri"] as? String, "neonink://libraries")
                    XCTAssertFalse(line.contains(directory.path))
                    XCTAssertFalse(line.contains(library.displayName))
                    XCTAssertEqual(model.activeSubscriptions, 1)
                    await model.setPaused(true)
                default:
                    return XCTFail("Unexpected subscription message")
                }
            }
        } catch let error as URLError where error.code == .networkConnectionLost && model.isPaused {
            // Stopping the listener may close the socket before the last chunk.
        }
        XCTAssertEqual(methods, ["notifications/subscriptions/acknowledged", "notifications/resources/updated"])
        XCTAssertFalse(model.isRunning)
        XCTAssertEqual(model.activeSubscriptions, 0)
    }
}
