import AppKit
@testable import NeonInk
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
        XCTAssertTrue(messages.allSatisfy { $0.split(separator: ".").count >= 2 })
    }

    @MainActor
    func testBinaryArchiveContainsOnlyIconAndManifest() throws {
        let helper = URL(fileURLWithPath: "/Applications/Neon Ink.app/Contents/Helpers/neonink")
        let secret = LoopbackMCPClient.makeBearerToken()
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let icon = try XCTUnwrap(ClaudeDesktop.pngIcon(root.appendingPathComponent("Sources/NeonInk/AppIcons/Neon.icns")))
        XCTAssertTrue(icon.starts(with: [137, 80, 78, 71]))
        XCTAssertEqual(NSBitmapImageRep(data: icon)?.pixelsWide, 512)
        XCTAssertEqual(NSBitmapImageRep(data: icon)?.pixelsHigh, 512)
        let package = try ClaudeDesktop.archive(helper: helper, version: "1.2.3", icon: icon)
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
            XCTAssertFalse(data.contains(Data(secret.utf8)))
            return data
        }
        let entries = try String(decoding: unzip(["-Z1"]), as: UTF8.self).split(separator: "\n")
        XCTAssertEqual(entries, ["manifest.json", "icon.png"])
        XCTAssertEqual(try unzip(["-p", "icon.png"]), icon)
        let data = try unzip(["-p", "manifest.json"])
        typealias Object = [String: Any]
        let manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? Object)
        XCTAssertEqual(Set(manifest.keys), ["manifest_version", "name", "display_name", "version", "description", "author", "compatibility", "icon", "tools_generated", "server"])
        XCTAssertEqual(manifest["manifest_version"] as? String, "0.3")
        XCTAssertEqual(manifest["version"] as? String, "1.2.3")
        XCTAssertEqual(manifest["icon"] as? String, "icon.png")
        XCTAssertEqual(manifest["tools_generated"] as? Bool, true)
        XCTAssertEqual(manifest["compatibility"] as? [String: [String]], ["platforms": ["darwin"]])
        let server = try XCTUnwrap(manifest["server"] as? Object)
        XCTAssertEqual(server["type"] as? String, "binary")
        XCTAssertEqual(server["entry_point"] as? String, helper.path)
        let launch = try XCTUnwrap(server["mcp_config"] as? Object)
        XCTAssertEqual(Set(launch.keys), ["command", "args"])
        XCTAssertEqual(launch["command"] as? String, helper.path)
        XCTAssertEqual(launch["args"] as? [String], ["desktop-stdio"])
        for forbidden in ["Bearer", "TOKEN", "token", "Keychain", "Authorization", "127.0.0.1", "npx"] {
            XCTAssertFalse(data.contains(Data(forbidden.utf8)))
        }
    }
}
