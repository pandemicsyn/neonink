import Foundation
import NeonInkCore
@testable import NeonInkDesktop
import os
import Security
import XCTest

private final class MockKeychainBackend: MCPKeychainBackend {
    struct ItemKey: Hashable, Sendable {
        let service: String
        let account: String
    }

    struct StoredItem: Sendable {
        var label: String
        var data: Data
    }

    struct State: Sendable {
        var items: [ItemKey: StoredItem] = [:]
        var copyMatchingOverride: OSStatus?
        var addOverrides: [OSStatus] = []
        var updateOverrides: [OSStatus] = []
        var deleteOverride: OSStatus?
        var callLog: [String] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func copyMatching(service: String, account: String) -> (status: OSStatus, data: Data?) {
        state.withLock { state in
            state.callLog.append("copyMatching:\(service):\(account)")
            if let override = state.copyMatchingOverride {
                return (override, nil)
            }
            guard let item = state.items[ItemKey(service: service, account: account)] else {
                return (errSecItemNotFound, nil)
            }
            return (errSecSuccess, item.data)
        }
    }

    func add(service: String, account: String, label: String, data: Data) -> OSStatus {
        state.withLock { state in
            state.callLog.append("add:\(service):\(account)")
            if !state.addOverrides.isEmpty {
                return state.addOverrides.removeFirst()
            }
            let key = ItemKey(service: service, account: account)
            if state.items[key] != nil {
                return errSecDuplicateItem
            }
            state.items[key] = StoredItem(label: label, data: data)
            return errSecSuccess
        }
    }

    func update(service: String, account: String, label: String, data: Data) -> OSStatus {
        state.withLock { state in
            state.callLog.append("update:\(service):\(account)")
            if !state.updateOverrides.isEmpty {
                return state.updateOverrides.removeFirst()
            }
            let key = ItemKey(service: service, account: account)
            guard state.items[key] != nil else {
                return errSecItemNotFound
            }
            state.items[key] = StoredItem(label: label, data: data)
            return errSecSuccess
        }
    }

    func delete(service: String, account: String) -> OSStatus {
        state.withLock { state in
            state.callLog.append("delete:\(service):\(account)")
            if let override = state.deleteOverride {
                return override
            }
            let key = ItemKey(service: service, account: account)
            guard state.items.removeValue(forKey: key) != nil else {
                return errSecItemNotFound
            }
            return errSecSuccess
        }
    }

    func injectRawData(_ data: Data, service: String, account: String, label: String = "Test") {
        state.withLock { state in
            state.items[ItemKey(service: service, account: account)] = StoredItem(label: label, data: data)
        }
    }

    func setCopyMatchingOverride(_ status: OSStatus?) {
        state.withLock { $0.copyMatchingOverride = status }
    }

    func setAddOverrides(_ statuses: [OSStatus]) {
        state.withLock { $0.addOverrides = statuses }
    }

    func setUpdateOverrides(_ statuses: [OSStatus]) {
        state.withLock { $0.updateOverrides = statuses }
    }

    func setDeleteOverride(_ status: OSStatus?) {
        state.withLock { $0.deleteOverride = status }
    }

    func itemCount() -> Int {
        state.withLock { $0.items.count }
    }

    func callCount() -> Int {
        state.withLock { $0.callLog.count }
    }
}

final class MCPTokenStoreTests: XCTestCase {
    func testFreshWorkspaceCannotLoadPreviousBetaSecrets() throws {
        let root = try makeAutoCleaningTempDirectory()
        let backend = MockKeychainBackend()
        let previous = root.appending(path: "NeonInk/state.json")
        let current = WorkspaceLocation.stateURL(in: root)
        for purpose in [KeychainMCPTokenStore.Purpose.server, .desktopServer, .desktopHelper] {
            let old = KeychainMCPTokenStore(stateURL: previous, service: purpose.rawValue, backend: backend)
            let fresh = KeychainMCPTokenStore(stateURL: current, service: purpose.rawValue, backend: backend)
            let secret = try old.replace()
            XCTAssertNil(try fresh.load())
            XCTAssertEqual(try old.load(), secret)
        }
    }

    func testHelperSecretUsesItsOwnLocalItem() throws {
        let backend = MockKeychainBackend()
        let state = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        func item(_ purpose: KeychainMCPTokenStore.Purpose) -> KeychainMCPTokenStore {
            KeychainMCPTokenStore(stateURL: state, service: purpose.rawValue, backend: backend)
        }
        let server = item(.desktopServer), helper = item(.desktopHelper), general = item(.server)
        let secret = try server.replace()
        try helper.save(secret)
        XCTAssertNil(try general.load())
        _ = try general.replace()
        XCTAssertEqual(try helper.load(), secret)
        XCTAssertThrowsError(try helper.save("bad"))
        try helper.remove()
        XCTAssertNil(try helper.load())
        XCTAssertEqual(try server.load(), secret)
        XCTAssertEqual(backend.itemCount(), 2)
    }

    func testInitialLoadReturnsNilAndRemoveIsIdempotentWithoutPlaintextFiles() throws {
        let workspace = try makeTempDirectory(prefix: "MCPTokenEmpty")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("state.json", isDirectory: false)
        let backend = MockKeychainBackend()
        let store = KeychainMCPTokenStore(stateURL: stateURL, backend: backend)

        XCTAssertNil(try store.load())
        XCTAssertNoThrow(try store.remove())
        XCTAssertNil(try store.load())
        XCTAssertEqual(backend.itemCount(), 0)

        let contents = try FileManager.default.contentsOfDirectory(atPath: workspace.path)
        XCTAssertTrue(contents.isEmpty, "Token store must never create plaintext files in state directory")
    }

    func testReplaceGeneratesHeaderSafeHighEntropyTokensAndRotatesInPlace() throws {
        let workspace = try makeTempDirectory(prefix: "MCPTokenRotate")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("state.json", isDirectory: false)
        let backend = MockKeychainBackend()
        let store = KeychainMCPTokenStore(stateURL: stateURL, backend: backend)

        var seenTokens = Set<String>()
        let allowedCharacters = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
        )

        for _ in 0..<16 {
            let token = try store.replace()
            XCTAssertGreaterThanOrEqual(token.utf8.count, 43)
            XCTAssertTrue(
                token.unicodeScalars.allSatisfy { allowedCharacters.contains($0) },
                "Token must contain strictly opaque HTTP-header-safe Base64URL characters"
            )
            XCTAssertFalse(token.contains("="))
            XCTAssertFalse(token.contains("+"))
            XCTAssertFalse(token.contains("/"))
            XCTAssertTrue(seenTokens.insert(token).inserted, "Each replace() call must generate a unique token")
            XCTAssertEqual(try store.load(), token)
            XCTAssertEqual(backend.itemCount(), 1)
        }

        try store.remove()
        XCTAssertNil(try store.load())
        XCTAssertEqual(backend.itemCount(), 0)

        let contents = try FileManager.default.contentsOfDirectory(atPath: workspace.path)
        XCTAssertTrue(contents.isEmpty, "Token store must never write plaintext fallback files")
    }

    func testBase64URLEncodingReplacesPlusSlashAndStripsPadding() throws {
        let workspace = try makeTempDirectory(prefix: "MCPTokenEncoding")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("state.json", isDirectory: false)
        let backend = MockKeychainBackend()
        // 0xFB, 0xFF, 0xFE produce '+', '/', and trailing '=' in standard Base64.
        let deterministicBytes = Data(repeating: 0xFB, count: 16) + Data(repeating: 0xFF, count: 16)
        let store = KeychainMCPTokenStore(
            stateURL: stateURL,
            backend: backend,
            randomBytesGenerator: { count in
                XCTAssertEqual(count, KeychainMCPTokenStore.tokenByteCount)
                return (errSecSuccess, deterministicBytes)
            }
        )

        let token = try store.replace()
        XCTAssertEqual(token.utf8.count, 43)
        XCTAssertTrue(token.contains("-") || token.contains("_"))
        XCTAssertFalse(token.contains("+"))
        XCTAssertFalse(token.contains("/"))
        XCTAssertFalse(token.contains("="))
        XCTAssertEqual(try store.load(), token)
    }

    func testStatePathScopingIsolatesDistinctStatesAndCanonicalizesSymlinks() throws {
        let workspace = try makeTempDirectory(prefix: "MCPTokenScope")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let realDir = workspace.appendingPathComponent("RealProfile", isDirectory: true)
        let symlinkDir = workspace.appendingPathComponent("LinkedProfile", isDirectory: true)
        let otherDir = workspace.appendingPathComponent("OtherProfile", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realDir)

        let backend = MockKeychainBackend()

        // Create stores before nested subdirectory exists on disk.
        let canonicalStateURL = realDir
            .appendingPathComponent("Nested", isDirectory: true)
            .appendingPathComponent("state.json", isDirectory: false)
        let symlinkedStateURL = symlinkDir
            .appendingPathComponent("Nested", isDirectory: true)
            .appendingPathComponent("..", isDirectory: true)
            .appendingPathComponent("Nested", isDirectory: true)
            .appendingPathComponent("state.json", isDirectory: false)
        let otherStateURL = otherDir
            .appendingPathComponent("state.json", isDirectory: false)

        let primaryStore = KeychainMCPTokenStore(stateURL: canonicalStateURL, backend: backend)
        let aliasStoreBeforeCreate = KeychainMCPTokenStore(stateURL: symlinkedStateURL, backend: backend)
        let otherStore = KeychainMCPTokenStore(stateURL: otherStateURL, backend: backend)

        XCTAssertEqual(primaryStore.account, aliasStoreBeforeCreate.account)
        XCTAssertNotEqual(primaryStore.account, otherStore.account)
        XCTAssertFalse(
            primaryStore.account.contains(workspace.lastPathComponent),
            "Keychain account identifier must hash the state path instead of exposing raw paths"
        )

        let primaryToken = try primaryStore.replace()
        XCTAssertEqual(try aliasStoreBeforeCreate.load(), primaryToken)
        XCTAssertNil(try otherStore.load())

        // Now materialize the directory and file on disk and verify account scoping remains identical.
        try FileManager.default.createDirectory(
            at: canonicalStateURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("{}".utf8).write(to: canonicalStateURL)

        let aliasStoreAfterCreate = KeychainMCPTokenStore(stateURL: symlinkedStateURL, backend: backend)
        XCTAssertEqual(aliasStoreAfterCreate.account, primaryStore.account)
        XCTAssertEqual(try aliasStoreAfterCreate.load(), primaryToken)

        let otherToken = try otherStore.replace()
        XCTAssertNotEqual(otherToken, primaryToken)
        XCTAssertEqual(backend.itemCount(), 2)

        try otherStore.remove()
        XCTAssertEqual(try primaryStore.load(), primaryToken)
        XCTAssertNil(try otherStore.load())
    }

    func testFailClosedOnKeychainErrorsWithNoPlaintextFallback() throws {
        let workspace = try makeTempDirectory(prefix: "MCPTokenErrors")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("state.json", isDirectory: false)
        let backend = MockKeychainBackend()
        let store = KeychainMCPTokenStore(stateURL: stateURL, backend: backend)

        backend.setCopyMatchingOverride(errSecInteractionNotAllowed)
        XCTAssertThrowsError(try store.load()) { error in
            XCTAssertEqual(error as? MCPTokenStoreError, .keychainFailure(errSecInteractionNotAllowed))
        }
        backend.setCopyMatchingOverride(nil)

        backend.setUpdateOverrides([errSecAuthFailed])
        XCTAssertThrowsError(try store.replace()) { error in
            XCTAssertEqual(error as? MCPTokenStoreError, .keychainFailure(errSecAuthFailed))
        }

        backend.setUpdateOverrides([errSecItemNotFound])
        backend.setAddOverrides([errSecIO])
        XCTAssertThrowsError(try store.replace()) { error in
            XCTAssertEqual(error as? MCPTokenStoreError, .keychainFailure(errSecIO))
        }

        backend.setDeleteOverride(errSecInteractionNotAllowed)
        XCTAssertThrowsError(try store.remove()) { error in
            XCTAssertEqual(error as? MCPTokenStoreError, .keychainFailure(errSecInteractionNotAllowed))
        }
        backend.setDeleteOverride(nil)

        let contents = try FileManager.default.contentsOfDirectory(atPath: workspace.path)
        XCTAssertTrue(contents.isEmpty, "Keychain errors must fail closed without creating plaintext fallback files")
    }

    func testReplaceRetriesUpdateOnConcurrentDuplicateAddRace() throws {
        let workspace = try makeTempDirectory(prefix: "MCPTokenRace")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("state.json", isDirectory: false)
        let backend = MockKeychainBackend()
        let store = KeychainMCPTokenStore(stateURL: stateURL, backend: backend)

        // Seed existing entry so the retry update succeeds after simulated initial miss + duplicate add.
        let initialToken = try store.replace()

        backend.setUpdateOverrides([errSecItemNotFound])
        backend.setAddOverrides([errSecDuplicateItem])
        let rotatedToken = try store.replace()
        XCTAssertNotEqual(rotatedToken, initialToken)
        XCTAssertEqual(try store.load(), rotatedToken)

        // If the retry update also fails, fail closed.
        backend.setUpdateOverrides([errSecItemNotFound, errSecAuthFailed])
        backend.setAddOverrides([errSecDuplicateItem])
        XCTAssertThrowsError(try store.replace()) { error in
            XCTAssertEqual(error as? MCPTokenStoreError, .keychainFailure(errSecAuthFailed))
        }
        XCTAssertEqual(try store.load(), rotatedToken)
    }

    func testFailClosedOnCorruptedOrHeaderUnsafeStoredData() throws {
        let workspace = try makeTempDirectory(prefix: "MCPTokenCorrupt")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("state.json", isDirectory: false)
        let backend = MockKeychainBackend()
        let store = KeychainMCPTokenStore(stateURL: stateURL, backend: backend)

        let invalidPayloads: [Data] = [
            Data([0xFF, 0xFE, 0xFD]), // invalid UTF-8
            Data(), // empty
            Data("short-token".utf8), // < 32 bytes encoded
            Data((String(repeating: "a", count: 43) + "\r\nX-Injected: 1").utf8), // CRLF header injection
            Data((String(repeating: "a", count: 42) + " ").utf8), // whitespace
            Data((String(repeating: "a", count: 42) + "=").utf8), // non-Base64URL padding
            Data((String(repeating: "a", count: 42) + "$").utf8), // shell/header unsafe character
            Data(String(repeating: "a", count: 513).utf8) // oversized
        ]

        for payload in invalidPayloads {
            backend.injectRawData(payload, service: store.service, account: store.account)
            XCTAssertThrowsError(try store.load()) { error in
                XCTAssertEqual(error as? MCPTokenStoreError, .invalidStoredToken)
            }
        }
    }

    func testFailClosedOnRandomGenerationFailurePreservesExistingToken() throws {
        let workspace = try makeTempDirectory(prefix: "MCPTokenRNGFail")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let stateURL = workspace.appendingPathComponent("state.json", isDirectory: false)
        let backend = MockKeychainBackend()

        let healthyStore = KeychainMCPTokenStore(stateURL: stateURL, backend: backend)
        let existingToken = try healthyStore.replace()

        let failingRNGStore = KeychainMCPTokenStore(
            stateURL: stateURL,
            backend: backend,
            randomBytesGenerator: { _ in (errSecInternalError, Data()) }
        )
        XCTAssertThrowsError(try failingRNGStore.replace()) { error in
            XCTAssertEqual(error as? MCPTokenStoreError, .tokenGenerationFailed(errSecInternalError))
        }
        XCTAssertEqual(try healthyStore.load(), existingToken)

        let shortRNGStore = KeychainMCPTokenStore(
            stateURL: stateURL,
            backend: backend,
            randomBytesGenerator: { _ in (errSecSuccess, Data(repeating: 0x42, count: 16)) }
        )
        XCTAssertThrowsError(try shortRNGStore.replace()) { error in
            XCTAssertEqual(error as? MCPTokenStoreError, .tokenGenerationFailed(errSecParam))
        }
        XCTAssertEqual(try healthyStore.load(), existingToken)
    }

    func testFailClosedOnInvalidStateURL() throws {
        let backend = MockKeychainBackend()
        let invalidURLs: [URL] = [
            try XCTUnwrap(URL(string: "https://example.com/state.json")),
            URL(fileURLWithPath: "/", isDirectory: true)
        ]

        for url in invalidURLs {
            let store = KeychainMCPTokenStore(stateURL: url, backend: backend)
            XCTAssertThrowsError(try store.load()) { error in
                XCTAssertEqual(error as? MCPTokenStoreError, .invalidStateURL)
            }
            XCTAssertThrowsError(try store.replace()) { error in
                XCTAssertEqual(error as? MCPTokenStoreError, .invalidStateURL)
            }
            XCTAssertThrowsError(try store.remove()) { error in
                XCTAssertEqual(error as? MCPTokenStoreError, .invalidStateURL)
            }
        }
        XCTAssertEqual(backend.callCount(), 0, "Invalid state URLs must fail closed before touching Keychain")
    }

    func testSecurityKeychainQueryAttributesEnforceLocalGenericPassword() {
        let service = KeychainMCPTokenStore.serviceName
        let account = "state-0123456789abcdef"
        let label = KeychainMCPTokenStore.itemLabel
        let tokenData = Data(String(repeating: "A", count: 43).utf8)

        let copyQuery = SecurityKeychainBackend.copyMatchingQuery(service: service, account: account)
        XCTAssertEqual(copyQuery[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(copyQuery[kSecAttrService as String] as? String, service)
        XCTAssertEqual(copyQuery[kSecAttrAccount as String] as? String, account)
        XCTAssertEqual(copyQuery[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(copyQuery[kSecMatchLimit as String] as? String, kSecMatchLimitOne as String)
        XCTAssertEqual(copyQuery[kSecReturnData as String] as? Bool, true)

        let addQuery = SecurityKeychainBackend.addQuery(
            service: service,
            account: account,
            label: label,
            data: tokenData
        )
        XCTAssertEqual(addQuery[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(addQuery[kSecAttrService as String] as? String, service)
        XCTAssertEqual(addQuery[kSecAttrAccount as String] as? String, account)
        XCTAssertEqual(addQuery[kSecAttrLabel as String] as? String, label)
        XCTAssertEqual(
            addQuery[kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        )
        XCTAssertEqual(addQuery[kSecAttrSynchronizable as String] as? Bool, false)
        XCTAssertEqual(addQuery[kSecValueData as String] as? Data, tokenData)

        let updateQuery = SecurityKeychainBackend.updateQuery(service: service, account: account)
        XCTAssertEqual(updateQuery[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(updateQuery[kSecAttrService as String] as? String, service)
        XCTAssertEqual(updateQuery[kSecAttrAccount as String] as? String, account)
        XCTAssertEqual(updateQuery[kSecAttrSynchronizable as String] as? Bool, false)

        let updateAttributes = SecurityKeychainBackend.updateAttributes(label: label, data: tokenData)
        XCTAssertEqual(updateAttributes[kSecAttrLabel as String] as? String, label)
        XCTAssertEqual(
            updateAttributes[kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String
        )
        XCTAssertEqual(updateAttributes[kSecValueData as String] as? Data, tokenData)

        let deleteQuery = SecurityKeychainBackend.deleteQuery(service: service, account: account)
        XCTAssertEqual(deleteQuery[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(deleteQuery[kSecAttrService as String] as? String, service)
        XCTAssertEqual(deleteQuery[kSecAttrAccount as String] as? String, account)
        XCTAssertEqual(deleteQuery[kSecAttrSynchronizable as String] as? Bool, false)
    }

    func testErrorDescriptionsAreNonEmpty() throws {
        let errors: [MCPTokenStoreError] = [
            .invalidStateURL,
            .tokenGenerationFailed(errSecParam),
            .invalidStoredToken,
            .keychainFailure(errSecAuthFailed)
        ]
        for error in errors {
            let description = try XCTUnwrap(error.errorDescription)
            XCTAssertFalse(description.isEmpty)
        }
    }
}
