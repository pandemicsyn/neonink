import Darwin
import Foundation
import NeonInkCore
@testable import NeonInkKit
import XCTest

private actor TestKeys: ExaKeyStore {
    var key: String?
    var beforeRead: (@Sendable () async throws -> Void)?
    private var failSave = false
    func preventSave(_ value: Bool) { failSave = value }
    private var failRemoval = false
    func preventRemoval(_ value: Bool) { failRemoval = value }
    private var ledgerLock: Int32 = -1
    private var lockPath: String?
    func blockCommit(at path: String) { lockPath = path }
    func unblockCommit() {
        if ledgerLock >= 0 { close(ledgerLock) }
        ledgerLock = -1
        lockPath = nil
    }

    func replace(with key: String?) throws {
        if key != nil, failSave { throw ExaError.key }
        if key == nil, failRemoval { throw ExaError.key }
        self.key = key
        if let lockPath {
            ledgerLock = open(lockPath, O_RDWR | O_EXLOCK | O_NONBLOCK)
        }
    }

    func intercept(_ action: @escaping @Sendable () async throws -> Void) { beforeRead = action }
    func load() async throws -> String? {
        try await beforeRead?()
        return key
    }
}

private actor ExaFixture {
    var requests: [URLRequest] = []
    var duringSend: (@Sendable () async -> Void)?
    func intercept(_ action: @escaping @Sendable () async -> Void) { duringSend = action }
    func send(_ request: URLRequest) async -> (Data, Int) {
        requests.append(request)
        await duringSend?()
        duringSend = nil
        if request.url?.path == "/contents" {
            return (Data(#"""
            {"statuses":[{"id":"https://example.com/article","status":"success"}],
            "results":[{"url":"https://example.com/article/","title":"Aurora","text":"Oxygen"}]}
            """#.utf8), 200)
        }
        return (Data(#"""
        {"statuses":[{"id":"https://example.com/article","status":"success"}],"results":[{"title":"Aurora","url":"https://example.com/article","author":"Jay",
        "publishedDate":"2026-01-01","text":"never save this","highlights":["Oxygen"]},
        {"url":"file:///private","highlights":["discard"]}]}
        """#.utf8), 200)
    }
}

@MainActor
final class ExaResearchTests: XCTestCase {
    private let id = UUID()
    private let keys = TestKeys()
    private let fixture = ExaFixture()
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var live = LibraryRootIdentity(systemNumber: 1, fileNumber: 2)
    private var addedLibrary: UUID?
    private var sharingID = UUID()
    private var shared = true
    private var date = Date(timeIntervalSince1970: 1_767_225_600)

    private func makeService() -> ExaResearchService {
        let file = directory.appendingPathComponent("state.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        return ExaResearchService(stateURL: file, keys: keys, registeredRoot: { [self] library in
            library == id || library == addedLibrary ? live : nil
        }, root: { [self] _, requester in
            if case .agent = requester, !shared { return nil }
            return live
        }, sharingID: { _ in self.sharingID }, client: ExaClient(checkAddresses: { _ in }, transport: { [fixture] in await fixture.send($0) }), now: { self.date })
    }

    private func connected() async throws -> ExaResearchService {
        let service = makeService()
        try await service.replaceKey(with: "synthetic-secret")
        return service
    }

    private func denied(_ service: ExaResearchService, _ requester: ResearchRequester, library: UUID? = nil) async {
        do {
            _ = try await service.search(query: "test", libraryID: library ?? id, requester: requester)
            XCTFail("Expected denial")
        } catch { XCTAssertEqual(error as? ExaError, .disabled) }
    }

    func testReaderDefaultsAndPersistentOptOut() async throws {
        let service = makeService()
        XCTAssertFalse(service.enabled(for: id))
        try await service.replaceKey(with: "first")
        XCTAssertTrue(service.enabled(for: id))
        let other = UUID()
        addedLibrary = other
        XCTAssertTrue(service.eligible(for: other, search: true))
        XCTAssertFalse(service.agentsEnabled(for: other))
        try service.setAgents(true, for: id)
        try service.setEnabled(false, for: other)
        await denied(makeService(), .reader, library: other)
        try await service.replaceKey(with: nil)
        XCTAssertFalse(service.enabled(for: id))
        try await service.replaceKey(with: "second")
        let restored = makeService()
        XCTAssertTrue(restored.enabled(for: id))
        XCTAssertFalse(restored.agentsEnabled(for: id))
        XCTAssertFalse(restored.enabled(for: other))
        try restored.setEnabled(true, for: other)
        XCTAssertTrue(makeService().enabled(for: other))
    }

    func testExistingKeyEnablesRegisteredLibrariesWithoutLegacyGrants() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = #"{"hasKey":true,"grants":[],"limitCents":320,"month":202601,"mills":17}"#
        try Data(legacy.utf8).write(to: directory.appendingPathComponent("research.json"))
        let service = makeService()
        XCTAssertTrue(service.enabled(for: id))
        XCTAssertFalse(service.agentsEnabled(for: id))
        XCTAssertEqual(service.limitCents, 320)
        XCTAssertEqual(service.estimatedMills, 17)
    }

    func testRejectedFirstKeySaveAllowsRetry() async throws {
        let service = makeService()
        await keys.preventSave(true)
        do {
            try await service.replaceKey(with: "first")
            XCTFail("Expected Keychain to reject the save")
        } catch { XCTAssertEqual(error as? ExaError, .key) }
        XCTAssertFalse(service.hasKey)
        XCTAssertFalse(makeService().hasKey)
        await keys.preventSave(false)
        try await service.replaceKey(with: "retry")
        XCTAssertTrue(makeService().enabled(for: id))
    }

    func testFailedResetLeavesKeyRemovableAndResearchDisabled() async throws {
        let service = try await connected()
        await keys.preventRemoval(true)
        do {
            try await service.reset()
            XCTFail("Expected removal to fail")
        } catch { XCTAssertEqual(error as? ExaError, .key) }
        let restored = makeService()
        XCTAssertTrue(restored.removalFailed)
        XCTAssertFalse(restored.enabled(for: id))
        XCTAssertEqual(restored.limitCents, 0)
        await keys.preventRemoval(false)
        try await restored.replaceKey(with: nil)
        XCTAssertFalse(makeService().hasKey)
    }

    func testConcurrentKeyChangeCannotReplaceOrResetKey() async throws {
        let service = try await connected()
        let lock = open(directory.appendingPathComponent("research.json.key.lock").path, O_RDWR | O_EXLOCK | O_NONBLOCK)
        XCTAssertGreaterThanOrEqual(lock, 0)
        defer { close(lock) }
        do {
            try await service.replaceKey(with: "second")
            XCTFail("Expected busy")
        } catch { XCTAssertEqual(error as? ExaError, .busy) }
        do {
            try await service.reset()
            XCTFail("Expected busy")
        } catch { XCTAssertEqual(error as? ExaError, .busy) }
        let saved = await keys.key
        XCTAssertEqual(saved, "synthetic-secret")
        XCTAssertTrue(makeService().enabled(for: id))
    }

    func testInterruptedFirstKeySaveRemainsRemovableButCannotAuthorizeResearch() async throws {
        let service = makeService()
        await keys.blockCommit(at: directory.appendingPathComponent("research.json.lock").path)
        do {
            try await service.replaceKey(with: "first")
            XCTFail("Expected final ledger write to fail")
        } catch { XCTAssertEqual(error as? ExaError, .busy) }
        await keys.unblockCommit()
        let saved = await keys.key
        XCTAssertEqual(saved, "first")
        let restored = makeService()
        for instance in [service, restored] {
            XCTAssertTrue(instance.hasKey)
            XCTAssertTrue(instance.removalFailed)
            XCTAssertFalse(instance.enabled(for: id))
            await denied(instance, .reader)
        }
        try await restored.replaceKey(with: nil)
        let removed = await keys.key
        XCTAssertNil(removed)
        XCTAssertFalse(makeService().hasKey)
    }

    func testFailedRemovalDoesNotRestoreDefaultAccess() async throws {
        let service = try await connected()
        await keys.preventRemoval(true)
        do {
            try await service.replaceKey(with: nil)
            XCTFail("Expected removal to fail")
        } catch { XCTAssertEqual(error as? ExaError, .key) }
        let restored = makeService()
        XCTAssertTrue(restored.hasKey)
        XCTAssertFalse(restored.enabled(for: id))
        await denied(restored, .reader)
        await keys.preventRemoval(false)
        try await restored.replaceKey(with: nil)
        XCTAssertFalse(restored.hasKey)
        try await restored.replaceKey(with: "second")
        XCTAssertTrue(restored.enabled(for: id))
    }

    func testFolderReplacementRevokesAgentAccessAndKeepsReaderPreference() async throws {
        let service = try await connected()
        try service.setAgents(true, for: id)
        try service.revokeFolderGrant(for: id)
        live = LibraryRootIdentity(systemNumber: 1, fileNumber: 3)
        XCTAssertTrue(service.enabled(for: id))
        XCTAssertFalse(service.agentsEnabled(for: id))
        // A grant left on the old folder would refuse the reader too.
        let results = try await service.search(query: "replacement", libraryID: id, requester: .reader)
        XCTAssertEqual(results.count, 1)
        await denied(service, .agent(objective: "lookup"))
        try service.setEnabled(false, for: id)
        try service.revokeFolderGrant(for: id)
        XCTAssertFalse(service.enabled(for: id))
        try await service.reset()
        try await service.replaceKey(with: "another")
        XCTAssertFalse(makeService().enabled(for: id))
    }

    func testOnlyEditedQueryAndExplicitURLLeaveMac() async throws {
        let service = try await connected()
        let results = try await service.search(query: "edited question", libraryID: id, requester: .reader)
        XCTAssertEqual(results.count, 1)
        let source = try XCTUnwrap(results.first)
        XCTAssertEqual(source.publisher, "example.com")
        XCTAssertEqual(source.author, "Jay")
        XCTAssertEqual(source.publishedDate, "2026-01-01")
        XCTAssertEqual(source.excerpts, ["Oxygen"])
        let preview = try await service.preview(url: source.url, libraryID: id)
        XCTAssertNil(preview.markdown)
        XCTAssertEqual(preview.url.absoluteString, "https://example.com/article/")
        let requests = await fixture.requests
        XCTAssertEqual(requests.map { $0.url?.absoluteString }, ["https://api.exa.ai/search", "https://api.exa.ai/contents"])
        for request in requests {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "synthetic-secret")
        }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests[0].httpBody)) as? NSDictionary)
        XCTAssertEqual(body, ["query": "edited question", "type": "auto",
                              "contents": ["highlights": true]] as NSDictionary)
        let previewBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests[1].httpBody)) as? NSDictionary)
        XCTAssertEqual(previewBody, ["urls": [source.url.absoluteString], "text": ["maxCharacters": 1200]] as NSDictionary)
        XCTAssertEqual(service.estimatedMills, 8)
        let persisted = try String(contentsOf: directory.appendingPathComponent("research.json"), encoding: .utf8)
        for value in ["synthetic-secret", "edited question", "example.com", "Oxygen", "never save this"] {
            XCTAssertFalse(persisted.contains(value))
        }
    }

    func testAgentNeedsSeparateGrantAndLiveAccessAndSameDirectory() async throws {
        let service = try await connected()
        await denied(service, .reader, library: UUID())
        await denied(service, .agent(objective: "  prefer original reports  "))
        try service.setAgents(true, for: id)
        _ = try await service.search(query: "allowed", libraryID: id, requester: .agent(objective: "  prefer original reports  "))
        let requests = await fixture.requests
        let agentBody = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(requests.first?.httpBody)) as? NSDictionary)
        XCTAssertEqual(agentBody["objective"] as? String, "  prefer original reports  ")
        XCTAssertEqual(agentBody["query"] as? String, "allowed")
        shared = false
        await denied(service, .agent(objective: "  prefer original reports  "))
        shared = true
        live = LibraryRootIdentity(systemNumber: 1, fileNumber: 3)
        await denied(service, .agent(objective: "  prefer original reports  "))
        await denied(service, .reader)
        try service.setEnabled(false, for: id)
        try service.setEnabled(true, for: id)
        XCTAssertFalse(service.agentsEnabled(for: id))
        try await service.replaceKey(with: nil)
        XCTAssertFalse(makeService().enabled(for: id))
        XCTAssertEqual(service.estimatedMills, 7)
    }

    func testCancelledKeyReadDoesNotReserveOrDispatch() async throws {
        let service = try await connected()
        await keys.intercept { throw CancellationError() }
        do {
            _ = try await service.search(query: "test", libraryID: id, requester: .reader)
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        let requests = await fixture.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(service.estimatedMills, 0)
    }

    func testRevocationDuringKeychainReadPreventsDispatch() async throws {
        let service = try await connected()
        try service.setAgents(true, for: id)
        await keys.intercept { await service.invalidateAgentRequests() }
        await denied(service, .agent(objective: "  prefer original reports  "))
        let requests = await fixture.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertEqual(service.estimatedMills, 0)
    }

    func testConcurrentSearchesShareOneReservationAcrossLibrariesAndRelaunch() async throws {
        let service = try await connected()
        let other = UUID()
        try service.setEnabled(true, for: other)
        try service.setLimit(cents: 1)
        let firstID = id
        async let first = try? service.search(query: "one", libraryID: firstID, requester: .reader)
        async let second = try? service.search(query: "two", libraryID: other, requester: .reader)
        let responses = await [first, second]
        XCTAssertEqual(responses.compactMap { $0 }.count, 1)
        let requests = await fixture.requests
        XCTAssertEqual(requests.count, 1)
        let restored = makeService()
        XCTAssertEqual(restored.estimatedMills, 7)
        XCTAssertFalse(restored.eligible(for: id, search: true))
        XCTAssertTrue(restored.eligible(for: id, search: false))
        date.addTimeInterval(32 * 86400)
        XCTAssertEqual(restored.estimatedMills, 0)
        XCTAssertTrue(restored.eligible(for: id, search: true))
        try restored.setLimit(cents: 0)
        XCTAssertFalse(restored.eligible(for: id, search: false))
    }

    func testPrivateURLsAndCorruptLedgerFailClosed() async throws {
        let service = try await connected()
        for input in ["http://localhost/private", "https://user:pass@example.com/", "https://example.com/?token=x",
                      "https://example.com/#secret", "http://127.0.0.1/"] {
            do {
                _ = try await service.preview(url: XCTUnwrap(URL(string: input)), libraryID: id)
                XCTFail("Expected invalid URL")
            } catch { XCTAssertEqual(error as? ExaError, .invalidRequest) }
        }
        XCTAssertEqual(service.estimatedMills, 0)
        try Data("bad".utf8).write(to: directory.appendingPathComponent("research.json"))
        let restored = makeService()
        XCTAssertTrue(restored.storageFailed)
        XCTAssertThrowsError(try restored.setLimit(cents: 100))
        let requests = await fixture.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testAmbiguousTransportFailureRetainsReservation() async throws {
        _ = try await connected()
        let service = ExaResearchService(
            stateURL: directory.appendingPathComponent("state.json"), keys: keys,
            registeredRoot: { [self] _ in live }, root: { [self] _, _ in live },
            client: ExaClient(transport: { _ in throw URLError(.timedOut) }),
            now: { self.date }
        )
        do {
            _ = try await service.search(query: "test", libraryID: id, requester: .reader)
            XCTFail("Expected timeout")
        } catch { XCTAssertEqual(error as? ExaError, .unavailable) }
        XCTAssertEqual(makeService().estimatedMills, 7)
    }

    func testStaleProcessCannotOverwriteRevocation() async throws {
        let original = try await connected()
        let second = makeService()
        try second.setEnabled(false, for: id)
        do {
            _ = try await original.search(query: "test", libraryID: id, requester: .reader)
            XCTFail("Expected stale ledger rejection")
        } catch { XCTAssertEqual(error as? ExaError, .storage) }
        let requests = await fixture.requests
        XCTAssertTrue(requests.isEmpty)
        XCTAssertFalse(makeService().enabled(for: id))
    }

    func testAgentObjectiveBoundsAndFailedPageStatus() async throws {
        let search = ExaRequest.search("unchanged")
        for objective in ["  ", String(repeating: "X", count: 4097)] {
            XCTAssertThrowsError(try search.request(key: "secret", requester: .agent(objective: objective)))
        }
        let objective = String(repeating: "X", count: 4096)
        XCTAssertNoThrow(try search.request(key: "secret", requester: .agent(objective: objective)))
        let client = ExaClient(transport: { _ in
            (Data(#"{"statuses":[{"id":"https://example.com","status":"error"}],"results":[{"url":"https://example.com","text":"ignore"}]}"#.utf8), 200)
        })
        let url = try XCTUnwrap(URL(string: "https://example.com"))
        let result = try await client.perform(ExaRequest.preview(url).request(key: "secret"))
        XCTAssertTrue(result.sources.isEmpty)
    }

    func testResharingAfterFailedRevocationCannotRestoreAgentSpending() async throws {
        let service = try await connected()
        try service.setAgents(true, for: id)
        let lock = open(directory.appendingPathComponent("research.json.lock").path, O_RDWR | O_EXLOCK)
        XCTAssertGreaterThanOrEqual(lock, 0)
        XCTAssertThrowsError(try service.setAgents(false, for: id)) { XCTAssertEqual($0 as? ExaError, .busy) }
        close(lock)
        XCTAssertFalse(service.storageFailed)
        sharingID = UUID()
        let relaunched = makeService()
        XCTAssertFalse(relaunched.agentsEnabled(for: id))
        await denied(relaunched, .agent(objective: "new share"))
        try relaunched.setAgents(true, for: id)
        XCTAssertTrue(relaunched.agentsEnabled(for: id))
    }

    func testResetClearsDamagedLedgerAndKeyAndStartsAtZero() async throws {
        _ = try await connected()
        try Data("corrupt".utf8).write(to: directory.appendingPathComponent("research.json"))
        let broken = makeService()
        XCTAssertTrue(broken.storageFailed)
        try await broken.reset()
        let restored = makeService()
        XCTAssertFalse(restored.storageFailed)
        XCTAssertFalse(restored.enabled(for: id))
        XCTAssertFalse(restored.hasKey)
        XCTAssertEqual(restored.limitCents, 0)
        let secret = await keys.key
        XCTAssertNil(secret)
    }

    func testGrantChangesLeaveUnrelatedPaidReaderResultsIntact() async throws {
        let service = try await connected()
        let other = UUID()
        addedLibrary = other
        try service.setEnabled(false, for: other)
        try service.setAgents(true, for: id)
        XCTAssertFalse(service.enabled(for: other))
        XCTAssertTrue(service.agentsEnabled(for: id))

        await fixture.intercept { [id] in
            do {
                try await service.setEnabled(true, for: other)
                try await service.setAgents(false, for: id)
            } catch {
                XCTFail("Changing grants during search failed: \(error)")
            }
        }
        let results = try await service.search(query: "test", libraryID: id, requester: .reader)
        XCTAssertTrue(service.enabled(for: other))
        XCTAssertFalse(service.agentsEnabled(for: id))
        XCTAssertEqual(results.count, 1)
    }

    func testHigherCostRoundsUpAndClockRollbackRetainsIt() async throws {
        _ = try await connected()
        let service = ExaResearchService(
            stateURL: directory.appendingPathComponent("state.json"), keys: keys,
            registeredRoot: { [self] _ in live }, root: { [self] _, _ in live },
            client: ExaClient(transport: { _ in
                (Data(#"{"results":[],"costDollars":{"total":0.0093}}"#.utf8), 200)
            }), now: { self.date }
        )
        _ = try await service.search(query: "test", libraryID: id, requester: .reader)
        XCTAssertEqual(service.estimatedMills, 10)
        date.addTimeInterval(-32 * 86400)
        XCTAssertEqual(service.estimatedMills, 10)
        _ = try await service.search(query: "test", libraryID: id, requester: .reader)
        date.addTimeInterval(32 * 86400)
        XCTAssertEqual(makeService().estimatedMills, 20)
    }

    func testTransportCancellationRemainsCancellation() async throws {
        let client = ExaClient(transport: { _ in throw URLError(.cancelled) })
        do {
            _ = try await client.perform(ExaRequest.search("test").request(key: "secret"))
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    func testProviderErrorsAreRedacted() async throws {
        for status in [200, 301, 401, 403, 429, 500] {
            let client = ExaClient(transport: { _ in (Data("sensitive response".utf8), status) })
            do {
                _ = try await client.perform(ExaRequest.search("test").request(key: "secret"))
                XCTFail("Expected failure")
            } catch { XCTAssertEqual(error as? ExaError, [401, 403].contains(status) ? .key : .unavailable, "\(status)") }
        }
    }
}
