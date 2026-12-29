import AppKit
@testable import NeonInk
import NeonInkCore
import NeonInkMCP
import SwiftUI
import XCTest

/// Agent settings have to fit beside the sidebar at the minimum Settings width.
@MainActor
final class AgentSettingsLayoutTests: XCTestCase {
    private final class Endpoint: AgentEndpoint {
        func start(port: Int) async throws -> Int { port }
        func stop() async {}
        func notifyLibrariesChanged() async {}
    }

    private final class Tokens: NeonInkMCP.MCPTokenStore {
        func load() throws -> String? { "example" }
        func replace() throws -> String { "example" }
        func remove() throws {}
    }

    /// The 840-point window less its sidebar and divider.
    private let width: CGFloat = 840 - 195 - 1

    private func makeStore() throws -> AppStore {
        let id = "NeonInkTests-\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")), autoLaunchRestore: false)
        store.agentServer = try AgentServerModel(
            store: store, defaults: XCTUnwrap(UserDefaults(suiteName: id)), tokens: Tokens()
        ) { _, _, _, _ in Endpoint() }
        addTeardownBlock { @MainActor in
            await store.agentServer.shutdown()
            store.shutdownMonitoring()
            UserDefaults.standard.removePersistentDomain(forName: id)
            try? FileManager.default.removeItem(at: root)
        }
        return store
    }

    private func measure(_ view: some View, width: CGFloat = 528, height: CGFloat = 550) -> NSSize {
        NSHostingController(rootView: view).sizeThatFits(in: NSSize(width: width, height: height))
    }

    func testAppAndLibraryListsFitAtMinimumWidth() async throws {
        let store = try makeStore()
        let view = AgentSettingsView(store: store)
        XCTAssertLessThanOrEqual(measure(view, width: width).width, width + 1)
        for i in 0..<6 {
            let folder = store.persistence.fileURL.deletingLastPathComponent().appendingPathComponent("\(i)/" + String(repeating: "Long name ", count: 10))
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let library = try XCTUnwrap(store.addLibrary(url: folder))
            _ = store.setMCPAccessLevel(.readWrite, for: library.id)
        }
        await store.agentServer.setEnabled(true)
        XCTAssertLessThanOrEqual(measure(view, width: width).width, width + 1)
        await store.agentServer.setPaused(true)
        XCTAssertLessThanOrEqual(measure(view, width: width).width, width + 1)
    }

    func testEverySetupSheetFitsTheMinimumSettingsWindow() async throws {
        let store = try makeStore()
        let server = store.agentServer
        await server.setEnabled(true)
        XCTAssertNil(server.setupRequirement)
        func check(_ view: some View, _ name: String) {
            let size = measure(view)
            XCTAssertLessThanOrEqual(size.width, width, name)
            XCTAssertLessThanOrEqual(size.height, 530, name)
            XCTAssertGreaterThan(size.height, 120, name)
        }
        check(ClaudeDesktopSetupView(store: store), "Claude Desktop")
        check(AgentServerSettingsView(agentServer: server), "Server Settings")
        check(AgentActivityView(agentServer: server), "Activity")
        check(AgentCommandLineView(store: store), "Command Line")
        let helper = URL(filePath: "/Applications/Neon Ink.app/Contents/Helpers/neonink")
        for app in AgentApp.allCases where app != .claudeDesktop {
            server.setupClient = try XCTUnwrap(app.configuration)
            for installed in [true, false] {
                let view = AgentClientSetupView(store: store, app: app, helper: helper, codexInstalled: installed, showLibraryAccess: {})
                server.beginSetupCheck()
                check(view, app.name)
                server.record(.request(method: "tools/list", tool: nil, client: "test-app", status: 200, setup: .succeeded(.now, Date())))
                check(view, app.name)
            }
        }
        await server.setPaused(true)
        XCTAssertEqual(server.setupCheck, .idle)
        let requirement = try XCTUnwrap(server.setupRequirement)
        XCTAssertTrue(requirement.contains("Resume"))
        check(AgentClientSetupView(store: store, app: .codex, helper: helper, showLibraryAccess: {}), "Paused")
    }
}
