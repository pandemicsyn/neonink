import Foundation
import NeonInkCore
@testable import NeonInkKit
import XCTest

private actor TestKeys: ExaKeyStore {
    var key: String?
    var beforeRead: (@Sendable () async -> Void)?
    func replace(with key: String?) { self.key = key }
    func intercept(_ action: @escaping @Sendable () async -> Void) { beforeRead = action }
    func load() async -> String? {
        await beforeRead?()
        return key
    }
}

private actor ExaFixture {
    var requests: [URLRequest] = []
    func send(_ request: URLRequest) -> (Data, Int) {
        requests.append(request)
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
    private var shared = true
    private var date = Date(timeIntervalSince1970: 1_767_225_600)

    private func makeService() -> ExaResearchService {
        let file = directory.appendingPathComponent("state.json")
        addTeardownBlock { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        return ExaResearchService(stateURL: file, keys: keys, root: { [self] _, requester in
            if case .agent = requester, !shared { return nil }
            return live
        }, client: ExaClient(checkAddresses: { _ in }, transport: { [fixture] in await fixture.send($0) }), now: { self.date })
    }

    private func connected() async throws -> ExaResearchService {
        let service = makeService()
        try await service.replaceKey(with: "synthetic-secret")
        try service.setEnabled(true, for: id)
        return service
    }

    private func denied(_ service: ExaResearchService, _ requester: ResearchRequester, library: UUID? = nil) async {
        do {
            _ = try await service.search(query: "test", libraryID: library ?? id, requester: requester)
            XCTFail("Expected denial")
        } catch { XCTAssertEqual(error as? ExaError, .disabled) }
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
        XCTAssertEqual(previewBody, ["urls": [source.url.absoluteString], "text": true] as NSDictionary)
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
            root: { [self] _, _ in live },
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
        do {
            _ = try await client.perform(ExaRequest.preview(url).request(key: "secret"))
            XCTFail("Expected page failure")
        } catch { XCTAssertEqual(error as? ExaError, .unavailable) }
    }

    func testProviderErrorsAreRedacted() async throws {
        for status in [200, 301, 401, 429, 500] {
            let client = ExaClient(transport: { _ in (Data("sensitive response".utf8), status) })
            do {
                _ = try await client.perform(ExaRequest.search("test").request(key: "secret"))
                XCTFail("Expected failure")
            } catch { XCTAssertEqual(error as? ExaError, status == 401 ? .key : .unavailable) }
        }
    }
}
