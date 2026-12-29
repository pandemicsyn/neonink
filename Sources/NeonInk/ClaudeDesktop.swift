import AppKit
import NeonInkCore
import NeonInkDesktop
import Security

struct ClaudeDesktop: Sendable {
    let tokens: any MCPTokenStore
    let updateHelper: @Sendable (String?) throws -> Void
    let prepare: @MainActor @Sendable () async throws -> (@MainActor @Sendable () async throws -> Void)

    var endpointFile: URL?

    enum SetupError: LocalizedError {
        case archive, open, keychain

        var errorDescription: String? {
            switch self {
            case .archive: "Couldn’t prepare the extension. Check available disk space and try again."
            case .open: "Claude couldn’t open the extension. Check whether your organization allows local extensions."
            case .keychain: "Couldn’t update Claude Desktop access. Unlock Keychain and try again."
            }
        }
    }

    @MainActor
    static func availability() async -> AgentSetupAvailability.Block? {
        let installed = AgentApp.claudeDesktop.installedURL != nil
        return await Task.detached { AgentHelper.helperAvailability(hasClaude: installed).claudeBlock }.value
    }

    static func live(state: URL) -> Self {
        let workspace = DesktopWorkspace(state: state)
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let helper = app.appendingPathComponent("Contents/Helpers/neonink")
        return Self(tokens: KeychainMCPTokenStore(stateURL: state, purpose: .desktopServer), updateHelper: { secret in
            guard let requirement = AgentHelper.bundledHelperRequirement(),
                  AgentHelper.verifiedHelper(helper, requirement: requirement) else { throw AgentSetupAvailability.Block.invalidHelper }
            try runHelper(helper, secret: secret, requirement: requirement, environment: workspace.environment)
        }, prepare: {
            if let block = await availability() { throw block }
            guard let claude = AgentApp.claudeDesktop.installedURL else {
                throw AgentSetupAvailability.Block.missingClaude
            }
            guard let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                  let iconURL = Bundle.main.url(forResource: "Neon", withExtension: "icns"),
                  let icon = AgentHelper.pngIcon(iconURL)
            else { throw SetupError.archive }
            let package = try await Task.detached {
                guard let requirement = AgentHelper.bundledHelperRequirement() else { throw AgentSetupAvailability.Block.unsigned }
                return try archive(helper: helper, version: version, icon: icon, workspace: workspace) { AgentHelper.verifiedHelper($0, requirement: requirement) }
            }.value
            // Launch Services can return before Claude has read the archive.
            Task {
                try? await Task.sleep(for: .seconds(600))
                try? FileManager.default.removeItem(at: package.deletingLastPathComponent())
            }
            return {
                let opened = await withCheckedContinuation { continuation in
                    NSWorkspace.shared.open([package], withApplicationAt: claude, configuration: .init()) { application, error in
                        continuation.resume(returning: application != nil && error == nil)
                    }
                }
                guard opened else { throw SetupError.open }
            }
        }, endpointFile: DesktopEndpoint.location(state: workspace.state))
    }

    static func runHelper(_ helper: URL, secret: String?, requirement: SecRequirement, environment: [String: String] = [:]) throws {
        try AgentHelper.runVerifiedHelper(helper, arguments: [secret == nil ? "desktop-forget" : "desktop-pair"],
                                          secret: secret, requirement: requirement, environment: environment)
    }

    /// The extension carries its own signed copy of the helper, the layout MCPB documents for binaries.
    /// `verify` checks that copy, so nothing can change between the check and the archive.
    static func archive(helper: URL, version: String, icon: Data, workspace: DesktopWorkspace? = nil, verify: (URL) -> Bool) throws -> URL {
        let entry = "server/neonink"
        var launch: [String: Any] = ["command": "${__dirname}/" + entry, "args": ["desktop-stdio"]]
        if let workspace, !workspace.environment.isEmpty { launch["env"] = workspace.environment }
        let manifest: [String: Any] = [
            "manifest_version": "0.3", "name": "neonink", "display_name": "Neon Ink",
            "version": version, "description": AgentPluginCopy.claude.introduction,
            "long_description": AgentPluginCopy.claude.description,
            "homepage": "https://neonink.app/", "documentation": "https://neonink.app/mcp/",
            "author": ["name": "Neon Ink", "url": "https://neonink.app/"],
            "compatibility": ["platforms": ["darwin"]], "icon": "icon.png", "tools_generated": true,
            "server": ["type": "binary", "entry_point": entry, "mcp_config": launch] as [String: Any]
        ]
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent("NeonInk-" + UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try JSONSerialization.data(withJSONObject: manifest).write(to: directory.appendingPathComponent("manifest.json"))
            try icon.write(to: directory.appendingPathComponent("icon.png"))
            let copy = directory.appendingPathComponent(entry)
            try files.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: false)
            try files.copyItem(at: helper, to: copy)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copy.path)
            guard verify(copy) else { throw AgentSetupAvailability.Block.invalidHelper }
            let zip = Process()
            zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
            zip.currentDirectoryURL = directory
            zip.environment = [:]
            zip.arguments = ["-q", "-X", "Neon Ink.mcpb", "manifest.json", "icon.png", entry]
            try zip.run()
            zip.waitUntilExit()
            guard zip.terminationStatus == 0 else { throw SetupError.archive }
            return directory.appendingPathComponent("Neon Ink.mcpb")
        } catch {
            try? files.removeItem(at: directory)
            if error is AgentSetupAvailability.Block { throw error }
            throw SetupError.archive
        }
    }
}
