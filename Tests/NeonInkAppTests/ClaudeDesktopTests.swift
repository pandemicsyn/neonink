import AppKit
@testable import NeonInk
import Security
import Synchronization
import XCTest

final class ClaudeDesktopTests: XCTestCase {
    func testAvailabilityAndRecoveryPrecedence() throws {
        func reason(_ path: String = "/Applications/Neon Ink.app", profile: Bool = true, test: Bool = false,
                    signed: Bool = true, helper: Bool = true, verified: Bool = true, claude: Bool = true) -> DesktopAvailability.Block? {
            DesktopAvailability(app: URL(fileURLWithPath: path),
                                userApplications: URL(fileURLWithPath: "/Users/test/Applications"),
                                defaultProfile: profile, testBuild: test, signed: signed,
                                hasHelper: helper, verifiedHelper: verified, hasClaude: claude).block
        }
        XCTAssertNil(reason())
        XCTAssertNil(reason("/Users/test/Applications/Neon Ink.app"))
        XCTAssertEqual(reason("/Volumes/Disk/Neon Ink.app", profile: false, test: true), .profile)
        for path in ["/Volumes/Disk/Neon Ink.app", "/private/AppTranslocation/Neon Ink.app", "/tmp/.build/debug/NeonInk",
                     "/Applications/.build/Neon Ink.app", "/Applications/AppTranslocation/Neon Ink.app", "/Applications-old/Neon Ink.app"] {
            XCTAssertEqual(reason(path, signed: false, helper: false, claude: false), .location)
        }
        XCTAssertEqual(reason(test: true, signed: false), .testBuild)
        XCTAssertEqual(reason(signed: false, helper: false, verified: false), .unsigned)
        XCTAssertEqual(reason(helper: false, verified: false, claude: false), .missingHelper)
        XCTAssertEqual(reason(verified: false, claude: false), .invalidHelper)
        XCTAssertEqual(reason(claude: false), .missingClaude)
        let blocks: [DesktopAvailability.Block] = [.profile, .location, .testBuild, .unsigned, .missingHelper, .invalidHelper, .missingClaude]
        let messages = try blocks.map { try XCTUnwrap($0.errorDescription) }
        XCTAssertEqual(Set(messages).count, blocks.count)
        // Match the action itself. A period in neonink.app isn’t a second sentence.
        let recoveries = ["Open Neon Ink with your usual profile", "Move it to Applications", "Install the Mac app",
                          "Install a signed copy", "Reinstall Neon Ink", "Reinstall Neon Ink", "Install it, then return to Settings"]
        for (message, recovery) in zip(messages, recoveries) { XCTAssertTrue(message.contains(recovery), message) }
        XCTAssertEqual(messages.count, recoveries.count)
    }

    @MainActor
    func testArchiveIsSelfContained() throws {
        let helper = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let binary = Data("synthetic helper".utf8)
        try binary.write(to: helper)
        defer { try? FileManager.default.removeItem(at: helper) }
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let icon = try XCTUnwrap(ClaudeDesktop.pngIcon(root.appendingPathComponent("Sources/NeonInk/AppIcons/Neon.icns")))
        XCTAssertTrue(icon.starts(with: [137, 80, 78, 71]))
        XCTAssertEqual(NSBitmapImageRep(data: icon)?.pixelsWide, 512)
        XCTAssertEqual(NSBitmapImageRep(data: icon)?.pixelsHigh, 512)
        var checked: URL?
        XCTAssertThrowsError(try ClaudeDesktop.archive(helper: helper, version: "1.2.3", icon: icon) { checked = $0; return false }) {
            XCTAssertEqual($0 as? DesktopAvailability.Block, .invalidHelper)
        }
        XCTAssertNotEqual(checked, helper, "Check the copy that goes into the extension.")
        XCTAssertFalse(try FileManager.default.fileExists(atPath: XCTUnwrap(checked).path))
        let package = try ClaudeDesktop.archive(helper: helper, version: "1.2.3", icon: icon) { _ in true }
        defer { try? FileManager.default.removeItem(at: package.deletingLastPathComponent()) }
        XCTAssertEqual(package.pathExtension, "mcpb")
        if let destination = ProcessInfo.processInfo.environment["NEONINK_QA_ARCHIVE"] {
            try FileManager.default.copyItem(at: package, to: URL(fileURLWithPath: destination))
        }
        func unzip(_ arguments: [String]) throws -> Data {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
            process.arguments = [arguments[0], package.path] + arguments.dropFirst()
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            return data
        }
        let entries = try String(decoding: unzip(["-Z1"]), as: UTF8.self).split(separator: "\n")
        XCTAssertEqual(entries, ["manifest.json", "icon.png", "server/neonink"])
        XCTAssertEqual(try unzip(["-p", "icon.png"]), icon)
        XCTAssertEqual(try unzip(["-p", "server/neonink"]), binary)
        let listing = try String(decoding: unzip(["-Z", "server/neonink"]), as: UTF8.self)
        XCTAssertTrue(listing.hasPrefix("-rwxr-xr-x"), listing)
        let data = try unzip(["-p", "manifest.json"])
        typealias Object = [String: Any]
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        XCTAssertEqual(Set(manifest.keys), ["manifest_version", "name", "display_name", "version", "description", "author", "compatibility", "icon", "tools_generated", "server"])
        XCTAssertEqual(manifest["name"] as? String, "neonink")
        XCTAssertEqual(manifest["display_name"] as? String, "Neon Ink")
        XCTAssertEqual(manifest["author"] as? [String: String], ["name": "Neon Ink", "url": "https://neonink.app/"])
        XCTAssertEqual(manifest["description"] as? String, "Read and revise notes in libraries you share in Neon Ink.")
        XCTAssertEqual(manifest["manifest_version"] as? String, "0.3")
        XCTAssertEqual(manifest["version"] as? String, "1.2.3")
        XCTAssertEqual(manifest["icon"] as? String, "icon.png")
        XCTAssertEqual(manifest["tools_generated"] as? Bool, true)
        XCTAssertEqual(manifest["compatibility"] as? [String: [String]], ["platforms": ["darwin"]])
        let server = try XCTUnwrap(manifest["server"] as? Object)
        XCTAssertEqual(Set(server.keys), ["type", "entry_point", "mcp_config"])
        XCTAssertEqual(server["type"] as? String, "binary")
        XCTAssertEqual(server["entry_point"] as? String, "server/neonink")
        let launch = try XCTUnwrap(server["mcp_config"] as? Object)
        XCTAssertEqual(Set(launch.keys), ["command", "args"])
        XCTAssertEqual(launch["command"] as? String, "${__dirname}/server/neonink")
        XCTAssertEqual(launch["args"] as? [String], ["desktop-stdio"])
        for forbidden in ["Bearer", "TOKEN", "token", "Keychain", "Authorization", "127.0.0.1", "npx"] {
            XCTAssertFalse(data.contains(Data(forbidden.utf8)))
        }
    }

    func testSymlinkInsideInstalledDirectoryCannotPointAtBuildFolder() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let applications = root.appendingPathComponent("Applications")
        let target = root.appendingPathComponent("build/Neon Ink.app")
        let link = applications.appendingPathComponent("Neon Ink.app")
        try files.createDirectory(at: applications, withIntermediateDirectories: true)
        try files.createDirectory(at: target, withIntermediateDirectories: true)
        try files.createSymbolicLink(at: link, withDestinationURL: target)
        let status = DesktopAvailability(app: link, userApplications: applications, defaultProfile: true, testBuild: false, signed: true, hasHelper: true, verifiedHelper: true, hasClaude: true)
        XCTAssertEqual(status.block, .location)
    }

    private func requirement(_ expression: String) throws -> SecRequirement {
        var result: SecRequirement?
        XCTAssertEqual(SecRequirementCreateWithString(expression as CFString, [], &result), errSecSuccess)
        return try XCTUnwrap(result)
    }

    func testClosedPairingPipeClosesWriterAndReapsChild() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/cat")
        let stdin = Pipe()
        child.standardInput = stdin
        child.standardOutput = FileHandle.nullDevice
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let pipe = Pipe()
        try pipe.fileHandleForReading.close()
        let writerFD = pipe.fileHandleForWriting.fileDescriptor
        let apple = try requirement("anchor apple")
        XCTAssertTrue(ClaudeDesktop.verifiedChild(child, requirement: apple))
        XCTAssertFalse(ClaudeDesktop.verifiedChild(child, requirement: try requirement("identifier \"neonink\"")))
        XCTAssertThrowsError(try ClaudeDesktop.completePairing(child, writer: pipe.fileHandleForWriting, secret: "test", requirement: apple)) {
            XCTAssertFalse($0 is DesktopAvailability.Block)
        }
        XCTAssertFalse(child.isRunning)
        let descriptorState = fcntl(writerFD, F_GETFD)
        let descriptorError = errno
        XCTAssertEqual(descriptorState, -1)
        XCTAssertEqual(descriptorError, EBADF)
    }

    func testUnverifiedChildThatIgnoresTerminationNeverReceivesTheSecret() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "trap '' TERM; echo ready; while :; do sleep 1; done"]
        let input = Pipe(), output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        try child.run()
        defer { if child.isRunning { kill(child.processIdentifier, SIGKILL) } }
        XCTAssertEqual(output.fileHandleForReading.availableData, Data("ready\n".utf8))
        // Keep the read end here. Reading the child’s copy could miss a secret it never got to save.
        let secret = Pipe()
        XCTAssertThrowsError(try ClaudeDesktop.completePairing(
            child, writer: secret.fileHandleForWriting, secret: "test", requirement: requirement("identifier \"neonink\"")
        )) { XCTAssertEqual($0 as? DesktopAvailability.Block, .invalidHelper) }
        XCTAssertFalse(child.isRunning)
        XCTAssertEqual(child.terminationReason, .uncaughtSignal)
        // Zero means the pipe is empty and closed. Without O_NONBLOCK, an open writer would hang the test.
        let reader = secret.fileHandleForReading.fileDescriptor
        XCTAssertEqual(fcntl(reader, F_SETFL, O_NONBLOCK), 0)
        var byte: UInt8 = 0
        XCTAssertEqual(read(reader, &byte, 1), 0)
    }

    func testClosedStdoutExitsWithoutWaitingForStdin() throws {
        let helper = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("NeonInkCLI")
        let child = Process()
        child.executableURL = helper
        child.arguments = ["desktop-stdio"]
        let input = Pipe(), output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        let done = expectation(description: "Closed stdout ends the bridge")
        child.terminationHandler = { _ in done.fulfill() }
        // First prove the bridge runs. A write can fill the pipe of a helper that already exited.
        let replied = expectation(description: "The bridge answers a ping")
        let reply = Mutex(Data())
        output.fileHandleForReading.readabilityHandler = { handle in
            let bytes = handle.availableData
            let finished = reply.withLock { data in
                data.append(bytes)
                return data.last == 10
            }
            if finished || bytes.isEmpty {
                handle.readabilityHandler = nil
                replied.fulfill()
            }
        }
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        func ping(_ id: Int) throws {
            try input.fileHandleForWriting.write(contentsOf: Data("{\"jsonrpc\":\"2.0\",\"method\":\"ping\",\"id\":\(id)}\n".utf8))
        }
        try ping(1)
        wait(for: [replied], timeout: 5)
        output.fileHandleForReading.readabilityHandler = nil
        let answer = try XCTUnwrap(JSONSerialization.jsonObject(with: reply.withLock { $0 }) as? [String: Any])
        XCTAssertEqual(answer["id"] as? Int, 1)
        XCTAssertNotNil(answer["result"])
        XCTAssertTrue(child.isRunning)

        try output.fileHandleForReading.close()
        try ping(2)
        wait(for: [done], timeout: 5)
        guard !child.isRunning else { return }
        XCTAssertEqual(child.terminationReason, .exit)
        XCTAssertEqual(child.terminationStatus, 0)
    }
}
