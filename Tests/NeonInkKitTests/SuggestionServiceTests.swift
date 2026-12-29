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

private actor WritingToolSpy: SuggestionProvider, VoiceEditProvider {
    private(set) var stops = 0
    func stop() { stops += 1 }
    func reply(to _: SuggestionRequest, allowed _: @escaping @MainActor () -> Bool) async throws -> String { "<fill> stop here</fill>" }
    func edit(_ prompt: String, system _: String, allowed _: @escaping @MainActor () -> Bool) async throws -> String { "voice reply" }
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

    private func editSavedSettings(_ edit: (inout [String: Any]) -> Void) throws {
        let url = folder.appendingPathComponent("suggestions.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        edit(&object)
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    func testLegacyMissingKeyAndOffServicePreserveLibraryChoices() async throws {
        XCTAssertTrue(service().preselectLibraries)
        _ = try await ready()
        try editSavedSettings { $0["hasKey"] = false; $0["paused"] = nil }
        let migrated = service()
        try await migrated.replaceKey(with: "voice-key")
        XCTAssertFalse(migrated.isEnabled(for: library))
        try editSavedSettings { $0["service"] = nil; $0["paused"] = nil; $0["model"] = nil }
        let off = service()
        XCTAssertFalse(off.preselectLibraries)
        XCTAssertTrue(off.isOn(for: library))
        XCTAssertFalse(off.isOn(for: UUID()))
    }

    func testUnknownVoiceChoiceDoesNotInheritAutocompleteOrEraseGrants() async throws {
        let initial = try await ready()
        try initial.setVoiceInstructions("Keep headings.")
        try editSavedSettings { $0["voiceEnabled"] = true; $0["voiceChoice"] = ["kind": "future", "routing": "speed"] }
        let restored = service()
        XCTAssertFalse(restored.voiceEnabled)
        XCTAssertTrue(restored.isEnabled(for: library))
        XCTAssertEqual(restored.voiceInstructions, "Keep headings.")
    }

    func testCatalogRefreshUpdatesBothSavedModelsWithoutSelectingADefault() async throws {
        let initial = try await ready()
        let model = try XCTUnwrap(initial.model)
        let stale = SuggestionModel(id: model.id, name: "Old", reasoning: nil, promptPrice: nil, completionPrice: nil)
        try initial.setModel(stale)
        try initial.configureVoice(WritingChoice(kind: .openRouter, model: stale), instructions: "")
        try await initial.loadModels(selectDefault: false)
        let restored = service()
        XCTAssertEqual(restored.model, model)
        XCTAssertEqual(restored.voiceChoice?.model, model)
        XCTAssertTrue(restored.voiceEnabled)
    }

    func testAlternateToolsStopOnlyAfterTheirLastFeatureIsDisabled() async throws {
        let service = service()
        let claude = WritingToolSpy()
        let codex = WritingToolSpy()
        service.alternateTools = ["sonnet": claude, "gpt-6-sol": codex]
        let sonnet = WritingChoice(kind: .claude, tool: "sonnet")
        try service.configureAutocomplete(sonnet, libraries: [library])
        try service.configureVoice(WritingChoice(kind: .codex, tool: "gpt-6-sol"), instructions: "")
        let reply = await service.suggest(request, for: library)
        XCTAssertEqual(reply, " stop here")
        let edit = try VoiceEdit(note: "One", selection: NSRange(location: 0, length: 0), transcript: "Add title")
        let answer = try await service.voiceEdit(edit, for: library) { true }
        XCTAssertEqual(answer, "voice reply")
        try service.configureVoice(sonnet, instructions: "")
        try service.pauseAutocomplete()
        for _ in 0..<100 where await codex.stops == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let codexStops = await codex.stops
        let sharedStops = await claude.stops
        XCTAssertEqual(codexStops, 1)
        XCTAssertEqual(sharedStops, 0)
        try service.setVoiceEnabled(false)
        for _ in 0..<100 where await claude.stops == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let finalStops = await claude.stops
        XCTAssertEqual(finalStops, 1)
        try await service.setKind(.codex)
        XCTAssertEqual(service.autocomplete?.tool, "gpt-6-luna")
    }

    func testIndependentWritingModelsSurviveRelaunchAndPause() async throws {
        let initial = try await ready()
        let voice = WritingChoice(kind: .openRouter, model: try XCTUnwrap(initial.model), routing: .balanced)
        let completion = WritingChoice(kind: .openRouter, model: try XCTUnwrap(initial.models.first { $0.id == "a/thinker" }))
        try initial.configureVoice(voice, instructions: "Keep headings.")
        try initial.configureAutocomplete(completion, libraries: [library])
        let restored = service()
        XCTAssertEqual(restored.autocomplete, completion)
        XCTAssertEqual(restored.voiceChoice, voice)
        XCTAssertEqual(restored.voiceInstructions, "Keep headings.")
        _ = await restored.suggest(request, for: library)
        try restored.pauseAutocomplete()
        XCTAssertFalse(restored.isEnabled(for: library))
        XCTAssertTrue(restored.isOn(for: library))
        let edit = try VoiceEdit(note: "One", selection: NSRange(location: 0, length: 0), transcript: "Add a title")
        _ = try await restored.voiceEdit(edit, for: library) { true }
        let bodies = await router.requests.compactMap(\.httpBody)
        let models = try bodies.map { try JSONSerialization.jsonObject(with: $0) as? [String: Any] }.compactMap { $0?["model"] as? String }
        XCTAssertEqual(models, ["a/thinker", "anthropic/claude-haiku-5.5"])
        try restored.setVoiceEnabled(false)
        XCTAssertFalse(service().voiceEnabled)
        XCTAssertEqual(service().voiceChoice, voice)
        XCTAssertTrue(service().autocompletePaused)
    }

    func testLegacyVoiceOptInKeepsOriginalRecipientWhenConfiguringAutocomplete() async throws {
        let legacy = try await ready()
        try legacy.setVoiceEnabled(true)
        let original = legacy.voiceChoice
        let updated = service()
        try await updated.loadModels(selectDefault: false)
        let other = try XCTUnwrap(updated.models.first { $0.id == "a/thinker" })
        try updated.configureAutocomplete(WritingChoice(kind: .openRouter, model: other), libraries: [library])
        XCTAssertEqual(service().voiceChoice, original)
        XCTAssertTrue(service().voiceEnabled)
        try await updated.replaceKey(with: nil)
        XCTAssertFalse(updated.voiceEnabled)
        try await updated.replaceKey(with: "new-key")
        XCTAssertFalse(updated.voiceEnabled)
        XCTAssertFalse(updated.isEnabled(for: library))
        XCTAssertTrue(updated.isOn(for: library))
    }

    func testTestingADraftModelLeavesTheSavedChoiceAlone() async throws {
        let initial = try await ready()
        let saved = initial.autocomplete
        let draft = WritingChoice(kind: .openRouter, model: try XCTUnwrap(initial.models.first { $0.id == "a/thinker" }))
        try await initial.testAutocomplete(draft)
        let body = await router.requests.last?.httpBody
        let request = try JSONSerialization.jsonObject(with: XCTUnwrap(body)) as? [String: Any]
        XCTAssertEqual(request?["model"] as? String, "a/thinker")
        XCTAssertEqual(service().autocomplete, saved)
    }

    func testVoiceOnlySetupDoesNotActivateAutocomplete() async throws {
        let first = service()
        try await first.replaceKey(with: "key")
        try await first.loadModels(selectDefault: false)
        XCTAssertNil(first.model)
        try first.configureVoice(WritingChoice(kind: .openRouter, model: try XCTUnwrap(first.models.first)), instructions: "")
        XCTAssertTrue(service().voiceEnabled)
        XCTAssertNil(service().autocomplete)
        XCTAssertFalse(first.isEnabled(for: library))
        XCTAssertThrowsError(try first.configureVoice(WritingChoice(kind: .claude, tool: "invalid"), instructions: ""))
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
        try service.setVoiceEnabled(true)
        await keys.fail()
        do {
            try await service.replaceKey(with: nil)
            XCTFail("Removed without Keychain")
        } catch { XCTAssertEqual(error as? SuggestionError, .keychain) }
        XCTAssertTrue(service.hasKey, "Remove Key stays available")
        XCTAssertTrue(service.voiceEnabled)
        XCTAssertTrue(service.isEnabled(for: library))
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
