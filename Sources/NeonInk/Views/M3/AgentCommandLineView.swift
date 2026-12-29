import AppKit
import NeonInkMCP
import SwiftUI

struct AgentCommandLineView: View {
    let store: AppStore
    @State private var installFeedback: String?
    @State private var signInFeedback: String?
    @State private var signIn: Task<Void, Never>?
    private var server: AgentServerModel { store.agentServer }

    var body: some View {
        AgentSheet(title: "Command Line", footer: AgentSheetClose(title: signIn == nil ? "Done" : "Cancel") {
            signIn?.cancel()
        }) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Use Neon Ink from Terminal").font(.headline)
                Text("This adds a link to the bundled command in ~/.local/bin. Make sure that folder is in your PATH.")
                    .foregroundStyle(.secondary)
                Button("Install neonink") {
                    installFeedback = CLIInstallation.install(app: Bundle.main.bundleURL, home: FileManager.default.homeDirectoryForCurrentUser)
                }
                if let installFeedback { Text(installFeedback) }
                Divider()
                if let error = store.mcpAccessStoreErrorMessage {
                    Text(error).foregroundStyle(.orange)
                } else if let requirement = server.setupRequirement {
                    Text(server.errorMessage ?? requirement)
                    AgentStartButton(server: server)
                } else {
                    Text("Sign in on this Mac").font(.headline)
                    AgentAccessSummary(store: store)
                    Text(AgentHelper.signInExplanation).foregroundStyle(.secondary)
                    Button("Save Sign-In") {
                        let port = server.port
                        signInFeedback = nil
                        signIn = Task {
                            defer { signIn = nil }
                            do {
                                _ = try await server.signInHelper(port: port, forCodex: false)
                                guard !Task.isCancelled, server.port == port, server.isServing else { return }
                                signInFeedback = "Signed in. Run neonink auth logout to remove this sign-in."
                            } catch {
                                if !Task.isCancelled { signInFeedback = error.localizedDescription }
                            }
                        }
                    }
                    .disabled(signIn != nil)
                    if signIn != nil { ProgressView().controlSize(.small).accessibilityLabel("Signing in") }
                    if let signInFeedback { Text(signInFeedback) }
                    AgentCommandText(command: (server.port == MCPServerConfiguration.defaultPort ? "" : "export NEON_INK_MCP_PORT=\(server.port)\n") + "neonink doctor\nneonink skill")
                }
            }
        }
        .onChange(of: server.port) { _, _ in signInFeedback = nil }
        .onChange(of: server.isServing) { _, _ in signInFeedback = nil }
        .onDisappear { signIn?.cancel() }
    }
}

enum CLIInstallation {
    /// The bundled helper, or nil when it’s missing or the app’s path won’t last.
    /// Disk images and translocated copies are read-only and disappear.
    static func helper(app: URL) -> URL? {
        let helper = app.appendingPathComponent("Contents/Helpers/neonink")
        let readOnly = try? app.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly
        guard readOnly != true, !app.pathComponents.contains("AppTranslocation"),
              FileManager.default.isExecutableFile(atPath: helper.path) else { return nil }
        return helper
    }

    static func install(app: URL, home: URL) -> String {
        let files = FileManager.default
        let helper = app.appendingPathComponent("Contents/Helpers/neonink")
        let directory = home.appendingPathComponent(".local/bin")
        let link = directory.appendingPathComponent("neonink")
        guard !app.path.hasPrefix("/Volumes/"), !app.pathComponents.contains("AppTranslocation"),
              files.isExecutableFile(atPath: helper.path) else {
            return "Move Neon Ink to Applications and open it there to install the command."
        }
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            if let previous = try? files.destinationOfSymbolicLink(atPath: link.path) {
                guard previous.hasSuffix("/Neon Ink.app/Contents/Helpers/neonink")
                    || previous.hasSuffix("/Neon Ink Dev.app/Contents/Helpers/neonink") || previous == helper.path else {
                    return "Another link already uses ~/.local/bin/neonink. Check its destination before installing."
                }
                if previous != helper.path {
                    let temporary = directory.appendingPathComponent(UUID().uuidString)
                    try files.createSymbolicLink(at: temporary, withDestinationURL: helper)
                    defer { try? files.removeItem(at: temporary) }
                    guard rename(temporary.path, link.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
                }
            } else {
                try files.createSymbolicLink(at: link, withDestinationURL: helper)
            }
            return "Installed at ~/.local/bin/neonink."
        } catch {
            return "Couldn’t install neonink. Check write access and whether ~/.local/bin/neonink already exists."
        }
    }
}
