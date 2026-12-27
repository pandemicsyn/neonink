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

    /// The 840-point window less its sidebar, divider and content padding.
    private let width: CGFloat = 840 - 195 - 1 - 40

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

    /// The size the view takes when offered `width`. Controls that can’t shrink make it wider.
    private func size(offered width: CGFloat, store: AppStore) -> NSSize {
        let view = AgentClientSetupView(
            store: store, helper: URL(filePath: "/Applications/Neon Ink.app/Contents/Helpers/neonink"), showLibraryAccess: {}
        )
        return NSHostingController(rootView: view).sizeThatFits(in: NSSize(width: width, height: 10000))
    }

    func testEverySetupPathFitsTheMinimumSettingsWidth() async throws {
        let store = try makeStore()
        await store.agentServer.setEnabled(true)
        XCTAssertNil(store.agentServer.setupRequirement)
        // Confirm this measurement notices controls that don’t fit.
        XCTAssertGreaterThan(size(offered: 120, store: store).width, 121)
        for client in MCPClientConfiguration.allCases {
            store.agentServer.setupClient = client
            store.agentServer.beginSetupCheck()
            let waiting = size(offered: width, store: store)
            XCTAssertLessThanOrEqual(waiting.width, width + 1, client.title)
            XCTAssertLessThan(waiting.height, 900, client.title)
            store.agentServer.record(.request(
                method: "tools/list", tool: nil, client: "codex-mcp-client", status: 200, setup: .succeeded(.now, Date())
            ))
            XCTAssertLessThanOrEqual(size(offered: width, store: store).width, width + 1, client.title)
        }
        // Pausing hides the steps and the earlier result.
        let connected = size(offered: width, store: store).height
        await store.agentServer.setPaused(true)
        XCTAssertEqual(store.agentServer.setupCheck, .idle)
        XCTAssertLessThan(size(offered: width, store: store).height, connected / 2)
    }
}
