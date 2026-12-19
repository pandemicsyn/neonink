import Foundation
@testable import NeonInk
import NeonInkCore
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
            let next = UUID().uuidString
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

        init(token: String, observer: @escaping MCPHTTPObserver, fail: Bool) {
            self.token = token
            self.observer = observer
            self.fail = fail
        }

        func start(port: Int) async throws -> Int {
            if fail { throw CocoaError(.fileWriteFileExists) }
            self.port.withLock { $0 = port }
            return port
        }

        func stop() async { port.withLock { $0 = nil } }
        func notifyLibrariesChanged() async { updates.withLock { $0 += 1 } }
        var isRunning: Bool { port.withLock { $0 != nil } }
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
}
