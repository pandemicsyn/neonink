import CryptoKit
import Foundation

/// Public rendezvous information. A stale listener can never collect the
/// Keychain secret or a bearer usable after a restart, even on the same port.
public struct DesktopEndpoint: Codable, Sendable {
    public let port: Int
    private let nonce: UUID

    public init(port: Int) {
        self.port = port
        nonce = UUID()
    }

    public func bearer(secret: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let context = Data("neonink-desktop/\(port)/\(nonce.uuidString)".utf8)
        return KeychainMCPTokenStore.encodeBase64URL(Data(HMAC<SHA256>.authenticationCode(for: context, using: key)))
    }

    public static func location(state: URL) -> URL {
        state.deletingLastPathComponent().appendingPathComponent("desktop-endpoint.json")
    }

    /// Keep the helper independent of the persistence engine. A parity test
    /// checks this against the app’s default PersistenceStore.
    package static var defaultState: URL {
        URL.applicationSupportDirectory.appendingPathComponent("NeonInk/state.json")
    }

    private static func helperStore() throws -> KeychainMCPTokenStore {
        #if DEBUG
            if let file = ProcessInfo.processInfo.environment["NEONINK_DESKTOP_QA_STATE"] {
                guard file.hasPrefix("/"), file.hasSuffix("/state.json") else { throw MCPTokenStoreError.invalidStateURL }
                return KeychainMCPTokenStore(stateURL: URL(fileURLWithPath: file), service: "app.neonink.test.desktop-helper", backend: SecurityKeychainBackend())
            }
        #endif
        return KeychainMCPTokenStore(stateURL: defaultState, purpose: .desktopHelper)
    }

    public static func connection() throws -> (Int, String) {
        let store = try helperStore()
        return try connection(state: store.stateURL, tokens: store)
    }

    public static func connection(state: URL, tokens: any MCPTokenStore) throws -> (Int, String) {
        let endpoint = try JSONDecoder().decode(Self.self, from: Data(contentsOf: location(state: state)))
        guard (1024...65535).contains(endpoint.port),
              let secret = try tokens.load()
        else { throw MCPTokenStoreError.invalidStoredToken }
        return (endpoint.port, endpoint.bearer(secret: secret))
    }

    public static func updateHelper(_ data: Data?) throws {
        let store = try helperStore()
        if let data {
            try store.save(String(decoding: data, as: UTF8.self))
        } else {
            try store.remove()
        }
    }
}
