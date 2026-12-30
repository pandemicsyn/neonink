import Foundation
import NeonInkCore
import NeonInkKit
import Security

/// Keeps one API key per workspace on this Mac. It never syncs.
actor APIKeychain: ExaKeyStore, SetupKeyStore {
    struct Failure: Error {
        let status: OSStatus
    }

    private let service: String
    private let label: String
    private let account: String
    private var setupMarker: Data?

    init(service: String, label: String, file: URL) {
        self.service = service
        self.label = label
        account = DocumentRevisionHasher.sha256Hex(data: Data(file.standardizedFileURL.path.utf8))
    }

    private var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false
        ]
    }

    func load() throws -> String? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        lookup[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure(status: status) }
        return String(data: data, encoding: .utf8)
    }

    private func insert(_ key: String, marker: Data? = nil) throws -> Bool {
        var item = query
        item[kSecAttrLabel as String] = label
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String] = Data(key.utf8)
        if let marker { item[kSecAttrGeneric as String] = marker }
        let status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem { return false }
        guard status == errSecSuccess else { throw Failure(status: status) }
        return true
    }

    /// Setup can only insert. Rollback checks the exact value and the marker
    /// from this insertion, so a later save in Settings wins even across actors.
    func insertIfAbsent(_ key: String) throws -> Bool {
        let marker = Data(UUID().uuidString.utf8)
        guard try insert(key, marker: marker) else { return false }
        setupMarker = marker
        return true
    }

    func removeIfMatching(_ key: String) throws -> Bool {
        guard let marker = setupMarker, try load()?.utf8.elementsEqual(key.utf8) == true else { return false }
        var inserted = query
        inserted[kSecAttrGeneric as String] = marker
        let status = SecItemDelete(inserted as CFDictionary)
        if status == errSecItemNotFound { return false }
        guard status == errSecSuccess else { throw Failure(status: status) }
        setupMarker = nil
        return true
    }

    func replace(with key: String?) throws {
        guard let key else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
            return
        }
        guard try !insert(key) else { return }
        let replacement: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            kSecAttrGeneric as String: Data()
        ]
        let status = SecItemUpdate(query as CFDictionary, replacement as CFDictionary)
        guard status == errSecSuccess else { throw Failure(status: status) }
        setupMarker = nil
    }
}
