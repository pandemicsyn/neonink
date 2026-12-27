import AppKit
import ImageIO
import NeonInkCore
import NeonInkDesktop
import Security

struct DesktopAvailability {
    enum Block: LocalizedError {
        case profile, location, testBuild, unsigned, missingHelper, invalidHelper, missingClaude

        var errorDescription: String? {
            switch self {
            case .profile: "This profile is isolated. Open Neon Ink with your usual profile to connect."
            case .location: "Neon Ink needs a permanent location. Move it to Applications and open it there."
            case .testBuild: "This test build can’t connect. Install the Mac app from neonink.app."
            case .unsigned: "Neon Ink couldn’t verify its signature. Install a signed copy from neonink.app."
            case .missingHelper: "The Neon Ink helper is missing. Reinstall Neon Ink from neonink.app."
            case .invalidHelper: "Neon Ink couldn’t verify the helper’s signature. Reinstall Neon Ink from neonink.app."
            case .missingClaude: "Claude Desktop wasn’t found. Install it, then return to Settings."
            }
        }
    }

    let app: URL
    let userApplications: URL
    let defaultProfile: Bool
    let testBuild: Bool
    let signed: Bool
    let hasHelper: Bool
    let verifiedHelper: Bool
    let hasClaude: Bool

    var block: Block? {
        guard defaultProfile else { return .profile }
        let resolved = app.resolvingSymlinksInPath().standardizedFileURL
        let path = resolved.path
        guard path.hasPrefix("/Applications/") || path.hasPrefix(userApplications.resolvingSymlinksInPath().standardizedFileURL.path + "/"),
              !path.hasPrefix("/Volumes/"), !resolved.pathComponents.contains("AppTranslocation"),
              !resolved.pathComponents.contains(".build"), !path.contains("${") else { return .location }
        guard !testBuild else { return .testBuild }
        guard signed else { return .unsigned }
        guard hasHelper else { return .missingHelper }
        guard verifiedHelper else { return .invalidHelper }
        return hasClaude ? nil : .missingClaude
    }
}

struct ClaudeDesktop: Sendable {
    let tokens: any MCPTokenStore
    let updateHelper: @Sendable (String?) throws -> Void
    let prepare: @MainActor @Sendable () async throws -> (@MainActor @Sendable () async throws -> Void)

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
    static func availability(state: URL) async -> DesktopAvailability.Block? {
        let installed = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") != nil
        return await Task.detached {
            let app = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
            let helper = app.appendingPathComponent("Contents/Helpers/neonink")
            let team = signingTeam()
            #if DEBUG
                let testBuild = true
            #else
                let testBuild = Bundle.main.bundleIdentifier != "app.neonink.NeonInk" || app.pathExtension != "app"
            #endif
            return DesktopAvailability(
                app: app, userApplications: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
                defaultProfile: state.standardizedFileURL == PersistenceStore().fileURL.standardizedFileURL,
                testBuild: testBuild, signed: team != nil,
                hasHelper: FileManager.default.isExecutableFile(atPath: helper.path),
                verifiedHelper: team.flatMap { helperRequirement(team: $0) }.map { verifiedHelper(helper, requirement: $0) } ?? false, hasClaude: installed
            ).block
        }.value
    }

    static func live(state: URL) -> Self {
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let helper = app.appendingPathComponent("Contents/Helpers/neonink")
        return Self(tokens: KeychainMCPTokenStore(stateURL: state, purpose: .desktopServer), updateHelper: { secret in
            guard let team = signingTeam(), let requirement = helperRequirement(team: team),
                  verifiedHelper(helper, requirement: requirement) else { throw DesktopAvailability.Block.invalidHelper }
            try runHelper(helper, secret: secret, requirement: requirement)
        }, prepare: {
            if let block = await availability(state: state) { throw block }
            guard let claude = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") else {
                throw DesktopAvailability.Block.missingClaude
            }
            guard let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
                  let iconURL = Bundle.main.url(forResource: "Neon", withExtension: "icns"),
                  let icon = pngIcon(iconURL)
            else { throw SetupError.archive }
            let package = try await Task.detached {
                guard let team = signingTeam(), let requirement = helperRequirement(team: team) else { throw DesktopAvailability.Block.unsigned }
                return try archive(helper: helper, version: version, icon: icon) { verifiedHelper($0, requirement: requirement) }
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
        })
    }

    @MainActor
    static func pngIcon(_ iconURL: URL) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 512
        ]
        guard let source = CGImageSourceCreateWithURL(iconURL as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    private static func signingTeam() -> String? {
        var own: SecCode?
        var app: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &own) == errSecSuccess, let own,
              SecCodeCopyStaticCode(own, [], &app) == errSecSuccess, let app,
              SecStaticCodeCheckValidity(app, SecCSFlags(rawValue: kSecCSDoNotValidateResources), nil) == errSecSuccess,
              SecCodeCopySigningInformation(app, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
              !team.isEmpty, team.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return team
    }

    /// Shipped helpers use this identifier. Keychain ties a saved CLI token to the helper's
    /// signature, so a new identifier could prompt existing users for access.
    static let helperIdentifier = "neonink"
    private static let strict = SecCSFlags(rawValue: kSecCSStrictValidate)

    private static func helperRequirement(team: String) -> SecRequirement? {
        var requirement: SecRequirement?
        let expression = "anchor apple generic and identifier \"\(helperIdentifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    private static func verifiedHelper(_ helper: URL, requirement: SecRequirement) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(helper as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, strict, requirement) == errSecSuccess
    }

    /// Bind the dynamic check to the kernel's process incarnation, including
    /// the PID version. Never fall back to validating the path or PID alone.
    static func verifiedChild(_ process: Process, requirement: SecRequirement) -> Bool {
        var port = mach_port_name_t()
        guard task_name_for_pid(mach_task_self_, process.processIdentifier, &port) == KERN_SUCCESS else { return false }
        defer { mach_port_deallocate(mach_task_self_, port) }
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &token) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(port, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, process.isRunning else { return false }
        let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { Data($0) }]
        var child: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &child) == errSecSuccess,
              let child else { return false }
        return SecCodeCheckValidity(child, strict, requirement) == errSecSuccess && process.isRunning
    }

    static func runHelper(_ helper: URL, secret: String?, requirement: SecRequirement, environment: [String: String] = [:]) throws {
        let process = Process()
        process.executableURL = helper
        process.arguments = [secret == nil ? "desktop-forget" : "desktop-pair"]
        process.environment = environment
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        try completePairing(process, writer: input.fileHandleForWriting, secret: secret, requirement: requirement)
    }

    static func completePairing(_ process: Process, writer: FileHandle, secret: String?, requirement: SecRequirement) throws {
        do {
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw SetupError.keychain }
            if let secret {
                guard verifiedChild(process, requirement: requirement) else { throw DesktopAvailability.Block.invalidHelper }
                try writer.write(contentsOf: Data(secret.utf8))
            }
            try writer.close()
        } catch {
            try? writer.close()
            // An unverified child may ignore SIGTERM. It has nothing to save.
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            throw error
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw SetupError.keychain }
    }

    /// The extension carries its own signed copy of the helper, the layout MCPB documents for binaries.
    /// `verify` checks that copy, so nothing can change between the check and the archive.
    static func archive(helper: URL, version: String, icon: Data, verify: (URL) -> Bool) throws -> URL {
        let entry = "server/neonink"
        let manifest: [String: Any] = [
            "manifest_version": "0.3", "name": "neonink", "display_name": "Neon Ink",
            "version": version, "description": "Read and revise notes in libraries you share in Neon Ink.",
            "author": ["name": "Neon Ink", "url": "https://neonink.app/"],
            "compatibility": ["platforms": ["darwin"]], "icon": "icon.png", "tools_generated": true,
            "server": ["type": "binary", "entry_point": entry,
                       "mcp_config": ["command": "${__dirname}/" + entry, "args": ["desktop-stdio"]]] as [String: Any]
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
            guard verify(copy) else { throw DesktopAvailability.Block.invalidHelper }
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
            if error is DesktopAvailability.Block { throw error }
            throw SetupError.archive
        }
    }
}
