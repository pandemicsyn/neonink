import AppKit
import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkDesktop
import NeonInkKit
import NeonInkMCP
import Security
import Synchronization
import XCTest

@MainActor
final class AgentServerModelTests: XCTestCase {
    private final class MemoryTokens: NeonInkMCP.MCPTokenStore {
        let token = Mutex<String?>(nil)
        let locked = Mutex(false)
        let reads = Mutex(0)
        let beforeRead = Mutex<(@Sendable () -> Void)?>(nil)

        func load() throws -> String? {
            reads.withLock { $0 += 1 }
            let hook = beforeRead.withLock { $0 }
            hook?()
            if locked.withLock({ $0 }) { throw CocoaError(.fileReadNoPermission) }
            return token.withLock { $0 }
        }

        func replace() throws -> String {
            let next = LoopbackMCPClient.makeBearerToken()
            token.withLock { $0 = next }
            return next
        }

        func remove() throws {
            if locked.withLock({ $0 }) { throw CocoaError(.fileWriteNoPermission) }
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

    private actor ResearchKeys: ExaKeyStore {
        var key: String?
        func load() -> String? { key }
        func replace(with key: String?) { self.key = key }
    }

    private func spendingFixture() async throws -> (AppStore, UUID, URL) {
        let (store, defaults, tokens) = try fixture()
        store.researchService = ExaResearchService(
            stateURL: store.persistence.fileURL, keys: ResearchKeys(),
            registeredRoot: { [weak store] id in store?.library(for: id)?.rootIdentity },
            sharingID: { [access = store.mcpAccessStore] id in try? access.sharingID(for: id) },
            root: { [weak store] id, _ in store?.library(for: id)?.rootIdentity }
        )
        let research = store.researchService
        store.agentServer = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, _, observer in
            Endpoint(token: token, observer: observer, fail: false)
        }
        let server = store.agentServer
        let folder = store.persistence.fileURL.deletingLastPathComponent().appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = try XCTUnwrap(store.addLibrary(url: folder)).id
        try await research.replaceKey(with: "example-key")
        await server.setEnabled(true)
        await store.lastMonitoringTask?.value
        return (store, id, folder)
    }

    func testSpendingFollowsTheOriginalFolderButExplicitReconnectTurnsItOff() async throws {
        let (store, id, folder) = try await spendingFixture()
        let moved = folder.deletingLastPathComponent().appendingPathComponent("Moved")
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: id))
        try store.researchService.setAgents(true, for: id)
        let online = store.agentResearchDetail(for: id)

        try FileManager.default.moveItem(at: folder, to: moved)
        store.refreshMCPAccessState()
        XCTAssertEqual(store.mcpGrantStatus(for: id), .inactiveRootUnavailable(configuredLevel: .readOnly))
        XCTAssertTrue(store.allowsAgentSpending(in: id))
        XCTAssertTrue(store.agentResearchDetail(for: id).contains("folder is offline"))
        XCTAssertTrue(store.agentResearchDetail(for: id).contains("Reconnect Folder turns off"))

        // A different folder at the same path must not display the original spending grant.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        store.refreshMCPAccessState()
        XCTAssertEqual(store.mcpGrantStatus(for: id), .invalidatedRootMismatch(configuredLevel: .readOnly))
        XCTAssertFalse(store.allowsAgentSpending(in: id))
        XCTAssertTrue(store.agentResearchDetail(for: id).hasPrefix("Share this library"))
        try FileManager.default.removeItem(at: folder)

        try FileManager.default.moveItem(at: moved, to: folder)
        store.refreshMCPAccessState()
        XCTAssertEqual(store.agentResearchDetail(for: id), online)
        XCTAssertTrue(store.allowsAgentSpending(in: id))

        try FileManager.default.moveItem(at: folder, to: moved)
        store.reconnectLibrary(id: id, to: moved)
        await store.lastMonitoringTask?.value
        XCTAssertEqual(store.library(for: id)?.rootPath, LibraryFileSystem.canonicalDirectoryURL(for: moved).path)
        XCTAssertEqual(store.mcpGrantStatus(for: id), .off)
        XCTAssertFalse(store.allowsAgentSpending(in: id))
        XCTAssertTrue(store.agentResearchDetail(for: id).hasPrefix("Share this library"))
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: id))
        XCTAssertFalse(store.researchService.agentsEnabled(for: id))
    }

    func testResearchDetailsFollowConsentWithoutChangingTheAgentsSummary() async throws {
        let (store, id, _) = try await spendingFixture()
        let research = store.researchService
        let server = store.agentServer

        // A saved key and a shared library don't let agents spend.
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: id))
        XCTAssertTrue(research.enabled(for: id))
        XCTAssertTrue(!store.allowsAgentSpending(in: id))
        XCTAssertTrue(store.agentResearchDetail(for: id).hasPrefix("If you turn this on"))

        let beforeSpending = store.agentSharingScope
        try research.setAgents(true, for: id)
        XCTAssertTrue(store.allowsAgentSpending(in: id))
        let on = store.agentResearchDetail(for: id)
        XCTAssertTrue(on.contains("note text to Exa"))
        XCTAssertTrue(on.contains("even with Read Only access"))
        XCTAssertEqual(store.agentSharingScope, beforeSpending)

        await server.rotateToken()
        XCTAssertEqual(store.agentResearchDetail(for: id), on)
        await server.setPaused(true)
        XCTAssertTrue(store.agentResearchDetail(for: id).contains("until the agent server is running"))
        XCTAssertEqual(store.agentSharingScope.access, "Agents can’t access your libraries through Neon Ink.")
        XCTAssertNil(store.agentSharingScope.label)
        await server.setPaused(false)
        XCTAssertEqual(store.agentResearchDetail(for: id), on)
        XCTAssertEqual(store.agentSharingScope, beforeSpending)

        try research.setLimit(cents: 0)
        XCTAssertTrue(store.agentResearchDetail(for: id).contains("exceed this month’s limit."))
        XCTAssertEqual(store.agentSharingScope, beforeSpending)
        XCTAssertEqual(store.agentSharingScope.label, "1 library shared")
        try research.setLimit(cents: 500)
        XCTAssertEqual(store.agentResearchDetail(for: id), on)

        XCTAssertTrue(store.setMCPAccessLevel(.off, for: id))
        XCTAssertTrue(store.setMCPAccessLevel(.readWrite, for: id))
        XCTAssertTrue(!store.allowsAgentSpending(in: id))
        XCTAssertTrue(store.agentResearchDetail(for: id).hasPrefix("If you turn this on"))

        // A disconnected folder keeps the choice for later. Unreadable permissions block everything.
        try research.setAgents(true, for: id)
        store.offlineLibraryIDs.insert(id)
        XCTAssertTrue(store.agentReachableLibraries.isEmpty)
        XCTAssertTrue(store.agentResearchDetail(for: id).contains("folder is offline"))
        XCTAssertEqual(store.agentSharingScope.label, "No libraries available")
        store.offlineLibraryIDs.remove(id)
        XCTAssertEqual(store.agentResearchDetail(for: id), on)
        let access = store.mcpAccessStore.accessFileURL
        let grants = try Data(contentsOf: access)
        try Data("broken".utf8).write(to: access)
        store.refreshMCPAccessState()
        XCTAssertNotNil(store.mcpAccessStoreErrorMessage)
        XCTAssertFalse(store.allowsAgentSpending(in: id))
        XCTAssertTrue(store.agentResearchDetail(for: id).hasPrefix("Share this library"))
        try grants.write(to: access)
        store.refreshMCPAccessState()
        XCTAssertEqual(store.agentResearchDetail(for: id), on)

        // Another process changed the saved settings, so research stops.
        try Data("broken".utf8).write(to: store.persistence.fileURL.deletingLastPathComponent().appendingPathComponent("research.json"))
        XCTAssertThrowsError(try research.setLimit(cents: 100))
        XCTAssertTrue(!store.allowsAgentSpending(in: id))
        XCTAssertTrue(research.storageFailed)
    }

    func testHelperUsesTheCurrentPortAndOnlyAnAppCanConfirmSetup() async throws {
        let (store, defaults, tokens) = try fixture()
        let installed = try XCTUnwrap(URL(string: "codex://plugins/neonink"))
        let calls = Mutex<[String]>([])
        let helper = AgentHelper(prepare: { port, plugin in
            calls.withLock { $0.append("prepare \(port) \(plugin)") }
            return plugin ? installed : nil
        }, signIn: { port, token in
            XCTAssertEqual(token, try tokens.load())
            calls.withLock { $0.append("login \(port)") }
        })
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens, helper: helper) { _, token, _, observer in
            Endpoint(token: token, observer: observer, fail: false)
        }
        store.agentServer = model
        await model.setPort(8315)
        await model.setEnabled(true)
        model.beginSetupCheck()
        let waiting = model.setupCheck
        let link = try await model.signInHelper(port: 8315, forCodex: true)
        XCTAssertEqual(link, installed)
        let other = try await model.signInHelper(port: 8315, forCodex: false)
        XCTAssertNil(other)
        XCTAssertEqual(calls.withLock { $0 }, ["prepare 8315 true", "login 8315", "prepare 8315 false", "login 8315"])
        XCTAssertFalse(model.isBusy)
        XCTAssertEqual(model.setupCheck, waiting)
        model.record(.request(method: "tools/call", tool: "list_libraries", client: "neonink-cli", status: 200,
                              setup: .succeeded(.now, Date())))
        XCTAssertEqual(model.setupCheck, waiting)
        let date = Date()
        model.record(.request(method: "tools/list", tool: nil, client: "codex-mcp-client", status: 200, setup: .succeeded(.now, date)))
        XCTAssertEqual(model.setupCheck, .confirmed(at: date, reportedName: "codex-mcp-client"))
        await model.setPort(8316)
        do {
            _ = try await model.signInHelper(port: 8315, forCodex: true)
            XCTFail("A stale handoff must not save a sign-in.")
        } catch AgentHelper.Failure.changed {}
        await model.setPaused(true)
        do {
            _ = try await model.signInHelper(port: 8316, forCodex: false)
            XCTFail("Setup can’t resume a paused server.")
        } catch AgentHelper.Failure.changed {}
        XCTAssertEqual(calls.withLock { $0.count }, 4)
        XCTAssertTrue(model.isPaused)
    }

    #if DEBUG
        func testPackagedDemoReusesTheRunningTokenForSetupOnly() async throws {
            let (store, defaults, tokens) = try fixture()
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            let received = Mutex<[String]>([])
            let helper = AgentHelper(prepare: { _, _ in nil }, signIn: { _, token in
                received.withLock { $0.append(token) }
            })
            let desktop = ClaudeDesktop(tokens: MemoryTokens(), updateHelper: { _ in }, prepare: { {} })
            let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens, desktop: desktop, helper: helper, setupPasteboard: board) {
                _, token, _, observer in Endpoint(token: token, observer: observer, fail: false)
            }
            model.isDemo = true
            store.agentServer = model
            await model.setEnabled(true)
            let original = try XCTUnwrap(tokens.token.withLock { $0 })
            let reads = tokens.reads.withLock { $0 }
            _ = try await model.signInHelper(port: model.port, forCodex: true)
            await model.connectDesktop(startServer: false)
            XCTAssertTrue(model.desktopPaired)
            await model.disconnectDesktop()
            _ = try await model.signInHelper(port: model.port, forCodex: false)
            let copied = await model.copyConfiguration(for: .generic, helper: "")
            XCTAssertTrue(copied)
            XCTAssertTrue(board.string(forType: .string)?.contains(original) == true)
            XCTAssertEqual(tokens.reads.withLock { $0 }, reads)
            await model.rotateToken()
            let replacement = try XCTUnwrap(tokens.token.withLock { $0 })
            XCTAssertNotEqual(original, replacement)
            _ = try await model.signInHelper(port: model.port, forCodex: true)
            XCTAssertEqual(received.withLock { $0 }, [original, original, replacement])
            await model.setPaused(true)
            try tokens.remove()
            await model.setPaused(false)
            XCTAssertFalse(model.isServing)
            XCTAssertFalse(model.hasToken)
            let staleCopy = await model.copyToken()
            XCTAssertFalse(staleCopy)
            XCTAssertNil(board.string(forType: .string))
        }
    #endif

    func testHelperSetupFailuresLeaveNoPartialSignIn() async throws {
        let (store, defaults, tokens) = try fixture()
        let helper = AgentHelper(prepare: { _, plugin in
            if plugin { throw AgentSetupAvailability.Block.invalidHelper }
            return nil
        }, signIn: { _, _ in XCTFail("Unexpected sign-in") })
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens, helper: helper) { _, token, _, observer in
            Endpoint(token: token, observer: observer, fail: false)
        }
        store.agentServer = model
        await model.setEnabled(true)
        let reads = tokens.reads.withLock { $0 }
        do {
            _ = try await model.signInHelper(port: model.port, forCodex: true)
            XCTFail("Expected verification to fail.")
        } catch AgentSetupAvailability.Block.invalidHelper {}
        XCTAssertEqual(tokens.reads.withLock { $0 }, reads)
        XCTAssertFalse(model.isBusy)
        tokens.locked.withLock { $0 = true }
        do {
            _ = try await model.signInHelper(port: model.port, forCodex: false)
            XCTFail("Expected Keychain access to fail.")
        } catch AgentHelper.Failure.credentials {}
        XCTAssertTrue(model.isServing)
        tokens.locked.withLock { $0 = false }
        try tokens.remove()
        do {
            _ = try await model.signInHelper(port: model.port, forCodex: false)
            XCTFail("Expected the missing credential to stop the listener.")
        } catch AgentHelper.Failure.credentials {}
        XCTAssertFalse(model.hasToken)
        XCTAssertFalse(model.isServing)
        XCTAssertFalse(model.isBusy)
        XCTAssertNotNil(model.errorMessage)
        await model.setEnabled(true)
        XCTAssertTrue(model.isServing)
    }

    func testRevokeDuringPluginPreparationPreventsSignIn() async throws {
        let (store, defaults, tokens) = try fixture()
        let entered = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let helper = AgentHelper(prepare: { _, _ in
            entered.continuation.yield()
            XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            return nil
        }, signIn: { _, _ in XCTFail("Revocation should prevent delivery.") })
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens, helper: helper) { _, token, _, observer in
            Endpoint(token: token, observer: observer, fail: false)
        }
        store.agentServer = model
        await model.setEnabled(true)
        let task = Task { try await model.signInHelper(port: model.port, forCodex: true) }
        for await _ in entered.stream { break }
        XCTAssertFalse(model.isBusy)
        await model.revokeToken()
        XCTAssertFalse(model.isServing)
        XCTAssertNil(try tokens.load())
        release.signal()
        do {
            _ = try await task.value
            XCTFail("The plugin must not open after revocation.")
        } catch AgentHelper.Failure.changed {}
        XCTAssertFalse(model.isBusy)
    }

    func testCancellingAKeychainReadAllowsAnotherSignInBeforeTheReadReturns() async throws {
        let (store, defaults, tokens) = try fixture()
        let delivered = Mutex<[Int]>([])
        let helper = AgentHelper(prepare: { _, _ in nil }, signIn: { port, _ in
            delivered.withLock { $0.append(port) }
        })
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens, helper: helper) { _, token, _, observer in
            Endpoint(token: token, observer: observer, fail: false)
        }
        store.agentServer = model
        await model.setEnabled(true)
        let entered = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        tokens.beforeRead.withLock { hook in
            hook = {
                entered.continuation.yield()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
            }
        }
        defer { release.signal() }
        let setup = Task { try await model.signInHelper(port: model.port, forCodex: true) }
        for await _ in entered.stream { break }
        tokens.beforeRead.withLock { $0 = nil }
        setup.cancel()
        do {
            _ = try await setup.value
            XCTFail("The cancelled sign-in should not finish.")
        } catch AgentHelper.Failure.changed {}
        XCTAssertTrue(model.isServing)
        XCTAssertTrue(model.hasToken)
        XCTAssertTrue(delivered.withLock { $0.isEmpty })
        _ = try await model.signInHelper(port: model.port, forCodex: false)
        XCTAssertEqual(delivered.withLock { $0 }, [model.port])
    }

    func testPendingHelperLoginDoesNotBlockServerControlsOrSurviveCancellation() async throws {
        enum Action: CaseIterable { case pause, revoke, rotate, port, stop, cancel }
        for action in Action.allCases {
            let (store, defaults, tokens) = try fixture()
            let entered = AsyncStream<Void>.makeStream()
            let release = DispatchSemaphore(value: 0)
            let helper = AgentHelper(prepare: { _, _ in nil }, signIn: { _, _ in
                entered.continuation.yield()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success, "\(action)")
                XCTAssertTrue(Task.isCancelled, "\(action)")
            })
            let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens, helper: helper) { _, token, _, observer in
                Endpoint(token: token, observer: observer, fail: false)
            }
            store.agentServer = model
            await model.setEnabled(true)
            let initial = try XCTUnwrap(tokens.load())
            let task = Task { try await model.signInHelper(port: model.port, forCodex: false) }
            for await _ in entered.stream { break }
            XCTAssertFalse(model.isBusy)
            switch action {
            case .pause:
                await model.setPaused(true)
                XCTAssertFalse(model.isServing)
            case .revoke:
                await model.revokeToken()
                XCTAssertNil(try tokens.load())
                XCTAssertFalse(model.isServing)
            case .rotate:
                await model.rotateToken()
                XCTAssertNotEqual(try tokens.load(), initial)
            case .port:
                await model.setPort(8188)
                XCTAssertEqual(model.port, 8188)
            case .stop:
                await model.setEnabled(false)
                XCTAssertFalse(model.isServing)
            case .cancel:
                task.cancel()
                XCTAssertTrue(model.isServing)
            }
            release.signal()
            do {
                _ = try await task.value
                XCTFail("Unexpected sign-in after \(action)")
            } catch AgentHelper.Failure.changed {}
            XCTAssertFalse(model.isBusy)
            await model.shutdown()
        }
    }

    func testShutdownReapsTheHelperAfterCredentialDelivery() async throws {
        let (store, defaults, tokens) = try fixture()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/cat")
        let input = Pipe(), output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        // Keep cat waiting for input after it echoes the test value. Only the
        // sign-in worker can stop it before shutdown returns.
        let extraWriter = dup(input.fileHandleForWriting.fileDescriptor)
        guard extraWriter >= 0 else { return XCTFail("Couldn’t keep the test pipe open.") }
        defer { close(extraWriter) }
        let helper = AgentHelper(prepare: { _, _ in nil }, signIn: { _, _ in
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement) == errSecSuccess,
                  let requirement else { throw AgentSetupAvailability.Block.invalidHelper }
            try AgentHelper.deliverCredential(
                child, writer: input.fileHandleForWriting, secret: "test", requirement: requirement
            )
        })
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens, helper: helper) { _, token, _, observer in
            Endpoint(token: token, observer: observer, fail: false)
        }
        store.agentServer = model
        await model.setEnabled(true)
        let setup = Task { try await model.signInHelper(port: model.port, forCodex: false) }
        let echo = try await Task.detached {
            let reader = output.fileHandleForReading
            var descriptor = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&descriptor, 1, 5000) > 0 else { throw POSIXError(.ETIMEDOUT) }
            return reader.availableData
        }.value
        XCTAssertEqual(echo, Data("test".utf8))
        XCTAssertTrue(child.isRunning)
        XCTAssertTrue(model.hasPendingWork)
        await model.shutdown()
        XCTAssertFalse(model.isServing)
        XCTAssertFalse(child.isRunning)
        if !child.isRunning { XCTAssertEqual(child.terminationReason, .uncaughtSignal) }
        do {
            _ = try await setup.value
            XCTFail("Sign-in survived shutdown.")
        } catch AgentHelper.Failure.changed {}
        XCTAssertFalse(model.hasPendingWork)
    }

    func testManualSetupOnlyConfirmsFreshSuccessAndPreservesSharingAndResearch() async throws {
        let (store, defaults, tokens) = try fixture()
        store.researchService = ExaResearchService(
            stateURL: store.persistence.fileURL, keys: ResearchKeys(),
            registeredRoot: { [weak store] id in store?.library(for: id)?.rootIdentity },
            sharingID: { [access = store.mcpAccessStore] id in try? access.sharingID(for: id) },
            root: { [weak store] id, _ in store?.library(for: id)?.rootIdentity }
        )
        let research = store.researchService
        try await research.replaceKey(with: "example-key")
        try research.setLimit(cents: 123)
        var endpoints: [Endpoint] = []
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, _, observer in
            endpoints.append(Endpoint(token: token, observer: observer, fail: false))
            return endpoints[endpoints.count - 1]
        }
        store.agentServer = model
        XCTAssertNotNil(model.setupRequirement)
        model.beginSetupCheck()
        XCTAssertEqual(model.setupCheck, .idle)
        for name in ["Reference", "Project", "Private"] {
            let directory = store.persistence.fileURL.deletingLastPathComponent().appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let library = try XCTUnwrap(store.addLibrary(url: directory))
            XCTAssertEqual(store.mcpAccessLevel(for: library.id), .off)
            if name != "Private" {
                XCTAssertTrue(store.setMCPAccessLevel(name == "Reference" ? .readOnly : .readWrite, for: library.id))
            }
        }
        // Allow spending in one shared library and leave the other off, so a change either way shows.
        await store.lastMonitoringTask?.value
        try research.setAgents(true, for: XCTUnwrap(store.libraries.first { $0.displayName == "Reference" }).id)
        func spending() -> [String] {
            store.libraries.filter { research.agentsEnabled(for: $0.id) }.map(\.displayName)
        }
        XCTAssertEqual(spending(), ["Reference"])
        let grants = store.mcpGrantStatusesByLibrary
        await model.setPort(8591)
        await model.setEnabled(true)
        XCTAssertNil(model.setupRequirement)
        let token = try XCTUnwrap(tokens.load())
        for client in MCPClientConfiguration.allCases {
            let snippet = client.snippet(port: model.port, helper: "/Applications/Neon Ink.app/Contents/Helpers/neonink")
            XCTAssertTrue(snippet.contains(client.usesHelper ? "\"\(model.port)\"" : model.endpoint))
            XCTAssertFalse(snippet.contains(token))
        }

        let stale = ContinuousClock.now - .seconds(1)
        model.beginSetupCheck()
        guard case .waiting(let since, nil) = model.setupCheck else { return XCTFail("Expected waiting") }
        model.record(.request(method: "tools/list", tool: nil, client: nil, status: 200, setup: .succeeded(stale, Date())))
        model.record(.request(method: "tools/list", tool: nil, client: nil, status: 401, setup: .rejected(stale)))
        model.record(.request(method: "tools/list", tool: nil, client: "codex", status: 200))
        model.record(.request(method: "tools/call", tool: "list_libraries", client: nil, status: 200, outcome: .failed))
        XCTAssertEqual(model.setupCheck, .waiting(since: since, problem: nil))
        model.record(.request(method: "POST", tool: nil, client: nil, status: 401, setup: .rejected(.now)))
        XCTAssertEqual(model.setupCheck, .waiting(since: since, problem: .token))
        let date = Date()
        model.record(.request(method: "tools/list", tool: nil, client: "reported", status: 200, setup: .succeeded(.now, date)))
        XCTAssertEqual(model.setupCheck, .confirmed(at: date, reportedName: "reported"))
        // Later traffic and reopening Settings keep the result.
        model.record(.request(method: "POST", tool: nil, client: nil, status: 401, setup: .rejected(.now)))
        model.record(.request(method: "tools/list", tool: nil, client: "other", status: 200, setup: .succeeded(.now, Date())))
        model.showSetupCheck()
        XCTAssertEqual(model.setupCheck, .confirmed(at: date, reportedName: "reported"))
        // Choosing the same app keeps its result. Another app needs its own request.
        model.setupClient = .codex
        XCTAssertEqual(model.setupCheck, .confirmed(at: date, reportedName: "reported"))
        model.setupClient = .codexApp
        guard case .waiting(_, nil) = model.setupCheck else { return XCTFail("Expected a new check for the other app") }
        store.refreshMCPAccessState()
        XCTAssertEqual(store.mcpGrantStatusesByLibrary, grants)
        XCTAssertEqual(research.limitCents, 123)
        XCTAssertTrue(research.hasKey)
        XCTAssertEqual(spending(), ["Reference"])

        let retired = try XCTUnwrap(endpoints.last)
        await model.rotateToken()
        XCTAssertEqual(model.setupCheck, .idle)
        model.showSetupCheck()
        guard case .waiting(let fresh, nil) = model.setupCheck else { return XCTFail("Expected a new check") }
        // A late event from the retired listener can't confirm the replacement token. The current one can report.
        retired.observer(.request(method: "tools/list", tool: nil, client: "old", status: 200, setup: .succeeded(.now, Date())))
        endpoints.last?.observer(.request(method: "POST", tool: nil, client: nil, status: 401, setup: .rejected(.now)))
        for _ in 0..<300 where model.setupCheck == .waiting(since: fresh, problem: nil) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.setupCheck, .waiting(since: fresh, problem: .token))
        await model.setPaused(true)
        XCTAssertEqual(model.setupCheck, .idle)
        XCTAssertTrue(model.setupRequirement?.contains("Resume") == true)
        await model.setPaused(false)
        model.beginSetupCheck()
        await model.revokeToken()
        XCTAssertEqual(model.setupCheck, .idle)
        XCTAssertNotNil(model.setupRequirement)
    }

    func testSetupWithoutAResearchKeyLeavesResearchOff() async throws {
        let (store, defaults, tokens) = try fixture()
        store.researchService = ExaResearchService(
            stateURL: store.persistence.fileURL, keys: ResearchKeys(), registeredRoot: { _ in nil },
            sharingID: { _ in nil }, root: { _, _ in nil }
        )
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, _, observer in
            Endpoint(token: token, observer: observer, fail: false)
        }
        store.agentServer = model
        await model.setEnabled(true)
        model.beginSetupCheck()
        let date = Date()
        model.record(.request(method: "tools/list", tool: nil, client: "reported", status: 200, setup: .succeeded(.now, date)))
        XCTAssertEqual(model.setupCheck, .confirmed(at: date, reportedName: "reported"))
        XCTAssertFalse(store.researchService.hasKey)
    }

    func testChoosingAnotherAppDuringAFailedPairingClearsTheEarlierResult() async throws {
        let (store, defaults, tokens) = try fixture()
        let desktop = ClaudeDesktop(tokens: MemoryTokens(), updateHelper: { _ in }, prepare: { [weak store] in
            let store = try XCTUnwrap(store)
            // The picker stays available while Neon Ink prepares the extension.
            XCTAssertTrue(store.agentServer.isBusy)
            store.agentServer.setupClient = .cursor
            throw ClaudeDesktop.SetupError.archive
        })
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens, desktop: desktop) { _, token, _, observer in
            Endpoint(token: token, observer: observer, fail: false)
        }
        store.agentServer = model
        await model.setEnabled(true)
        model.beginSetupCheck()
        model.record(.request(method: "tools/list", tool: nil, client: "codex", status: 200, setup: .succeeded(.now, Date())))
        guard case .confirmed = model.setupCheck else { return XCTFail("Expected a confirmed connection") }

        await model.connectDesktop(startServer: false)
        XCTAssertTrue(model.isRunning)
        XCTAssertEqual(model.setupClient, .cursor)
        XCTAssertEqual(model.setupCheck, .idle)
    }

    func testOffByDefaultPauseResumeRotateQuitAndRevoke() async throws {
        let (store, defaults, tokens) = try fixture()
        var endpoints: [Endpoint] = []
        let factory: AgentServerModel.Factory = { _, token, _, observer in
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
        func preferences() -> String { defaults.dictionaryRepresentation().description }
        XCTAssertTrue(preferences().contains("hasToken"), "The search covers the server’s preferences")
        XCTAssertFalse(preferences().contains(first.token))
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
        let replacement = try XCTUnwrap(endpoints.last?.token)
        XCTAssertNotEqual(replacement, first.token)
        XCTAssertEqual(try tokens.load(), replacement)
        XCTAssertEqual(endpoints.filter(\.isRunning).count, 1)
        for token in [first.token, replacement] { XCTAssertFalse(preferences().contains(token)) }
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
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, _, observer in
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
        XCTAssertTrue(model.setupRequirement?.contains("Keychain") == true)
        model.beginSetupCheck()
        XCTAssertEqual(model.setupCheck, .idle)
        XCTAssertEqual(attempts, 2)
    }

    func testPrivateLibraryEventsDoNotWakeSubscribersAndActivityIsBounded() async throws {
        let (store, defaults, tokens) = try fixture()
        var endpoint: Endpoint?
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, _, observer in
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
        for number in 1...110 {
            let client = number <= 10 ? "Retired" : number.isMultiple(of: 2) ? "Even" : "Odd"
            model.record(.request(method: "tools/call", tool: "operation-\(number)", client: client, status: 200))
        }
        XCTAssertEqual(model.activity.map(\.tool), (11...110).reversed().map { "operation-\($0)" }, "The newest 100 stay, latest first")
        XCTAssertEqual(model.recentClients, ["Even", "Odd"])
        model.clearActivity()
        XCTAssertTrue(model.activity.isEmpty)
        XCTAssertTrue(model.recentClients.isEmpty)
    }

    func testRevokeConfirmedWhileStartingWaitsForShutdownAndClearsToken() async throws {
        let (store, defaults, tokens) = try fixture()
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        var endpoint: Endpoint?
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, _, observer in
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
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, _, observer in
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

    func testPrivateHTTPConfigurationIncludesOnlyTheActiveEndpointAndTokenAndClearsOnRotation() async throws {
        let (store, defaults, tokens) = try fixture()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens, setupPasteboard: board) { _, token, _, observer in
            Endpoint(token: token, observer: observer, fail: false)
        }
        store.agentServer = model
        let stopped = await model.copyConfiguration(for: .generic, helper: "")
        XCTAssertFalse(stopped)
        await model.setPort(8392)
        await model.setEnabled(true)
        let reads = tokens.reads.withLock { $0 }
        let preview = AgentSetupMethod.http.payload(for: .other, port: model.port, helper: "")
        XCTAssertTrue(preview.contains("Bearer ••••••••"))
        XCTAssertEqual(tokens.reads.withLock { $0 }, reads)
        let didCopy = await model.copyConfiguration(for: .generic, helper: "")
        XCTAssertTrue(didCopy)
        let copied = try XCTUnwrap(board.string(forType: .string))
        XCTAssertTrue(board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(copied.utf8)) as? [String: Any])
        XCTAssertEqual(Set(parsed.keys), ["url", "headers"])
        XCTAssertEqual(parsed["url"] as? String, "http://127.0.0.1:8392/mcp")
        let token = try XCTUnwrap(tokens.load())
        XCTAssertEqual(parsed["headers"] as? [String: String], ["Authorization": "Bearer " + token])
        XCTAssertEqual(copied.replacingOccurrences(of: token, with: "••••••••"), preview)
        XCTAssertFalse(CodexPlugin.prompt.contains(token))
        await model.rotateToken()
        XCTAssertNil(board.string(forType: .string))
        let copiedAgain = await model.copyConfiguration(for: .generic, helper: "")
        XCTAssertTrue(copiedAgain)
        XCTAssertNotEqual(board.string(forType: .string), copied)
        await model.revokeToken()
        XCTAssertNil(board.string(forType: .string))
    }

    func testPrivateHTTPConfigurationLeavesClipboardAloneWhenUnavailableAndAfterAnotherCopy() async throws {
        let (store, defaults, tokens) = try fixture()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens, setupPasteboard: board) { _, token, _, observer in
            Endpoint(token: token, observer: observer, fail: false)
        }
        store.agentServer = model
        await model.setEnabled(true)
        let success = await model.copyConfiguration(for: .generic, helper: "")
        XCTAssertTrue(success)
        let path = "/Applications/Neon Ink.app/Contents/Helpers/neonink"
        let command = AgentSetupMethod.customConnector.payload(for: .grokBot, port: model.port, helper: path)
        XCTAssertTrue(model.copySetupText(command))
        XCTAssertFalse(board.types?.contains(.init("org.nspasteboard.ConcealedType")) == true)
        let change = board.changeCount
        tokens.locked.withLock { $0 = true }
        let locked = await model.copyConfiguration(for: .generic, helper: "")
        XCTAssertFalse(locked)
        XCTAssertTrue(model.isServing)
        XCTAssertNil(model.errorMessage)
        tokens.locked.withLock { $0 = false }
        await model.setPaused(true)
        let paused = await model.copyConfiguration(for: .generic, helper: "")
        XCTAssertFalse(paused)
        await model.setPaused(false)
        let cancelled = Task { await model.copyConfiguration(for: .generic, helper: "") }
        cancelled.cancel()
        let result = await cancelled.value
        XCTAssertFalse(result)
        await model.shutdown()
        let stopped = await model.copyConfiguration(for: .generic, helper: "")
        XCTAssertFalse(stopped)
        XCTAssertEqual(board.changeCount, change)
        XCTAssertEqual(board.string(forType: .string), path)
    }

    func testKeychainCopyFailureDoesNotResumePausedServerOrHideMissingToken() async throws {
        let (store, defaults, tokens) = try fixture()
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { _, token, _, observer in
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
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { handler, token, _, observer in
            let local = LocalEndpoint(MCPHTTPService(handler: handler, token: token, onEvent: observer))
            endpoint = local
            return local
        }
        store.agentServer = model
        // Setup events arrive from the listener, so wait for the check to settle.
        func setup(_ expected: (AgentServerModel.SetupCheck) -> Bool) async throws -> Bool {
            for _ in 0..<300 where !expected(model.setupCheck) {
                try await Task.sleep(for: .milliseconds(10))
            }
            return expected(model.setupCheck)
        }
        func confirmed(_ check: AgentServerModel.SetupCheck) -> Bool {
            if case .confirmed(_, "neonink-http-e2e") = check { true } else { false }
        }
        await model.setEnabled(true)
        model.showSetupCheck()
        let initialPort = await endpoint?.boundPort
        let token = try XCTUnwrap(tokens.load())
        let initial = LoopbackMCPClient(port: try XCTUnwrap(initialPort), token: token)
        defer { initial.invalidate() }
        let text = MCPClientConfiguration.generic.privateConfiguration(port: try XCTUnwrap(initialPort), helper: "", token: token)
        let export = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        let headers = try XCTUnwrap(export["headers"] as? [String: String])
        let connected = try await initial.postRaw(method: "server/discover", authorization: headers["Authorization"], includeDefaultAuth: false)
        XCTAssertEqual(connected.statusCode, 200)
        _ = try await initial.discover()
        let first = try await setup(confirmed)
        XCTAssertTrue(first)

        await model.rotateToken()
        XCTAssertEqual(model.setupCheck, .idle)
        model.showSetupCheck()
        let port = await endpoint?.boundPort
        let replacement = try XCTUnwrap(tokens.load())
        XCTAssertNotEqual(token, replacement)
        let current = LoopbackMCPClient(port: try XCTUnwrap(port), token: replacement)
        defer { current.invalidate() }
        let rejected = try await current.postRaw(method: "server/discover", authorization: "Bearer \(token)")
        XCTAssertEqual(rejected.statusCode, 401)
        let refused = try await setup { if case .waiting(_, .token) = $0 { true } else { false } }
        XCTAssertTrue(refused)
        // An older client reaches the endpoint with the right token. Setup names the problem and stays unconfirmed.
        let older = try await current.postRaw(method: "initialize", protocolVersion: "2025-06-18")
        XCTAssertEqual(older.statusCode, 400)
        let versioned = try await setup { if case .waiting(_, .version) = $0 { true } else { false } }
        XCTAssertTrue(versioned)

        // The helper reports a replaced token, then works again once it has the current one.
        let bearer = Mutex(token)
        let replies = AsyncStream<Data>.makeStream()
        var lines = replies.stream.makeAsyncIterator()
        // Without this limit, a reply that never comes would hang the test.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(30))
            replies.continuation.finish()
        }
        defer {
            watchdog.cancel()
            replies.continuation.finish()
        }
        let bridgePort = try XCTUnwrap(port)
        let bridge = DesktopBridge(client: .configured, connection: { (bridgePort, bearer.withLock { $0 }) },
                                   output: { replies.continuation.yield($0) })
        func list(_ id: Int) async -> String? {
            await bridge.receive(Data("{\"jsonrpc\":\"2.0\",\"id\":\(id),\"method\":\"tools/list\"}\n".utf8))
            guard let line = await lines.next(isolation: MainActor.shared) else { return nil }
            let reply = try? JSONSerialization.jsonObject(with: line) as? [String: Any]
            XCTAssertEqual(reply?["id"] as? Int, id)
            return String(decoding: line, as: UTF8.self)
        }
        let old = await list(1)
        bearer.withLock { $0 = replacement }
        let renewed = await list(2)
        await bridge.finish()
        XCTAssertTrue(try XCTUnwrap(old, "The bridge never answered").contains("didn’t accept the token"))
        XCTAssertTrue(try XCTUnwrap(renewed, "The bridge never answered").contains("list_libraries"))
        model.beginSetupCheck()
        _ = try await current.discover()
        let second = try await setup(confirmed)
        XCTAssertTrue(second)
        await model.revokeToken()
        XCTAssertEqual(model.setupCheck, .idle)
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
        let model = AgentServerModel(store: store, defaults: defaults, tokens: tokens) { handler, token, _, observer in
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

    private func unusedPort(_ store: AppStore) async throws -> Int {
        let probe = MCPHTTPService(handler: store.makeMCPToolHandler(), token: LoopbackMCPClient.makeBearerToken())
        let port = try await probe.start(port: 0)
        await probe.stop()
        return port
    }

    func testPairFailureAndCancelledOpenCleanUpBothCredentials() async throws {
        for failHelper in [true, false] {
            let (store, defaults, general) = try fixture()
            let server = MemoryTokens(), helper = MemoryTokens()
            let desktop = ClaudeDesktop(tokens: server, updateHelper: { secret in
                helper.token.withLock { $0 = secret }
                if secret != nil && failHelper { throw ClaudeDesktop.SetupError.keychain }
            }, prepare: { { throw ClaudeDesktop.SetupError.open } })
            // Whether each listener accepts Claude Desktop’s credentials.
            var acceptsDesktop: [Bool] = []
            let model = AgentServerModel(store: store, defaults: defaults, tokens: general, desktop: desktop) { handler, token, bearer, observer in
                acceptsDesktop.append(bearer != nil)
                return MCPHTTPService(handler: handler, token: token, desktopToken: bearer, onEvent: observer)
            }
            store.agentServer = model
            await model.setPort(try unusedPort(store))
            await model.connectDesktop(startServer: false)
            XCTAssertFalse(model.enabled)
            XCTAssertTrue(model.errorMessage?.contains("stopped") == true)
            XCTAssertEqual(acceptsDesktop, [])
            await model.connectDesktop(startServer: true)
            // A failed save never reaches a listener. A cancelled open replaces the one that accepted the credentials.
            XCTAssertEqual(acceptsDesktop, failHelper ? [false] : [true, false])
            XCTAssertNotNil(model.errorMessage)
            XCTAssertTrue(model.isRunning)
            XCTAssertFalse(model.desktopPaired)
            XCTAssertNil(try server.load())
            XCTAssertNil(try helper.load())
            XCTAssertNotNil(try general.load())
            XCTAssertFalse(FileManager.default.fileExists(atPath: DesktopEndpoint.location(state: store.persistence.fileURL).path))
            await model.shutdown()
        }
    }

    func testInterruptedPairingRemovesCredentialsOnNextLaunch() async throws {
        let (store, defaults, general) = try fixture()
        let server = MemoryTokens(), helper = MemoryTokens()
        let (reached, signal) = AsyncStream<Void>.makeStream()
        let (gate, release) = AsyncStream<Void>.makeStream()
        let desktop = ClaudeDesktop(tokens: server, updateHelper: { secret in
            helper.token.withLock { $0 = secret }
        }, prepare: { {
            signal.yield()
            for await _ in gate { break }
        } })
        let interrupted = AgentServerModel(store: store, defaults: defaults, tokens: general, desktop: desktop) { _, token, _, observer in
            Endpoint(token: token, observer: observer, fail: false)
        }
        let pairing = Task { await interrupted.connectDesktop(startServer: true) }
        for await _ in reached { break }
        XCTAssertNotNil(try server.load())
        XCTAssertNotNil(try helper.load())

        // A second model reads what the interrupted launch left in preferences.
        var bearers: [String?] = []
        let relaunched = AgentServerModel(store: store, defaults: defaults, tokens: general, desktop: desktop) { _, token, bearer, observer in
            bearers.append(bearer)
            return Endpoint(token: token, observer: observer, fail: false)
        }
        XCTAssertFalse(relaunched.desktopPaired)
        await relaunched.startIfEnabled()
        XCTAssertNil(try server.load())
        XCTAssertNil(try helper.load())
        XCTAssertFalse(relaunched.desktopCleanupNeeded)
        XCTAssertEqual(bearers, [nil])
        release.yield()
        await pairing.value
        await interrupted.shutdown()
        await relaunched.shutdown()
    }

    func testPairingOnABusyPortTriesOnce() async throws {
        let (store, defaults, general) = try fixture()
        let server = MemoryTokens(), helper = MemoryTokens()
        let desktop = ClaudeDesktop(tokens: server, updateHelper: { secret in helper.token.withLock { $0 = secret } }, prepare: { {} })
        var attempts = 0
        let model = AgentServerModel(store: store, defaults: defaults, tokens: general, desktop: desktop) { _, token, _, observer in
            attempts += 1
            return Endpoint(token: token, observer: observer, fail: true)
        }
        await model.connectDesktop(startServer: true)
        XCTAssertEqual(attempts, 1)
        XCTAssertTrue(model.errorMessage?.contains("port") == true)
        XCTAssertFalse(model.desktopPaired)
        XCTAssertFalse(model.desktopCleanupNeeded)
        XCTAssertNil(try server.load())
        XCTAssertNil(try helper.load())
        await model.shutdown()
    }

    func testDesktopBridgeAndServerLifecycle() async throws {
        try await desktopJourney(signedHelper: nil)
    }

    #if DEBUG
        /// Runs the real helper process and the unpacked extension with a synthetic secret in temporary
        /// storage. It never reaches Keychain, so it is safe on any Mac.
        func testPackagedDesktopHelperWithoutKeychain() async throws {
            try await signedJourney(identity: "-", keychain: false)
        }

        /// Opt in only on a disposable macOS account. A unique temporary state URL scopes the test item.
        func testSignedDesktopHelper() async throws {
            guard let identity = ProcessInfo.processInfo.environment["NEONINK_QA_SIGN_AS"], !identity.isEmpty else {
                throw XCTSkip("Set NEONINK_QA_SIGN_AS in a disposable test account to exercise Keychain.")
            }
            try await signedJourney(identity: identity, keychain: true)
        }

        /// Opt in with an installed Developer ID identity. Pairing and packaging use the shipped team
        /// requirement. The helper keeps its synthetic secret in temporary storage and never uses Keychain.
        /// Only codesign reaches the signing key, so macOS may ask before it signs.
        func testDeveloperIDHelperWithoutKeychain() async throws {
            let environment = ProcessInfo.processInfo.environment
            guard let identity = environment["NEONINK_QA_DEVELOPER_ID"], !identity.isEmpty else {
                throw XCTSkip("Set NEONINK_QA_DEVELOPER_ID and NEONINK_QA_TEAM_ID to check the shipped signing requirement.")
            }
            let team = try XCTUnwrap(environment["NEONINK_QA_TEAM_ID"], "Set NEONINK_QA_TEAM_ID to the expected team.")
            _ = try XCTUnwrap(team.wholeMatch(of: /[A-Z0-9]{10}/), "Use the 10-character Team ID.")
            try await signedJourney(identity: identity, keychain: false, team: team)
        }

        /// The shipped requirement refuses an ad hoc helper before sending it anything.
        func testShippedRequirementRefusesAdHocHelper() throws {
            let root = try makeTempDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            try assertRefusesAdHocHelper(in: root, team: "ABCDE12345")
        }

        func testDemoAcceptsOnlyThePinnedHelper() throws {
            let files = FileManager.default
            let root = try makeTempDirectory()
            defer { try? files.removeItem(at: root) }
            let helper = root.appendingPathComponent("neonink")
            try files.copyItem(at: Self.builtHelper, to: helper)
            try sign(helper, identity: "-")
            var code: SecStaticCode?
            var info: CFDictionary?
            XCTAssertEqual(SecStaticCodeCreateWithPath(helper as CFURL, [], &code), errSecSuccess)
            XCTAssertEqual(SecCodeCopySigningInformation(try XCTUnwrap(code), [], &info), errSecSuccess)
            let hash = try XCTUnwrap((info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data)
            let hex = hash.map { String(format: "%02x", $0) }.joined()
            let requirement = try XCTUnwrap(AgentHelper.developmentRequirement(hash: hex))
            let copy = root.appendingPathComponent("copy")
            try files.copyItem(at: helper, to: copy)
            XCTAssertTrue(AgentHelper.verifiedHelper(copy, requirement: requirement))
            let other = try XCTUnwrap(AgentHelper.developmentRequirement(hash: String(repeating: "0", count: 40)))
            XCTAssertFalse(AgentHelper.verifiedHelper(copy, requirement: other))
            for invalid in ["", String(hex.dropLast()), hex + "0", String(repeating: "g", count: 40)] {
                XCTAssertNil(AgentHelper.developmentRequirement(hash: invalid))
            }
        }

        private func sign(_ helper: URL, identity: String) throws {
            try run("/usr/bin/codesign", ["--force", "--identifier", AgentHelper.helperIdentifier, "--options", "runtime",
                                          "--timestamp=none", "--sign", identity, helper.path])
        }

        private func run(_ tool: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad, userInfo: [NSLocalizedDescriptionKey: "\(tool) failed"]) }
        }

        private func assertRefusesAdHocHelper(in root: URL, team: String) throws {
            let helper = root.appendingPathComponent("ad-hoc")
            try FileManager.default.copyItem(at: Self.builtHelper, to: helper)
            try sign(helper, identity: "-")
            try assertRefuses(helper, in: root, team: team)
        }

        /// Checks both the file and the running process. The secret is valid, so a helper that received it would save it.
        private func assertRefuses(_ helper: URL, in root: URL, team: String) throws {
            let requirement = try XCTUnwrap(AgentHelper.helperRequirement(team: team))
            XCTAssertFalse(AgentHelper.verifiedHelper(helper, requirement: requirement))
            let state = root.appendingPathComponent("\(UUID().uuidString)/state.json")
            try FileManager.default.createDirectory(at: state.deletingLastPathComponent(), withIntermediateDirectories: true)
            let environment = ["NEONINK_DESKTOP_QA_STATE": state.path]
            let secret = LoopbackMCPClient.makeBearerToken()
            XCTAssertThrowsError(try Self.runQAHelper(helper, secret: secret, environment: environment, team: team)) {
                XCTAssertEqual($0 as? AgentSetupAvailability.Block, .invalidHelper)
            }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.deletingLastPathComponent().path), [])
        }

        private static var builtHelper: URL {
            Bundle(for: AgentServerModelTests.self).bundleURL.deletingLastPathComponent().appendingPathComponent("NeonInkCLI")
        }

        private func signedJourney(identity: String, keychain: Bool, team: String? = nil) async throws {
            let files = FileManager.default
            let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            let helper = root.appendingPathComponent("Neon Ink.app/Contents/Helpers/neonink")
            try files.createDirectory(at: helper.deletingLastPathComponent(), withIntermediateDirectories: true)
            defer { try? files.removeItem(at: root) }
            try files.copyItem(at: Self.builtHelper, to: helper)
            try sign(helper, identity: identity)
            let shipped = try team.map { try XCTUnwrap(AgentHelper.helperRequirement(team: $0)) }
            if let team {
                try assertRefuses(helper, in: root, team: team == "ABCDE12345" ? "ABCDE12346" : "ABCDE12345")
                try assertRefusesAdHocHelper(in: root, team: team)
            }

            // Launch what Claude would launch: the command from the manifest in the unpacked extension.
            let package = try ClaudeDesktop.archive(helper: helper, version: "1.2.3", icon: Data([0])) { copy in
                shipped.map { AgentHelper.verifiedHelper(copy, requirement: $0) } ?? true
            }
            defer { try? files.removeItem(at: package.deletingLastPathComponent()) }
            let installed = root.appendingPathComponent("Extension")
            try run("/usr/bin/unzip", ["-q", package.path, "-d", installed.path])
            let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: installed.appendingPathComponent("manifest.json")))
            let server = try XCTUnwrap((manifest as? [String: Any])?["server"] as? [String: Any])
            let launch = try XCTUnwrap(server["mcp_config"] as? [String: Any])
            let command = try XCTUnwrap(launch["command"] as? String).replacingOccurrences(of: "${__dirname}", with: installed.path)
            try run("/usr/bin/codesign", ["--verify", "--strict", command])
            if let shipped { XCTAssertTrue(AgentHelper.verifiedHelper(URL(fileURLWithPath: command), requirement: shipped)) }
            try await desktopJourney(signedHelper: helper, keychain: keychain, team: team, launch: URL(fileURLWithPath: command),
                                     arguments: XCTUnwrap(launch["args"] as? [String]))
        }
    #endif

    private nonisolated static func runQAHelper(_ helper: URL, secret: String?, environment: [String: String], team: String? = nil) throws {
        if let team {
            guard let shipped = AgentHelper.helperRequirement(team: team) else { throw ClaudeDesktop.SetupError.keychain }
            return try ClaudeDesktop.runHelper(helper, secret: secret, requirement: shipped, environment: environment)
        }
        var requirement: SecRequirement?
        let expression = "identifier \"\(AgentHelper.helperIdentifier)\""
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement else { throw ClaudeDesktop.SetupError.keychain }
        try ClaudeDesktop.runHelper(helper, secret: secret, requirement: requirement, environment: environment)
    }

    private func desktopJourney(
        signedHelper: URL?, keychain: Bool = false, team: String? = nil, launch: URL? = nil, arguments: [String] = []
    ) async throws {
        let (store, defaults, general) = try fixture()
        let state = store.persistence.fileURL
        let root = state.deletingLastPathComponent()
        let notes = root.appendingPathComponent("Shared")
        let hidden = root.appendingPathComponent("Hidden")
        let files = FileManager.default
        try files.createDirectory(at: notes.appendingPathComponent("Excluded"), withIntermediateDirectories: true)
        try files.createDirectory(at: hidden, withIntermediateDirectories: true)
        try "# Synthetic".write(to: notes.appendingPathComponent("guide.md"), atomically: true, encoding: .utf8)
        try "Private text".write(to: notes.appendingPathComponent("Excluded/secret.md"), atomically: true, encoding: .utf8)
        let library = try XCTUnwrap(store.addLibrary(url: notes))
        _ = try XCTUnwrap(store.addLibrary(url: hidden))
        XCTAssertTrue(store.updateLibraryExclusions(id: library.id, exclusions: ["Excluded"]))
        let server = MemoryTokens(), helper = MemoryTokens()
        let replies = AsyncStream<Data>.makeStream()
        var iterator = replies.stream.makeAsyncIterator()
        let bridge = DesktopBridge(connection: { try DesktopEndpoint.connection(state: state, tokens: helper) },
                                   output: { replies.continuation.yield($0) })
        var environment = ["NEONINK_DESKTOP_QA_STATE": state.path]
        if keychain { environment["NEONINK_DESKTOP_QA_KEYCHAIN"] = "1" }
        let qaEnvironment = environment
        let process = Process(), input = Pipe(), output = Pipe()
        if let signedHelper {
            let probe = Process()
            probe.executableURL = signedHelper
            probe.arguments = ["desktop-qa-check"]
            probe.environment = environment
            try probe.run()
            probe.waitUntilExit()
            guard probe.terminationStatus == (keychain ? 2 : 3) else { return XCTFail("Expected a debug helper with QA isolation.") }
            process.executableURL = launch ?? signedHelper
            process.arguments = arguments
            process.environment = environment
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            Task.detached {
                var frame = Data()
                while true {
                    let bytes = output.fileHandleForReading.availableData
                    if bytes.isEmpty { break }
                    for byte in bytes {
                        frame.append(byte)
                        if byte == 10 {
                            replies.continuation.yield(frame)
                            frame = Data()
                        }
                    }
                }
                replies.continuation.finish()
            }
        }
        defer {
            if let signedHelper {
                try? input.fileHandleForWriting.close()
                if process.isRunning { process.terminate() }
                XCTAssertNoThrow(try Self.runQAHelper(signedHelper, secret: nil, environment: qaEnvironment, team: team))
            }
        }
        let watchdog = Task {
            try await Task.sleep(for: .seconds(30))
            replies.continuation.finish()
        }
        defer { watchdog.cancel() }
        let desktop = ClaudeDesktop(tokens: server, updateHelper: { secret in
            if let signedHelper { try Self.runQAHelper(signedHelper, secret: secret, environment: qaEnvironment, team: team) }
            helper.token.withLock { $0 = secret }
        }, prepare: { {} })
        var model = AgentServerModel(store: store, defaults: defaults, tokens: general, desktop: desktop)
        store.agentServer = model
        await model.setPort(try unusedPort(store))
        await model.connectDesktop(startServer: true)
        XCTAssertTrue(model.desktopPaired, model.errorMessage ?? "")
        let initial = try XCTUnwrap(general.load())
        let secret = try XCTUnwrap(server.load())
        XCTAssertNotEqual(initial, secret)
        // Memory tokens only mirror the helper. Check the file the helper process saves and removes.
        let savedSecret = root.appendingPathComponent("desktop-qa-secret")
        let checksFile = signedHelper != nil && !keychain
        if checksFile { XCTAssertEqual(try Data(contentsOf: savedSecret), Data(secret.utf8)) }
        let endpointFile = DesktopEndpoint.location(state: state)
        XCTAssertFalse(try Data(contentsOf: endpointFile).contains(Data(secret.utf8)))
        let client = LoopbackMCPClient(port: model.port, token: initial)
        defer { client.invalidate() }
        _ = try await client.discover()
        let rejected = try await client.postRaw(method: "server/discover", authorization: "Bearer \(secret)")
        XCTAssertEqual(rejected.statusCode, 401)

        typealias Object = [String: Any]
        func rpc(_ method: String, _ params: Object = [:]) async throws -> String {
            var data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": "test", "method": method, "params": params])
            data.append(10)
            if signedHelper != nil { try input.fileHandleForWriting.write(contentsOf: data) }
            else { await bridge.receive(data) }
            let next = await iterator.next(isolation: MainActor.shared)
            let reply = try XCTUnwrap(next)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: reply) as? Object)
            XCTAssertEqual(json["id"] as? String, "test")
            return String(decoding: reply, as: UTF8.self)
        }
        let handshake = try await rpc("initialize", ["protocolVersion": "2025-11-25", "clientInfo": ["name": "QA", "version": "1"], "capabilities": Object()])
        XCTAssertTrue(handshake.contains("2025-11-25"))
        let initialized = Data("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n".utf8)
        if signedHelper != nil { try input.fileHandleForWriting.write(contentsOf: initialized) }
        else { await bridge.receive(initialized) }
        let catalog = try await rpc("tools/list")
        XCTAssertTrue(catalog.contains("read_document"))
        let unsupported = try await rpc("server/discover", ["_meta": ["io.modelcontextprotocol/protocolVersion": "2099-01-01"]])
        XCTAssertTrue(unsupported.contains("-32022"))
        let modern: Object = ["io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientCapabilities": Object()]
        let discovery = try await rpc("server/discover", ["_meta": modern])
        XCTAssertTrue(discovery.contains("2026-07-28"))
        let modernCatalog = try await rpc("tools/list", ["_meta": modern])
        XCTAssertTrue(modernCatalog.contains("read_document"))
        let list: Object = ["name": "list_libraries", "arguments": Object(), "_meta": modern]
        let empty = try await rpc("tools/call", list)
        XCTAssertFalse(empty.contains("Shared"))
        XCTAssertTrue(store.setMCPAccessLevel(.readOnly, for: library.id))
        let visible = try await rpc("tools/call", list)
        XCTAssertTrue(visible.contains("Shared"))
        XCTAssertFalse(visible.contains("Hidden"))
        let id = library.id.uuidString
        let read = try await rpc("tools/call", ["name": "read_document", "arguments": ["library_id": id, "path": "guide.md"]])
        XCTAssertTrue(read.contains("Synthetic"))
        XCTAssertFalse(read.contains("resultType"))
        let excluded = try await rpc("tools/call", ["name": "read_document", "arguments": ["library_id": id, "path": "Excluded/secret.md"]])
        XCTAssertTrue(excluded.contains("\"isError\":true"))
        XCTAssertFalse(excluded.contains("Private text"))
        let write = try await rpc("tools/call", ["name": "create_document", "arguments": [
            "library_id": id, "path": "blocked.md", "preview": false, "content": "Blocked"
        ] as Object])
        XCTAssertTrue(write.contains("write_access_required"))
        XCTAssertFalse(files.fileExists(atPath: notes.appendingPathComponent("blocked.md").path))
        if signedHelper == nil {
            helper.token.withLock { $0 = LoopbackMCPClient.makeBearerToken() }
            let wrong = try await rpc("tools/list")
            XCTAssertTrue(wrong.contains("Reconnect"))
            try helper.remove()
            let missing = try await rpc("tools/list")
            XCTAssertTrue(missing.contains("reconnect"))
            helper.token.withLock { $0 = secret }
        }
        await model.setPaused(true)
        let paused = try await rpc("tools/list")
        XCTAssertTrue(paused.contains("resume"))
        await model.setPaused(false)
        let resumed = try await rpc("tools/list")
        XCTAssertTrue(resumed.contains("list_libraries"))
        await model.rotateToken()
        XCTAssertNotEqual(initial, try general.load())
        XCTAssertEqual(secret, try server.load())
        let rotated = try await rpc("tools/list")
        XCTAssertTrue(rotated.contains("list_libraries"))
        let oldPort = model.port
        await model.setPort(try unusedPort(store))
        XCTAssertNotEqual(oldPort, model.port)
        let moved = try await rpc("tools/list")
        XCTAssertTrue(moved.contains("list_libraries"))
        await model.shutdown()
        let quit = try await rpc("tools/list")
        XCTAssertTrue(quit.contains("resume"))
        model = AgentServerModel(store: store, defaults: defaults, tokens: general, desktop: desktop)
        store.agentServer = model
        await model.startIfEnabled()
        let restarted = try await rpc("tools/list")
        XCTAssertTrue(restarted.contains("list_libraries"))
        let (_, oldBearer) = try DesktopEndpoint.connection(state: state, tokens: helper)
        let survivingClient = LoopbackMCPClient(port: model.port, token: try XCTUnwrap(general.load()))
        defer { survivingClient.invalidate() }
        await model.disconnectDesktop()
        XCTAssertTrue(model.isRunning)
        _ = try await survivingClient.discover()
        let refused = try await survivingClient.postRaw(method: "server/discover", authorization: "Bearer \(oldBearer)")
        XCTAssertEqual(refused.statusCode, 401)
        XCTAssertNil(try server.load())
        XCTAssertNil(try helper.load())
        if checksFile { XCTAssertFalse(files.fileExists(atPath: savedSecret.path)) }
        let disconnected = try await rpc("tools/list")
        XCTAssertTrue(disconnected.contains("reconnect"))
        await model.connectDesktop(startServer: false)
        XCTAssertTrue(model.desktopPaired)
        if checksFile { XCTAssertTrue(files.fileExists(atPath: savedSecret.path)) }
        await model.revokeToken()
        if checksFile { XCTAssertFalse(files.fileExists(atPath: savedSecret.path)) }
        XCTAssertNil(try server.load())
        XCTAssertNil(try helper.load())
        XCTAssertNil(try general.load())
        await model.setEnabled(true)
        let revoked = try await rpc("tools/list")
        XCTAssertTrue(revoked.contains("reconnect"))
        await model.shutdown()
        await bridge.finish()
    }

    func testFailedDisconnectPersistsAndRetriesAcrossLaunchAndPairing() async throws {
        let (store, defaults, general) = try fixture()
        let server = MemoryTokens(), helper = MemoryTokens()
        let desktop = ClaudeDesktop(tokens: server, updateHelper: { secret in
            if secret == nil { try helper.remove() }
            else { helper.token.withLock { $0 = secret } }
        }, prepare: { {} })
        var model = AgentServerModel(store: store, defaults: defaults, tokens: general, desktop: desktop)
        store.agentServer = model
        await model.setPort(try unusedPort(store))
        await model.connectDesktop(startServer: true)
        let old = try XCTUnwrap(server.load())
        helper.locked.withLock { $0 = true }
        await model.disconnectDesktop()
        XCTAssertTrue(model.desktopCleanupNeeded)
        XCTAssertFalse(model.desktopPaired)
        XCTAssertNil(try server.load())
        XCTAssertTrue(model.isRunning)
        await model.shutdown()
        model = AgentServerModel(store: store, defaults: defaults, tokens: general, desktop: desktop)
        store.agentServer = model
        XCTAssertTrue(model.desktopCleanupNeeded)
        await model.startIfEnabled()
        XCTAssertTrue(model.desktopCleanupNeeded)
        XCTAssertFalse(model.desktopPaired)
        XCTAssertFalse(FileManager.default.fileExists(atPath: DesktopEndpoint.location(state: store.persistence.fileURL).path))
        await model.connectDesktop(startServer: false)
        XCTAssertFalse(model.desktopPaired)
        helper.locked.withLock { $0 = false }
        await model.disconnectDesktop()
        XCTAssertFalse(model.desktopCleanupNeeded)
        XCTAssertNil(try helper.load())
        await model.connectDesktop(startServer: false)
        XCTAssertNotEqual(try server.load(), old)
        server.locked.withLock { $0 = true }
        await model.disconnectDesktop()
        XCTAssertTrue(model.desktopCleanupNeeded)
        server.locked.withLock { $0 = false }
        await model.connectDesktop(startServer: false)
        XCTAssertTrue(model.desktopPaired)
        XCTAssertFalse(model.desktopCleanupNeeded)
    }

    func testFailedRevokeShowsBothErrorsAndKeepsAccessOffUntilRetry() async throws {
        let (store, defaults, general) = try fixture()
        let server = MemoryTokens(), helper = MemoryTokens()
        let desktop = ClaudeDesktop(tokens: server, updateHelper: { secret in
            helper.token.withLock { $0 = secret }
        }, prepare: { {} })
        var model = AgentServerModel(store: store, defaults: defaults, tokens: general, desktop: desktop)
        store.agentServer = model
        await model.setPort(try unusedPort(store))
        await model.connectDesktop(startServer: true)
        general.locked.withLock { $0 = true }
        server.locked.withLock { $0 = true }
        await model.revokeToken()
        XCTAssertFalse(model.enabled)
        XCTAssertFalse(model.isRunning)
        XCTAssertFalse(model.desktopPaired)
        XCTAssertTrue(model.desktopCleanupNeeded)
        XCTAssertTrue(model.errorMessage?.contains("Claude Desktop") == true)
        XCTAssertTrue(model.errorMessage?.contains("server token") == true)
        XCTAssertNil(try helper.load())
        server.locked.withLock { $0 = false }
        await model.disconnectDesktop()
        XCTAssertFalse(model.desktopCleanupNeeded)
        XCTAssertTrue(model.revocationPending)
        XCTAssertTrue(model.errorMessage?.contains("Revoke Again") == true)

        // Quitting must not make the token usable again.
        func relaunch() async {
            await model.shutdown()
            model = AgentServerModel(store: store, defaults: defaults, tokens: general, desktop: desktop)
            store.agentServer = model
        }
        await relaunch()
        XCTAssertTrue(model.revocationPending)
        await model.startIfEnabled()
        XCTAssertTrue(model.revocationPending)
        XCTAssertFalse(model.isRunning)
        XCTAssertTrue(model.errorMessage?.contains("Revoke Again") == true)
        XCTAssertNotNil(general.token.withLock { $0 })
        general.locked.withLock { $0 = false }
        await model.setEnabled(true)
        XCTAssertFalse(model.isRunning)
        await model.revokeToken()
        XCTAssertFalse(model.desktopCleanupNeeded)
        XCTAssertFalse(model.isRunning)
        XCTAssertNil(try general.load())
        XCTAssertNil(try server.load())
        await relaunch()
        XCTAssertFalse(model.revocationPending)
        await model.startIfEnabled()
        XCTAssertFalse(model.isRunning)
        XCTAssertNil(model.errorMessage)
    }
}
