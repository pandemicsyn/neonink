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

    #if DEBUG
        /// Tests stay out of Keychain unless a disposable account opts in.
        package static var usesQAKeychain: Bool {
            ProcessInfo.processInfo.environment["NEONINK_DESKTOP_QA_KEYCHAIN"] == "1"
        }

        /// Keeps a synthetic secret beside temporary test state, so separate helper launches can share it.
        private struct QAFileBackend: MCPKeychainBackend {
            private let file: URL

            init(state: URL) { file = state.deletingLastPathComponent().appendingPathComponent("desktop-qa-secret") }

            func copyMatching(service: String, account: String) -> (status: OSStatus, data: Data?) {
                guard FileManager.default.fileExists(atPath: file.path) else { return (errSecItemNotFound, nil) }
                guard let data = try? Data(contentsOf: file) else { return (errSecIO, nil) }
                return (errSecSuccess, data)
            }

            func add(service: String, account: String, label: String, data: Data) -> OSStatus {
                let created = FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
                return created ? errSecSuccess : errSecIO
            }

            func update(service: String, account: String, label: String, data: Data) -> OSStatus {
                guard FileManager.default.fileExists(atPath: file.path) else { return errSecItemNotFound }
                return add(service: service, account: account, label: label, data: data)
            }

            func delete(service: String, account: String) -> OSStatus {
                guard FileManager.default.fileExists(atPath: file.path) else { return errSecItemNotFound }
                return (try? FileManager.default.removeItem(at: file)) == nil ? errSecIO : errSecSuccess
            }
        }
    #endif

    private static func helperStore() throws -> KeychainMCPTokenStore {
        #if DEBUG
            if let file = ProcessInfo.processInfo.environment["NEONINK_DESKTOP_QA_STATE"] {
                guard file.hasPrefix("/"), file.hasSuffix("/state.json") else { throw MCPTokenStoreError.invalidStateURL }
                return KeychainMCPTokenStore(stateURL: URL(fileURLWithPath: file), service: "app.neonink.test.desktop-helper",
                                             backend: usesQAKeychain ? SecurityKeychainBackend() : QAFileBackend(state: URL(fileURLWithPath: file)))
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
