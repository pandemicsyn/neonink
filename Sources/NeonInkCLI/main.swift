import AppKit
import NeonInkLinks

let usage = "Usage: neonink open PATH [--heading TITLE]"
let arguments = Array(CommandLine.arguments.dropFirst())
if arguments == ["--help"] {
    print(usage)
    exit(0)
}

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

guard let url = NoteLink.command(arguments, cwd: URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)) else {
    fail(usage, code: 64)
}

let owner = (Bundle.main.executableURL ?? URL(filePath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
let identifier = "app.neonink.NeonInk"
guard let app = Bundle(url: owner)?.bundleIdentifier == identifier ? owner : NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else {
    fail("Open a local Neon Ink.app bundle first, or run its Contents/Helpers/neonink directly.", code: 69)
}

let delivered = await withCheckedContinuation { continuation in
    NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { application, error in
        continuation.resume(returning: application != nil && error == nil)
    }
}

if !delivered {
    fail("Couldn’t send the link to Neon Ink.", code: 1)
}
