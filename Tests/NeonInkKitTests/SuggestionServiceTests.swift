import Foundation
import NeonInkCore
@testable import NeonInkKit
import XCTest

private actor MemoryKeys: SuggestionKeyStore {
    var key: String?
    var fails = false
    var beforeLoad: (@Sendable () async -> Void)?
    func fail(_ value: Bool = true) { fails = value }
    func remove() { key = nil }
    func intercept(_ action: @escaping @Sendable () async -> Void) { beforeLoad = action }
    func load() async -> String? {
        await beforeLoad?()
        return key
    }

    func replace(with key: String?) throws {
        if fails { throw CocoaError(.fileWriteUnknown) }
        self.key = key
    }
}

private actor Router {
    var requests: [URLRequest] = []
    var reply = #"{"choices":[{"message":{"content":"<fill> stop here</fill>"}}]}"#
    var status = 200
    var beforeReply: (@Sendable () async -> Void)?

    func set(status: Int, reply: String) {
        self.status = status
        self.reply = reply
    }

    func intercept(_ action: @escaping @Sendable () async -> Void) { beforeReply = action }

    func send(_ request: URLRequest) async -> (Data, Int) {
        requests.append(request)
        if request.url?.path.hasSuffix("/models") == true { return (Data(Self.catalog.utf8), 200) }
        await beforeReply?()
        return (Data(reply.utf8), status)
    }

    static let catalog = #"""
    {"data":[
    {"id":"anthropic/claude-haiku-5.5","name":"Haiku","architecture":{"input_modalities":["text"],"output_modalities":["text"]},"pricing":{"prompt":"0.0000001","completion":"0.0000005"},"reasoning":{"mandatory":false,"supported_efforts":["low","none"]}},
    {"id":"a/thinker","name":"Thinker","architecture":{"input_modalities":["text"],"output_modalities":["text"]},"pricing":{"prompt":"0.1","completion":"0.1"},"reasoning":{"mandatory":true,"supported_efforts":["high","low"]}},
    {"id":"a/plain","name":"Plain","architecture":{"input_modalities":["text"],"output_modalities":["text"]},"pricing":{"prompt":"-1","completion":"-1"}},
    {"id":"a/slow:batch","name":"Batch","architecture":{"input_modalities":["text"],"output_modalities":["text"]}},
    {"id":"a/image","name":"Image","architecture":{"input_modalities":["text"],"output_modalities":["image","text"]}},
    {"id":"a/old","name":"Old","architecture":{"input_modalities":["text"],"output_modalities":["text"]},"expiration_date":"2020-01-01"},
    {"id":7}
    ]}
    """#
}

/// Never answers, and records when it’s told to give up.
private actor Endless: SuggestionProvider {
    private(set) var started = 0
    private(set) var cancelled = 0
    private(set) var prepared = 0
    func prepare() { prepared += 1 }
    func reply(to _: SuggestionRequest, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        guard await allowed() else { throw CancellationError() }
        started += 1
        do { try await Task.sleep(for: .seconds(30)) } catch {
            cancelled += 1
            throw error
        }
        return ""
    }
}

@MainActor
final class SuggestionServiceTests: XCTestCase {
    private let library = UUID()
    private let request = SuggestionRequest(before: "If they differ,", after: "")
    private var folder: URL!
    private var root = LibraryRootIdentity(systemNumber: 1, fileNumber: 2)
    private let keys = MemoryKeys()
    private let router = Router()

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func service() -> SuggestionService {
        SuggestionService(stateURL: folder.appendingPathComponent("state.json"), keys: keys,
                          registeredRoot: { [weak self] _ in self?.root }, liveRoot: { [weak self] _ in self?.root },
                          client: OpenRouterClient { [router] in await router.send($0) })
    }

    private func ready() async throws -> SuggestionService {
        let service = service()
        try await service.setKind(.openRouter)
        try await service.replaceKey(with: " sk-or-test\n")
        try await service.loadModels()
        try service.setOn(true, for: library)
        return service
    }

    private func sentCount() async -> Int { await router.requests.count { $0.httpMethod == "POST" } }

    func testNothingIsSentUntilAServiceKeyAndLibraryAreChosen() async throws {
        let service = service()
        var reply = await service.suggest(request, for: library)
        XCTAssertNil(reply)
        try await service.setKind(.openRouter)
        try await service.replaceKey(with: "sk-or-test")
        try await service.loadModels()
        reply = await service.suggest(request, for: library)
        XCTAssertNil(reply)
        var sent = await sentCount()
        XCTAssertEqual(sent, 0)
        try service.setOn(true, for: library)
        reply = await service.suggest(request, for: library)
        XCTAssertEqual(reply, " stop here")
        reply = await service.suggest(request, for: UUID())
        XCTAssertNil(reply)
        sent = await sentCount()
        XCTAssertEqual(sent, 1)
    }

    func testRequestHoldsOnlyTheSurroundingTextAndKeepsTheKeyOutOfTheBodyAndSettings() async throws {
        let service = try await ready()
        _ = await service.suggest(request, for: library)
        let requests = await router.requests
        XCTAssertNil(requests.first?.value(forHTTPHeaderField: "Authorization"), "The model list is public")
        let sent = try XCTUnwrap(requests.last)
        XCTAssertEqual(sent.url?.absoluteString, "https://openrouter.ai/api/v1/chat/completions")
        XCTAssertEqual(sent.value(forHTTPHeaderField: "Authorization"), "Bearer sk-or-test")
        let data = try XCTUnwrap(sent.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "anthropic/claude-haiku-5.5")
        XCTAssertEqual((body["messages"] as? [[String: String]])?.last?["content"], "<doc>If they differ,<gap/></doc>")
        XCTAssertEqual((body["provider"] as? [String: String])?["data_collection"], "deny")
        XCTAssertEqual((body["reasoning"] as? [String: Bool])?["enabled"], false)
        let saved = try String(contentsOf: folder.appendingPathComponent("suggestions.json"), encoding: .utf8)
        for text in [saved, String(decoding: data, as: UTF8.self)] { XCTAssertFalse(text.contains("sk-or-test")) }
        XCTAssertFalse(saved.contains("differ"))
    }

    func testVoiceOptInPersistsIndependentlyOfSuggestions() async throws {
        let service = try await ready()
        try service.setOn(false, for: library)
        XCTAssertFalse(service.voiceEnabled)
        let blocked = try VoiceEdit(note: "Note", selection: NSRange(location: 0, length: 0), transcript: "Add title")
        do {
            _ = try await service.voiceEdit(blocked, for: library) { true }
            XCTFail("Sent without enabling voice editing")
        } catch is CancellationError {}
        try service.setVoiceEnabled(true)
        XCTAssertTrue(self.service().voiceEnabled)
        try service.setVoiceInstructions("Use checklists.")
        XCTAssertEqual(self.service().voiceInstructions, "Use checklists.")
        let edit = try VoiceEdit(note: "One note", selection: NSRange(location: 0, length: 0), transcript: "Add a title")
        do {
            _ = try await service.voiceEdit(edit, for: library) { false }
            XCTFail("Sent after consent was withdrawn")
        } catch is CancellationError {}
        let count = await sentCount()
        XCTAssertEqual(count, 0)
        _ = try await service.voiceEdit(edit, for: library) { true }
        XCTAssertFalse(service.isOn(for: library))
        let requests = await router.requests
        let data = try XCTUnwrap(requests.last?.httpBody)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertEqual(messages.first?["content"], VoiceEdit.system(instructions: "Use checklists."))
        try service.setVoiceInstructions(" ")
        XCTAssertEqual(self.service().voiceInstructions, VoiceEdit.defaultInstructions)
        XCTAssertEqual(messages.last?["content"], edit.prompt)
        try await service.setKind(.codex)
        try await service.setKind(.openRouter)
        XCTAssertFalse(service.voiceEnabled)
        XCTAssertEqual((body["provider"] as? [String: String])?["data_collection"], "deny")
    }

    func testRoutingChoiceIsSentAndRemembered() async throws {
        let service = try await ready()
        func provider() async throws -> [String: String] {
            _ = await service.suggest(request, for: library)
            let last = await router.requests.last
            let data = try XCTUnwrap(last?.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            return try XCTUnwrap(body["provider"] as? [String: String])
        }
        XCTAssertEqual(service.routing, .speed)
        var sent = try await provider()
        XCTAssertEqual(sent, ["data_collection": "deny", "sort": "latency"])
        try service.setRouting(.balanced)
        sent = try await provider()
        XCTAssertEqual(sent, ["data_collection": "deny"], "OpenRouter balances when no order is given")
        XCTAssertEqual(self.service().routing, .balanced)
    }

    func testModelListSkipsModelsThatCannotSuggest() async throws {
        let service = try await ready()
        XCTAssertEqual(service.models.map(\.id), ["anthropic/claude-haiku-5.5", "a/thinker", "a/plain"])
        XCTAssertEqual(service.models[1].reasoning, .effort("low"))
        XCTAssertNil(service.models[1].dollarsPerThousand)
        XCTAssertNil(service.models[2].reasoning)
        XCTAssertNil(service.models[2].dollarsPerThousand)
        XCTAssertEqual(try XCTUnwrap(service.models[0].dollarsPerThousand), 0.08, accuracy: 0.0001)
    }

    func testSettingsSurviveRelaunchAndAReplacedFolderStartsOff() async throws {
        let first = try await ready()
        try first.setModel(first.models[2])
        let second = service()
        XCTAssertTrue(second.isEnabled(for: library))
        XCTAssertEqual(second.model?.id, "a/plain")
        root = LibraryRootIdentity(systemNumber: 1, fileNumber: 99)
        XCTAssertFalse(second.isEnabled(for: library))
        let reply = await second.suggest(request, for: library)
        XCTAssertNil(reply)
        root = LibraryRootIdentity(systemNumber: 1, fileNumber: 2)
        second.revoke(for: library)
        XCTAssertFalse(service().isOn(for: library))
    }

    func testDamagedSettingsStartOff() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: folder.appendingPathComponent("suggestions.json"))
        XCTAssertNil(service().kind)
    }

    func testProblemsPauseRequestsUntilSettingsChange() async throws {
        let expected: [(Int, String, SuggestionError)] = [
            (401, "{}", .key), (402, "{}", .credits), (429, "{}", .busy), (503, "{}", .unavailable), (400, "{}", .model),
            (403, #"{"error":{"code":403,"message":"Key limit exceeded"}}"#, .credits),
            (403, #"{"error":{"code":403,"message":"Rate limit exceeded"}}"#, .busy),
            (404, #"{"error":{"code":404,"message":"No endpoints found matching your data policy"}}"#, .privacy),
            (403, #"{"error":{"code":403,"message":"Region not supported"}}"#, .notAllowed),
            (200, #"{"choices":[{"message":{"content":"<fill> x</fill>"},"finish_reason":"error","error":{"code":502,"message":"Gone"}}]}"#, .unavailable),
            (200, #"{"choices":[{"message":{"content":"<fill> x</fill>"},"finish_reason":"error"}]}"#, .unavailable),
            (200, #"{"error":{"code":429,"message":"Upstream"}}"#, .busy)
        ]
        let service = try await ready()
        for (status, reply, problem) in expected {
            await router.set(status: status, reply: reply)
            let before = await sentCount()
            _ = await service.suggest(request, for: library)
            XCTAssertEqual(service.problem, problem)
            _ = await service.suggest(request, for: library)
            let after = await sentCount()
            XCTAssertEqual(after, before + 1, "A failing service must not be asked on every pause")
            try await service.replaceKey(with: "sk-or-new")
            XCTAssertNil(service.problem)
        }
    }

    func testDisablingServiceCancelsVoiceRequestInFlight() async throws {
        let service = try await ready()
        try service.setVoiceEnabled(true)
        let edit = try VoiceEdit(note: "Note", selection: NSRange(location: 0, length: 0), transcript: "Add title")
        await router.intercept { @MainActor in
            try? await service.setKind(nil)
            XCTAssertTrue(Task.isCancelled)
        }
        do {
            _ = try await service.voiceEdit(edit, for: library) { true }
            XCTFail("Used a reply after the service was disabled")
        } catch is CancellationError {}
        let count = await sentCount()
        XCTAssertEqual(count, 1)
    }

    func testTurningALibraryOffDropsTheReplyInFlight() async throws {
        let service = try await ready()
        let library = library
        await router.intercept { @MainActor in try? service.setOn(false, for: library) }
        let reply = await service.suggest(request, for: library)
        XCTAssertNil(reply)
        XCTAssertNil(service.problem)
    }

    func testChangesWhileKeychainLoadsStopTheRequest() async throws {
        let library = library
        for change in ["library", "folder", "service", "note"] {
            let service = try await ready()
            var noteAllowed = true
            let sent = await sentCount()
            await keys.intercept { @MainActor [weak self] in
                switch change {
                case "library": try? service.setOn(false, for: library)
                case "folder": self?.root = LibraryRootIdentity(systemNumber: 1, fileNumber: 50)
                case "service": try? await service.setKind(nil)
                default: noteAllowed = false
                }
            }
            let reply = await service.suggest(request, for: library) { noteAllowed }
            XCTAssertNil(reply)
            let after = await sentCount()
            XCTAssertEqual(after, sent, change)
            XCTAssertNil(service.problem)
            await keys.intercept {}
            root = LibraryRootIdentity(systemNumber: 1, fileNumber: 2)
        }
    }

    func testARefusalDoesNotPauseSuggestions() async throws {
        let service = try await ready()
        await router.set(status: 403, reply: #"{"error":{"code":403,"message":"Declined","metadata":{"error_type":"refusal"}}}"#)
        let reply = await service.suggest(request, for: library)
        XCTAssertNil(reply)
        XCTAssertNil(service.problem)
    }

    func testConnectionTestNeedsAUsableAnswer() async throws {
        let service = try await ready()
        try await service.test()
        await router.set(status: 200, reply: #"{"choices":[{"message":{"content":""},"finish_reason":"length"}]}"#)
        do {
            try await service.test()
            XCTFail("An empty answer passed")
        } catch { XCTAssertEqual(error as? SuggestionError, .noAnswer) }
        XCTAssertEqual(service.problem, .noAnswer)
    }

    func testKeychainAndSettingsAgreeWhenEitherFails() async throws {
        let service = try await ready()
        await keys.fail()
        do {
            try await service.replaceKey(with: nil)
            XCTFail("Removed without Keychain")
        } catch { XCTAssertEqual(error as? SuggestionError, .keychain) }
        XCTAssertTrue(service.hasKey, "Remove Key stays available")
        await keys.fail(false)

        // A folder in place of the settings file makes every save fail.
        let file = folder.appendingPathComponent("suggestions.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file.appendingPathComponent("x"), withIntermediateDirectories: true)
        do {
            try await service.replaceKey(with: nil)
            XCTFail("Removed without saving")
        } catch { XCTAssertEqual(error as? SuggestionError, .storage) }
        var saved = await keys.key
        XCTAssertEqual(saved, "sk-or-test")
        XCTAssertTrue(service.hasKey)

        let fresh = self.service()
        do {
            try await fresh.replaceKey(with: "sk-or-new")
            XCTFail("Saved a key without its settings")
        } catch { XCTAssertEqual(error as? SuggestionError, .storage) }
        saved = await keys.key
        XCTAssertNil(saved)
        XCTAssertFalse(fresh.hasKey)
    }

    func testTurningSuggestionsOffStopsARequestAlreadyUnderWay() async throws {
        let provider = Endless()
        let service = SuggestionService(stateURL: folder.appendingPathComponent("state.json"), keys: keys, external: [.claude: provider],
                                        registeredRoot: { [weak self] _ in self?.root }, liveRoot: { [weak self] _ in self?.root },
                                        client: OpenRouterClient { [router] in await router.send($0) })
        let changes: [@MainActor () async throws -> Void] = [
            { [library] in try service.setOn(false, for: library) }, { try await service.setKind(nil) }
        ]
        for (index, change) in changes.enumerated() {
            try await service.setKind(.claude)
            try service.setOn(true, for: library)
            let asking = Task { await service.suggest(request, for: library) }
            for _ in 0..<200 where await provider.started == index { try await Task.sleep(for: .milliseconds(5)) }
            let start = ContinuousClock.now
            try await change()
            let answer = await asking.value
            XCTAssertNil(answer)
            XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
            let cancelled = await provider.cancelled
            XCTAssertEqual(cancelled, index + 1)
            XCTAssertNil(service.problem)
        }
    }

    func testTurningOnAMissingLibraryExplainsTheFolder() {
        let service = SuggestionService(stateURL: folder.appendingPathComponent("state.json"), keys: keys,
                                        registeredRoot: { [weak self] _ in self?.root }, liveRoot: { _ in nil },
                                        client: OpenRouterClient { [router] in await router.send($0) })
        XCTAssertThrowsError(try service.setOn(true, for: library)) { XCTAssertEqual($0 as? SuggestionError, .folder) }
    }

    func testTurningSuggestionsOffBeforeAHelperStartsLeavesItAlone() async throws {
        let provider = Endless()
        let service = SuggestionService(stateURL: folder.appendingPathComponent("state.json"), keys: keys, external: [.claude: provider],
                                        registeredRoot: { [weak self] _ in self?.root }, liveRoot: { [weak self] _ in self?.root },
                                        client: OpenRouterClient { [router] in await router.send($0) })
        try await service.setKind(.claude)
        try service.setOn(true, for: library)
        service.prepare(for: library)
        try service.setOn(false, for: library)
        try await Task.sleep(for: .milliseconds(50))
        var prepared = await provider.prepared
        XCTAssertEqual(prepared, 0)
        try service.setOn(true, for: library)
        service.prepare(for: library)
        for _ in 0..<200 where await provider.prepared == 0 { try await Task.sleep(for: .milliseconds(5)) }
        prepared = await provider.prepared
        XCTAssertEqual(prepared, 1)
    }

    func testAKeyRemovedElsewhereCanBePastedAgain() async throws {
        let service = try await ready()
        await keys.remove()
        _ = await service.suggest(request, for: library)
        XCTAssertFalse(service.hasKey)
    }

    func testRejectedKeysAreNotSaved() async throws {
        let service = service()
        for bad in ["", "two words", "ключ", String(repeating: "a", count: 600)] {
            do {
                try await service.replaceKey(with: bad)
                XCTFail("Accepted \(bad)")
            } catch { XCTAssertEqual(error as? SuggestionError, .key) }
        }
        await keys.fail()
        do {
            try await service.replaceKey(with: "sk-or-test")
            XCTFail("Saved without Keychain")
        } catch { XCTAssertEqual(error as? SuggestionError, .keychain) }
        XCTAssertFalse(service.hasKey)
    }
}
