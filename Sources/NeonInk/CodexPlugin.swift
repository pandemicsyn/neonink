import AppKit
import Foundation

/// A local marketplace for the Codex install sheet. Codex owns installation and
/// updates. Nothing here reads or writes the user's Codex configuration.
struct CodexPlugin {
    let helper: URL
    let port: Int

    static let name = "neonink"
    static let marketplace = "neon-ink"
    static let starterPrompts = [
        "What all can you do with Neon Ink?",
        "Which Neon Ink libraries can you see, and where can you make changes?",
        "Preview a weekend packing list in Neon Ink. If you can’t create notes, show the draft here. Don’t save it."
    ]

    enum Failure: LocalizedError {
        case prepare, open

        var errorDescription: String? {
            switch self {
            case .prepare: "Neon Ink couldn’t prepare the plugin. Check available disk space or choose Manual Setup."
            case .open: "Codex couldn’t open the plugin. Copy the prompt and paste it in a local Codex chat."
            }
        }
    }

    static var root: URL {
        URL.applicationSupportDirectory.appendingPathComponent("NeonInk/Codex", isDirectory: true)
    }

    /// Both paths install the same local plugin. No credentials, library names,
    /// account names or user-specific paths go to the clipboard.
    static let command = #"codex plugin marketplace add "$HOME/Library/Application Support/NeonInk/Codex" && codex plugin add neonink@neon-ink"#
    static let prompt = """
    Install or update the Neon Ink plugin in Codex on this Mac. \
    Keep any connections I set up manually. \
    Check that the tools are available without opening my notes or showing sign-in details.

    \(command)
    """

    /// Make the entire package in a fresh directory so a previous copy can’t
    /// contribute stale hooks, skills or scripts to the installation.
    func prepare(in root: URL, version: String, icon: Data?, verify: (URL) -> Bool) throws -> URL {
        let files = FileManager.default
        let marker = ".neonink-generated"
        let signature = Data("Neon Ink local plugin".utf8)
        let replacing = files.fileExists(atPath: root.path)
        if replacing {
            let existing = root.appendingPathComponent(marker)
            guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false,
                  (try? existing.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                  (try? Data(contentsOf: existing)) == signature else { throw Failure.prepare }
        }
        let stage = root.deletingLastPathComponent().appendingPathComponent("Codex-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: stage) }
        try signature.write(to: stage.appendingPathComponent(marker))
        let plugin = stage.appendingPathComponent("plugins/neonink", isDirectory: true)
        let binary = plugin.appendingPathComponent("bin/neonink")
        try files.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Copy bytes, never a symlink to the source app.
        try Data(contentsOf: helper).write(to: binary, options: .withoutOverwriting)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        guard verify(binary) else { throw AgentSetupAvailability.Block.invalidHelper }

        func write(_ object: [String: Any], to url: URL) throws {
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]).write(to: url)
        }
        var appearance: [String: Any] = [
            "displayName": "Neon Ink", "category": "Productivity",
            "shortDescription": AgentPluginCopy.codex.introduction,
            "longDescription": AgentPluginCopy.codex.description,
            "defaultPrompt": Self.starterPrompts,
            "developerName": "Neon Ink", "websiteURL": "https://neonink.app/"
        ]
        if let icon {
            let logo = plugin.appendingPathComponent("assets/icon.png")
            try files.createDirectory(at: logo.deletingLastPathComponent(), withIntermediateDirectories: true)
            try icon.write(to: logo)
            appearance["logo"] = "./assets/icon.png"
            appearance["composerIcon"] = "./assets/icon.png"
        }
        try write([
            "$schema": "https://agent-plugins.org/schemas/1.0.0/plugin.schema.json",
            "name": Self.name, "version": version,
            "description": AgentPluginCopy.codex.description,
            "extensions": ["com.openai": ["interface": appearance]]
        ], to: plugin.appendingPathComponent("plugin.json"))
        let server: [String: Any] = [
            "type": "stdio", "command": "./bin/neonink", "args": ["mcp"],
            "env": ["NEON_INK_MCP_PORT": String(port)]
        ]
        try write([
            "$schema": "https://agent-plugins.org/schemas/1.0.0/mcp.schema.json",
            "mcpServers": [Self.name: server]
        ], to: plugin.appendingPathComponent("mcp.json"))
        let catalog = ".agents/plugins/marketplace.json"
        let entry: [String: Any] = [
            "name": Self.name, "category": "Productivity",
            "source": ["source": "local", "path": "./plugins/neonink"],
            "policy": ["installation": "AVAILABLE", "authentication": "ON_INSTALL"]
        ]
        try write([
            "name": Self.marketplace, "interface": ["displayName": "Neon Ink"], "plugins": [entry]
        ], to: stage.appendingPathComponent(catalog))
        if replacing {
            _ = try files.replaceItemAt(root, withItemAt: stage)
        } else {
            try files.moveItem(at: stage, to: root)
        }
        var link = URLComponents()
        link.scheme = "codex"
        link.host = "plugins"
        link.path = "/\(Self.name)"
        link.queryItems = [.init(name: "marketplacePath", value: root.appendingPathComponent(catalog).path)]
        link.percentEncodedQuery = link.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = link.url else { throw Failure.prepare }
        return url
    }

    @MainActor
    static func open(_ url: URL) async throws {
        guard let app = AgentApp.codex.installedURL else { throw Failure.open }
        let opened = await withCheckedContinuation { continuation in
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init()) { app, error in
                continuation.resume(returning: app != nil && error == nil)
            }
        }
        guard opened else { throw Failure.open }
    }
}
