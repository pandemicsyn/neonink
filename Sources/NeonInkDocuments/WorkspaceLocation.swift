import Foundation

/// Shared by the Mac app and the standalone helper. A new workspace also gets a
/// separate credential account, server preferences and local endpoint.
package enum WorkspaceLocation {
    package static let version = 3
    package static let relativePath = "NeonInk/Workspace-v\(version)"

    package static func stateURL(in applicationSupport: URL = .applicationSupportDirectory) -> URL {
        applicationSupport.appendingPathComponent(relativePath, isDirectory: true)
            .appendingPathComponent("state.json", isDirectory: false)
    }
}
