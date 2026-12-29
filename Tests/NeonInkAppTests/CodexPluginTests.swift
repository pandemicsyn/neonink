import Foundation
@testable import NeonInk
import XCTest

final class CodexPluginTests: XCTestCase {
    private let files = FileManager.default

    private func fixture() throws -> (URL, URL) {
        let home = files.temporaryDirectory.appendingPathComponent("QA + Mac #1 \(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: home, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: home) }
        let helper = home.appendingPathComponent("source")
        try Data("synthetic helper".utf8).write(to: helper)
        return (home.appendingPathComponent("Codex", isDirectory: true), helper)
    }

    private func object(_ file: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    func testSelfContainedPluginAndInstallLink() throws {
        let (root, helper) = try fixture()
        let plugin = CodexPlugin(helper: helper, port: 8175)
        let link = try plugin.prepare(in: root, version: "1.0.23", icon: Data([1, 2])) { copy in
            XCTAssertNotEqual(copy, helper)
            return (try? Data(contentsOf: copy)) == Data("synthetic helper".utf8)
        }
        XCTAssertEqual(link.scheme, "codex")
        XCTAssertEqual(link.host, "plugins")
        XCTAssertEqual(link.path, "/neonink")
        XCTAssertFalse(link.absoluteString.contains("+"))
        let query = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems
        let catalog = root.appendingPathComponent(".agents/plugins/marketplace.json")
        XCTAssertEqual(query, [.init(name: "marketplacePath", value: catalog.path)])
        let manifest = try object(catalog)
        XCTAssertEqual(manifest["name"] as? String, "neon-ink")
        let entry = try XCTUnwrap((manifest["plugins"] as? [[String: Any]])?.first)
        XCTAssertEqual(entry["name"] as? String, "neonink")
        XCTAssertEqual(entry["source"] as? [String: String], ["source": "local", "path": "./plugins/neonink"])
        let folder = root.appendingPathComponent("plugins/neonink")
        let metadata = try object(folder.appendingPathComponent("plugin.json"))
        XCTAssertEqual(metadata["version"] as? String, "1.0.23")
        XCTAssertEqual(metadata["name"] as? String, "neonink")
        let extensions = try XCTUnwrap(metadata["extensions"] as? [String: [String: [String: Any]]])
        let appearance = try XCTUnwrap(extensions["com.openai"]?["interface"])
        let summary = try XCTUnwrap(appearance["shortDescription"] as? String)
        let description = try XCTUnwrap(appearance["longDescription"] as? String)
        XCTAssertEqual(summary, AgentPluginCopy.codex.introduction)
        XCTAssertEqual(description, metadata["description"] as? String)
        XCTAssertTrue(description.contains("Codex"))
        XCTAssertFalse(description.contains("Claude"))
        XCTAssertFalse(description.contains(summary))
        XCTAssertTrue(description.contains("Inbox"))
        let starters = try XCTUnwrap(appearance["defaultPrompt"] as? [String])
        XCTAssertEqual(starters.first, "What all can you do with Neon Ink?")
        XCTAssertEqual(starters.count, 3)
        XCTAssertEqual(Set(starters).count, starters.count)
        XCTAssertTrue(starters.allSatisfy { !$0.isEmpty && $0.count <= 128 && !$0.contains("\n") })
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("assets/icon.png")), Data([1, 2]))
        let serverFile = folder.appendingPathComponent("mcp.json")
        let servers = try XCTUnwrap(object(serverFile)["mcpServers"] as? [String: [String: Any]])
        let server = try XCTUnwrap(servers["neonink"])
        XCTAssertEqual(server["type"] as? String, "stdio")
        XCTAssertEqual(server["command"] as? String, "./bin/neonink")
        XCTAssertEqual(server["args"] as? [String], ["mcp"])
        XCTAssertEqual(server["env"] as? [String: String], ["NEON_INK_MCP_PORT": "8175"])
        XCTAssertEqual(Set(server.keys), ["type", "command", "args", "env"])
        XCTAssertTrue(files.isExecutableFile(atPath: folder.appendingPathComponent("bin/neonink").path))
        XCTAssertTrue(CodexPlugin.prompt.contains(CodexPlugin.command))
        XCTAssertTrue(CodexPlugin.prompt.contains("Install or update"))
        XCTAssertTrue(CodexPlugin.prompt.contains("Keep any connections I set up manually"))
        for text in try [CodexPlugin.prompt, String(contentsOf: catalog, encoding: .utf8), String(contentsOf: serverFile, encoding: .utf8),
                         String(contentsOf: folder.appendingPathComponent("plugin.json"), encoding: .utf8)] {
            for term in [helper.path, root.path, "NEON_INK_MCP_TOKEN", "pbpaste", "mcp add", "config.toml"] {
                XCTAssertFalse(text.contains(term), term)
            }
        }
    }

    func testFirstInstallCanCreateTheApplicationSupportDirectory() throws {
        let (folder, helper) = try fixture()
        let root = folder.appendingPathComponent("NeonInk/Codex")
        _ = try CodexPlugin(helper: helper, port: 7483).prepare(in: root, version: "1.0.0", icon: nil) { _ in true }
        XCTAssertTrue(files.fileExists(atPath: root.appendingPathComponent("plugins/neonink/plugin.json").path))
    }

    func testRefreshReplacesOnlyGeneratedFilesAndVerifiesBeforePublishing() throws {
        let (root, helper) = try fixture()
        let first = CodexPlugin(helper: helper, port: 8175)
        let second = CodexPlugin(helper: helper, port: 9111)
        let url = try first.prepare(in: root, version: "1.0.1", icon: nil) { _ in true }
        let file = root.appendingPathComponent("plugins/neonink/mcp.json")
        let original = try Data(contentsOf: file)
        XCTAssertThrowsError(try second.prepare(in: root, version: "1.0.2", icon: nil) { _ in false }) {
            XCTAssertEqual($0 as? AgentSetupAvailability.Block, .invalidHelper)
        }
        XCTAssertEqual(try Data(contentsOf: file), original)
        let stale = root.appendingPathComponent("plugins/neonink/hooks.json")
        try Data("unused".utf8).write(to: stale)
        let refreshed = try second.prepare(in: root, version: "1.0.2", icon: nil) { _ in true }
        XCTAssertEqual(refreshed, url)
        XCTAssertFalse(files.fileExists(atPath: stale.path))
        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("9111"))
        XCTAssertEqual(try Set(files.contentsOfDirectory(atPath: root.deletingLastPathComponent().path)), ["Codex", "source"])
    }

    func testLeavesUnrelatedFoldersAndLinksAlone() throws {
        let (root, helper) = try fixture()
        let plugin = CodexPlugin(helper: helper, port: 8175)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        let existing = root.appendingPathComponent("other")
        try Data([3]).write(to: existing)
        XCTAssertThrowsError(try plugin.prepare(in: root, version: "1.0.1", icon: nil) { _ in true })
        XCTAssertEqual(try Data(contentsOf: existing), Data([3]))
        let sibling = root.deletingLastPathComponent().appendingPathComponent("sibling")
        _ = try plugin.prepare(in: sibling, version: "1.0.1", icon: nil) { _ in true }
        try files.removeItem(at: root)
        try files.createSymbolicLink(at: root, withDestinationURL: sibling)
        XCTAssertThrowsError(try plugin.prepare(in: root, version: "1.0.2", icon: nil) { _ in true })
        XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: root.path), sibling.path)
    }
}
