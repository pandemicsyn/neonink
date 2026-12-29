import Foundation
import NeonInkCore
import NeonInkKit
import Security

/// Keeps one API key per workspace on this Mac. It never syncs.
actor APIKeychain: ExaKeyStore, SuggestionKeyStore {
    struct Failure: Error {
        let status: OSStatus
    }

    private let service: String
    private let label: String
    private let account: String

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

    func replace(with key: String?) throws {
        guard let key else {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
            return
        }
        var item = query
        item[kSecAttrLabel as String] = label
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String] = Data(key.utf8)
        var status = SecItemAdd(item as CFDictionary, nil)
        if status == errSecDuplicateItem {
            status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: Data(key.utf8)] as CFDictionary)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }
}
