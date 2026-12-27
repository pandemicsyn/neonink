import Foundation
import NeonInkDocuments
import Security

/// Fail-closed bearer token persistence contract for the embedded Streamable HTTP MCP service.
public protocol MCPTokenStore: Sendable {
    /// Loads the currently stored bearer token, or returns `nil` if no token has been created yet.
    func load() throws -> String?
    /// Generates, persists, and returns a fresh cryptographically random bearer token.
    func replace() throws -> String
    /// Removes any stored bearer token. Succeeds if no token is currently stored.
    func remove() throws
}

/// Fail-closed errors raised by `KeychainMCPTokenStore`.
///
/// Error descriptions intentionally omit tokens, Keychain item contents, and filesystem paths.
public enum MCPTokenStoreError: Error, LocalizedError, Equatable, Sendable {
    case invalidStateURL
    case tokenGenerationFailed(OSStatus)
    case invalidStoredToken
    case keychainFailure(OSStatus)

    public var errorDescription: String? {
        switch self {
        case .invalidStateURL:
            return "The MCP token store requires a valid local state file path."
        case .tokenGenerationFailed(let status):
            return "Failed to generate a secure MCP bearer token (OSStatus \(status))."
        case .invalidStoredToken:
            return "The stored MCP bearer token in Keychain is malformed."
        case .keychainFailure(let status):
            return "Failed to access the Keychain for the MCP bearer token (OSStatus \(status))."
        }
    }
}

/// Injectable Keychain backend used so tests never touch the user's personal macOS Keychain.
protocol MCPKeychainBackend: Sendable {
    func copyMatching(service: String, account: String) -> (status: OSStatus, data: Data?)
    func add(service: String, account: String, label: String, data: Data) -> OSStatus
    func update(service: String, account: String, label: String, data: Data) -> OSStatus
    func delete(service: String, account: String) -> OSStatus
}

struct SecurityKeychainBackend: MCPKeychainBackend {
    static func copyMatchingQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
    }

    static func addQuery(service: String, account: String, label: String, data: Data) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrSynchronizable as String: false,
            kSecValueData as String: data
        ]
    }

    static func updateQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    static func updateAttributes(label: String, data: Data) -> [String: Any] {
        [
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecValueData as String: data
        ]
    }

    static func deleteQuery(service: String, account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    func copyMatching(service: String, account: String) -> (status: OSStatus, data: Data?) {
        let query = Self.copyMatchingQuery(service: service, account: account)
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else {
            return (status, nil)
        }
        guard let data = result as? Data else {
            return (errSecDecode, nil)
        }
        return (errSecSuccess, data)
    }

    func add(service: String, account: String, label: String, data: Data) -> OSStatus {
        let query = Self.addQuery(service: service, account: account, label: label, data: data)
        return SecItemAdd(query as CFDictionary, nil)
    }

    func update(service: String, account: String, label: String, data: Data) -> OSStatus {
        let query = Self.updateQuery(service: service, account: account)
        let attributes = Self.updateAttributes(label: label, data: data)
        return SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    }

    func delete(service: String, account: String) -> OSStatus {
        let query = Self.deleteQuery(service: service, account: account)
        return SecItemDelete(query as CFDictionary)
    }
}

/// Keychain-backed bearer token store scoped to a canonical app state path.
///
/// Stores a local-only (`ThisDeviceOnly`, non-synchronizable) generic password item in macOS
/// Keychain with no plaintext file fallback and fails closed on Keychain or RNG errors.
public struct KeychainMCPTokenStore: MCPTokenStore {
    public static let serviceName = Purpose.server.rawValue
    public static let tokenByteCount = 32
    static let minimumTokenByteCount = 32
    static let minimumEncodedTokenLength = 43
    static let maximumEncodedTokenLength = 512
    static let itemLabel = "Neon Ink MCP HTTP Token"

    private var label: String {
        switch service {
        case Purpose.desktopServer.rawValue: "Neon Ink – Claude Desktop"
        case Purpose.desktopHelper.rawValue: "Neon Ink – Claude Desktop Helper"
        case "app.neonink.test.desktop-helper": "Neon Ink – QA Desktop Helper"
        default: Self.itemLabel
        }
    }

    public let stateURL: URL
    let service: String
    let account: String

    private let isValidStateURL: Bool
    private let backend: any MCPKeychainBackend
    private let randomBytesGenerator: @Sendable (Int) -> (status: OSStatus, data: Data)

    public enum Purpose: String {
        case server = "com.neonink.mcp.http.bearer-token"
        case desktopServer = "app.neonink.NeonInk.desktop.server"
        case desktopHelper = "app.neonink.NeonInk.desktop.helper"
    }

    public init(stateURL: URL, purpose: Purpose = .server) {
        self.init(
            stateURL: stateURL,
            service: purpose.rawValue,
            backend: SecurityKeychainBackend(),
            randomBytesGenerator: Self.systemRandomBytes
        )
    }

    init(
        stateURL: URL,
        service: String = KeychainMCPTokenStore.serviceName,
        backend: any MCPKeychainBackend,
        randomBytesGenerator: @escaping @Sendable (Int) -> (status: OSStatus, data: Data) = KeychainMCPTokenStore.systemRandomBytes
    ) {
        let standardized = stateURL.standardizedFileURL
        self.stateURL = standardized
        self.service = service
        self.backend = backend
        self.randomBytesGenerator = randomBytesGenerator

        let valid = stateURL.isFileURL
            && !standardized.path.isEmpty
            && standardized.path != "/"
        self.isValidStateURL = valid

        if valid {
            let canonicalPath = Self.canonicalStatePath(for: standardized)
            self.account = Self.accountIdentifier(forCanonicalStatePath: canonicalPath)
        } else {
            self.account = ""
        }
    }

    public func load() throws -> String? {
        guard isValidStateURL else {
            throw MCPTokenStoreError.invalidStateURL
        }

        let result = backend.copyMatching(service: service, account: account)
        if result.status == errSecItemNotFound {
            return nil
        }
        guard result.status == errSecSuccess else {
            throw MCPTokenStoreError.keychainFailure(result.status)
        }
        guard let data = result.data,
              let token = String(data: data, encoding: .utf8),
              Self.isValidHeaderSafeToken(token) else {
            throw MCPTokenStoreError.invalidStoredToken
        }
        return token
    }

    public func replace() throws -> String {
        guard isValidStateURL else {
            throw MCPTokenStoreError.invalidStateURL
        }

        return try save(generateToken())
    }

    @discardableResult
    func save(_ token: String) throws -> String {
        guard isValidStateURL, Self.isValidHeaderSafeToken(token) else { throw MCPTokenStoreError.invalidStoredToken }
        let tokenData = Data(token.utf8)

        let updateStatus = backend.update(
            service: service,
            account: account,
            label: label,
            data: tokenData
        )
        if updateStatus == errSecSuccess {
            return token
        }

        if updateStatus == errSecItemNotFound {
            let addStatus = backend.add(
                service: service,
                account: account,
                label: label,
                data: tokenData
            )
            if addStatus == errSecSuccess {
                return token
            }
            if addStatus == errSecDuplicateItem {
                let retryStatus = backend.update(
                    service: service,
                    account: account,
                    label: label,
                    data: tokenData
                )
                if retryStatus == errSecSuccess {
                    return token
                }
                throw MCPTokenStoreError.keychainFailure(retryStatus)
            }
            throw MCPTokenStoreError.keychainFailure(addStatus)
        }

        throw MCPTokenStoreError.keychainFailure(updateStatus)
    }

    public func remove() throws {
        guard isValidStateURL else {
            throw MCPTokenStoreError.invalidStateURL
        }

        let status = backend.delete(service: service, account: account)
        if status == errSecSuccess || status == errSecItemNotFound {
            return
        }
        throw MCPTokenStoreError.keychainFailure(status)
    }

    // MARK: - Helpers

    private func generateToken() throws -> String {
        let (status, bytes) = randomBytesGenerator(Self.tokenByteCount)
        guard status == errSecSuccess else {
            throw MCPTokenStoreError.tokenGenerationFailed(status)
        }
        guard bytes.count >= Self.minimumTokenByteCount else {
            throw MCPTokenStoreError.tokenGenerationFailed(errSecParam)
        }
        let encoded = Self.encodeBase64URL(bytes)
        guard Self.isValidHeaderSafeToken(encoded) else {
            throw MCPTokenStoreError.tokenGenerationFailed(errSecInternalError)
        }
        return encoded
    }

    static func systemRandomBytes(count: Int) -> (status: OSStatus, data: Data) {
        guard count > 0 else {
            return (errSecParam, Data())
        }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            return (status, Data())
        }
        return (errSecSuccess, Data(bytes))
    }

    static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Validates that a token is an opaque, ASCII, HTTP-header-safe Base64URL string
    /// carrying at least 32 bytes (256 bits) of encoded material.
    package static func isValidHeaderSafeToken(_ token: String) -> Bool {
        let utf8 = token.utf8
        guard utf8.count >= minimumEncodedTokenLength,
              utf8.count <= maximumEncodedTokenLength else {
            return false
        }
        for byte in utf8 {
            let isUppercase = byte >= 0x41 && byte <= 0x5A // A-Z
            let isLowercase = byte >= 0x61 && byte <= 0x7A // a-z
            let isDigit = byte >= 0x30 && byte <= 0x39 // 0-9
            let isURLSafeSymbol = byte == 0x2D || byte == 0x5F // '-', '_'
            if !(isUppercase || isLowercase || isDigit || isURLSafeSymbol) {
                return false
            }
        }
        return true
    }

    /// Resolves symlinks on the deepest existing ancestor so the canonical state path
    /// stays identical before and after the state directory is created.
    static func canonicalStatePath(for stateURL: URL) -> String {
        let standardized = stateURL.standardizedFileURL
        var current = standardized
        var trailingComponents: [String] = []
        let fileManager = FileManager.default

        while !fileManager.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == current.path {
                break
            }
            trailingComponents.append(current.lastPathComponent)
            current = parent
        }

        var resolved = current.resolvingSymlinksInPath().standardizedFileURL
        for component in trailingComponents.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL.path
    }

    static func accountIdentifier(forCanonicalStatePath canonicalPath: String) -> String {
        let digest = DocumentRevisionHasher.sha256Hex(data: Data(canonicalPath.utf8))
        return "state-\(digest)"
    }
}
