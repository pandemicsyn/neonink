import Foundation
import ImageIO
import Security

struct AgentSetupAvailability {
    enum Block: LocalizedError {
        case location, testBuild, unsigned, missingHelper, invalidHelper, missingClaude

        var errorDescription: String? {
            switch self {
            case .location: "Neon Ink needs a permanent location. Move it to Applications and open it there."
            case .testBuild: "This copy is missing the helper that connects your apps. Open the installed Mac app and try again."
            case .unsigned: "Neon Ink couldn’t verify its signature. Install a signed copy from neonink.app."
            case .missingHelper: "The Neon Ink helper is missing. Reinstall Neon Ink from neonink.app."
            case .invalidHelper: "Neon Ink couldn’t verify the helper’s signature. Reinstall Neon Ink from neonink.app."
            case .missingClaude: "Claude Desktop wasn’t found. Install it, then return to Settings."
            }
        }
    }

    let app: URL
    let userApplications: URL
    enum Build {
        case installed, unpackaged
        #if DEBUG
            case development
        #endif
    }

    let build: Build
    let signed: Bool
    let hasHelper: Bool
    let verifiedHelper: Bool
    let hasClaude: Bool

    var claudeBlock: Block? { helperBlock ?? (hasClaude ? nil : .missingClaude) }

    var helperBlock: Block? {
        let resolved = app.resolvingSymlinksInPath().standardizedFileURL
        let path = resolved.path
        guard !path.hasPrefix("/Volumes/"), !resolved.pathComponents.contains("AppTranslocation"),
              !path.contains("${") else { return .location }
        switch build {
        case .installed:
            guard path.hasPrefix("/Applications/") || path.hasPrefix(userApplications.resolvingSymlinksInPath().standardizedFileURL.path + "/"),
                  !resolved.pathComponents.contains(".build") else { return .location }
        case .unpackaged: return .testBuild
        #if DEBUG
            case .development: break
        #endif
        }
        guard signed else { return .unsigned }
        guard hasHelper else { return .missingHelper }
        guard verifiedHelper else { return .invalidHelper }
        return nil
    }
}

/// The host apps show the introduction beside the icon and the full story below it.
struct AgentPluginCopy {
    static let codex = Self(assistant: "Codex")
    static let claude = Self(assistant: "Claude")

    let introduction: String
    let description: String

    private init(assistant: String) {
        introduction = "Work with \(assistant) on the notes and drafts you keep on your Mac."
        description = """
        Ask \(assistant) to find an idea you jotted down months ago, pull together notes on a topic or help you finish a draft. \
        You choose which libraries to share in Neon Ink and where \(assistant) can make changes.

        Say you’re planning a weekend away. You’ve saved a few walks in one note and places to eat in another. \
        Ask \(assistant) to put them together in a plan and send it to your Neon Ink Inbox.

        If Saturday looks a little full, leave a shared comment on the afternoon walk asking, “Could we do this on Sunday instead?” \
        \(assistant) can reply right there and update the plan. \
        When you come back, you can see what changed without searching through old chats.
        """
    }
}

/// The same per-port login as "neonink auth login". Only the verified helper
/// gets the secret, through its stdin. It owns the Keychain entry it will read.
struct AgentHelper: Sendable {
    static let signInExplanation = "Neon Ink saves this sign-in in Keychain so you can reconnect. Any app that runs its helper can use your shared libraries."

    enum Failure: LocalizedError {
        case changed, credentials, timedOut

        var errorDescription: String? {
            switch self {
            case .changed: "The server changed during setup. Check that it’s running and try again."
            case .credentials: "Neon Ink couldn’t save the sign-in. Unlock your login keychain and try again."
            case .timedOut: "The helper didn’t respond. Check for a Keychain request and try again."
            }
        }
    }

    let prepare: @Sendable (_ port: Int, _ forCodex: Bool) throws -> URL?
    let signIn: @Sendable (_ port: Int, _ token: String) throws -> Void

    static func live() -> Self {
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let helper = app.appendingPathComponent("Contents/Helpers/neonink")
        return Self(prepare: { port, forCodex in
            if let block = helperAvailability().helperBlock { throw block }
            guard forCodex else { return nil }
            guard let requirement = bundledHelperRequirement() else {
                throw AgentSetupAvailability.Block.unsigned
            }
            let icon = Bundle.main.url(forResource: "Neon", withExtension: "icns").flatMap { pngIcon($0) }
            let version = Bundle.main.infoDictionary?["NeonInkVersion"] as? String ?? "1.0.0"
            do {
                return try CodexPlugin(helper: helper, port: port).prepare(
                    in: CodexPlugin.root, version: version, icon: icon
                ) { verifiedHelper($0, requirement: requirement) }
            } catch let block as AgentSetupAvailability.Block {
                throw block
            } catch {
                throw CodexPlugin.Failure.prepare
            }
        }, signIn: { port, token in
            guard let requirement = bundledHelperRequirement(),
                  verifiedHelper(helper, requirement: requirement) else {
                throw AgentSetupAvailability.Block.invalidHelper
            }
            try runVerifiedHelper(
                helper, arguments: ["auth", "login"], secret: token, requirement: requirement,
                environment: ["NEON_INK_MCP_PORT": String(port)]
            )
        })
    }
}

/// Both client packages launch the same signed helper. Validate the installed
/// binary, the copy in the package and the process that receives credentials.
extension AgentHelper {
    #if DEBUG
        static var isDemo: Bool {
            Bundle.main.bundleIdentifier?.hasPrefix("app.neonink.dev.aurora.") == true
        }
    #endif

    /// Installed builds trust only their own signing team. A packaged debug app
    /// pins the exact signed helper it bundled, including copies run by clients.
    static func bundledHelperRequirement() -> SecRequirement? {
        #if DEBUG
            guard isDemo,
                  let hash = Bundle.main.object(forInfoDictionaryKey: "NeonInkHelperCDHash") as? String
            else { return nil }
            return developmentRequirement(hash: hash)
        #else
            return signingTeam().flatMap { helperRequirement(team: $0) }
        #endif
    }

    #if DEBUG
        static func developmentRequirement(hash: String) -> SecRequirement? {
            guard hash.utf8.count == 40, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            var requirement: SecRequirement?
            let expression = #"identifier "neonink" and cdhash H"\#(hash)""#
            guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess else { return nil }
            return requirement
        }
    #endif

    static func helperAvailability(hasClaude: Bool = false) -> AgentSetupAvailability {
        let app = Bundle.main.bundleURL.resolvingSymlinksInPath().standardizedFileURL
        let helper = app.appendingPathComponent("Contents/Helpers/neonink")
        let requirement = bundledHelperRequirement()
        let build: AgentSetupAvailability.Build
        #if DEBUG
            build = requirement == nil ? .unpackaged : .development
        #else
            build = Bundle.main.bundleIdentifier == "app.neonink.NeonInk" && app.pathExtension == "app" ? .installed : .unpackaged
        #endif
        return AgentSetupAvailability(
            app: app, userApplications: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
            build: build, signed: requirement != nil,
            hasHelper: FileManager.default.isExecutableFile(atPath: helper.path),
            verifiedHelper: requirement.map { verifiedHelper(helper, requirement: $0) } ?? false, hasClaude: hasClaude
        )
    }

    static func pngIcon(_ iconURL: URL) -> Data? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 512
        ]
        guard let source = CGImageSourceCreateWithURL(iconURL as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let png = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(png, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? png as Data : nil
    }

    static func signingTeam() -> String? {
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

    static func helperRequirement(team: String) -> SecRequirement? {
        var requirement: SecRequirement?
        let expression = "anchor apple generic and identifier \"\(helperIdentifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess else { return nil }
        return requirement
    }

    static func verifiedHelper(_ helper: URL, requirement: SecRequirement) -> Bool {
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

    static func runVerifiedHelper(_ helper: URL, arguments: [String], secret: String?, requirement: SecRequirement,
                                  environment: [String: String]) throws {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = helper
        process.arguments = arguments
        process.environment = environment
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        try deliverCredential(process, writer: input.fileHandleForWriting, secret: secret, requirement: requirement)
    }

    static func deliverCredential(_ process: Process, writer: FileHandle, secret: String?, requirement: SecRequirement,
                                  timeout: Duration = .seconds(60)) throws {
        do {
            guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw Failure.credentials }
            if let secret {
                guard verifiedChild(process, requirement: requirement) else { throw AgentSetupAvailability.Block.invalidHelper }
                try Task.checkCancellation()
                try writer.write(contentsOf: Data(secret.utf8))
            }
            try writer.close()
            // Keychain may be waiting for an unanswered prompt. Stay responsive to
            // cancellation on this worker even when the helper can't exit on its own.
            let deadline = ContinuousClock.now + timeout
            while process.isRunning {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw Failure.timedOut }
                Thread.sleep(forTimeInterval: 0.05)
            }
        } catch {
            try? writer.close()
            // This also covers unverified children that ignore SIGTERM.
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            throw error
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure.credentials }
    }
}
