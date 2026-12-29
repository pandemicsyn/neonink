import AppKit
import NeonInkMCP
import SwiftUI

/// One row per app. The transport and sign-in method belong to its setup sheet.
enum AgentApp: String, CaseIterable, Identifiable {
    case codex, claudeDesktop, claudeCode, cursor, grokBot, other

    var id: Self { self }

    var name: String {
        switch self {
        case .codex: "Codex"
        case .claudeDesktop: "Claude Desktop"
        case .claudeCode: "Claude Code"
        case .cursor: "Cursor"
        case .grokBot: "Grok Bot"
        case .other: "Other MCP app"
        }
    }

    var bundleID: String? {
        switch self {
        case .codex: "com.openai.codex"
        case .claudeDesktop: "com.anthropic.claudefordesktop"
        case .cursor: "com.todesktop.230313mzl4w4u92"
        case .grokBot: "com.anysphere.sand"
        case .claudeCode, .other: nil
        }
    }

    @MainActor var installedURL: URL? {
        bundleID.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    }

    var configuration: MCPClientConfiguration? {
        switch self {
        case .codex: .codexApp
        case .claudeDesktop: nil
        case .claudeCode: .claudeCode
        case .cursor: .cursor
        case .grokBot, .other: .stdio
        }
    }

    var iconURL: URL? {
        let asset = switch self {
        case .codex: "codex-color"
        case .claudeDesktop: "claude-color"
        case .claudeCode: "claudecode-color"
        case .cursor: "cursor"
        case .grokBot: "grokbot"
        case .other: "mcp"
        }
        let bundle = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main : Bundle.module
        return bundle.url(forResource: asset, withExtension: "png", subdirectory: "AgentIcons")
    }
}

struct AgentAppIcon: View {
    let app: AgentApp
    @State private var installedIcon: NSImage?
    private static let marks = AgentApp.allCases.reduce(into: [AgentApp: NSImage]()) { marks, app in
        if let url = app.iconURL { marks[app] = NSImage(contentsOf: url) }
    }

    var body: some View {
        Group {
            if let installedIcon {
                Image(nsImage: installedIcon).resizable().scaledToFit()
            } else if let icon = Self.marks[app] {
                Image(nsImage: icon)
                    .renderingMode(app == .cursor || app == .grokBot || app == .other ? .template : .original)
                    .resizable().scaledToFit().padding(3)
            } else {
                Image(systemName: "app").foregroundStyle(.secondary)
            }
        }
        .frame(width: 26, height: 26)
        .accessibilityHidden(true)
        .task(id: app) {
            // A CLI-only installation has no app icon. Keep the Codex mark when
            // the URL handler is the combined ChatGPT app.
            if let url = app.installedURL, app != .codex || url.lastPathComponent == "Codex.app" {
                installedIcon = NSWorkspace.shared.icon(forFile: url.path)
            }
        }
    }
}
