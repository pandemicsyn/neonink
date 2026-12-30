import AppKit
import NeonInkKit

@MainActor
enum WritingAccountSetup {
    static func install(_ kind: SuggestionServiceKind) {
        let instructions: String
        switch kind {
        case .claude: instructions = "https://code.claude.com/docs/en/setup"
        case .codex: instructions = "https://developers.openai.com/codex/cli/"
        case .openRouter: return
        }
        if let url = URL(string: instructions) { NSWorkspace.shared.open(url) }
    }

    /// Only called by the Sign In action. Terminal owns the interactive session and its output.
    static func signIn(_ kind: SuggestionServiceKind, failed: @escaping @MainActor @Sendable (String) -> Void) {
        guard let tool = CommandLineTool.writingTool(kind) else { return }
        let message = loginInstructions(kind)
        guard let executable = tool.executable else { return failed(message) }
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = folder.appendingPathComponent("Sign In.command")
        do {
            try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch { return failed(message) }
        do {
            let script = loginScript(kind, executable: executable, environment: tool.environment(for: executable))
            try Data(script.utf8).write(to: file, options: .withoutOverwriting)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        } catch {
            try? files.removeItem(at: folder)
            return failed(message)
        }
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: .init()) { _, error in
            guard error != nil else { return }
            try? FileManager.default.removeItem(at: folder)
            Task { @MainActor in failed(message) }
        }
    }

    static func loginInstructions(_ kind: SuggestionServiceKind) -> String {
        let command = kind == .claude ? "claude auth login" : "codex login"
        return "We couldn’t start sign-in. Open Terminal, run \(command), then return here and choose Check again."
    }

    /// Start with the same allowlisted environment as the probe, even if the login shell sets API keys.
    static func loginScript(_ kind: SuggestionServiceKind, executable: URL, environment: [String: String]) -> String {
        func quote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        var environment = environment
        environment["TERM"] = "xterm-256color"
        let variables = environment.map { quote("\($0.key)=\($0.value)") }.sorted().joined(separator: " ")
        let arguments = kind == .claude ? "auth login" : "login"
        return """
        #!/bin/sh
        cd / || exit 1
        /bin/rm -f "$0"
        /bin/rmdir "$(/usr/bin/dirname "$0")"
        exec /usr/bin/env -i \(variables) \(quote(executable.path)) \(arguments)

        """
    }
}
