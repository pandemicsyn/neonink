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

private struct VoiceChangeProbe: SuggestionProvider, VoiceEditProvider {
    let change: @MainActor @Sendable () throws -> Void
    func reply(to _: SuggestionRequest, allowed _: @escaping @MainActor () -> Bool) async throws -> String { "" }
    func edit(_ prompt: String, system: String, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        try await change()
        guard await allowed() else { throw CancellationError() }
        return "Done"
    }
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

    func testInstructionOverridesPersistIndependentlyOfStyleAndAccess() throws {
        let initial = service()
        try initial.setVoiceInstructions("Keep headings.")
        var instructions = service().writingInstructions
        XCTAssertEqual(instructions, WritingInstructions())
        instructions.general = "Prefer the project index."
        instructions.ask = "Cite the title."
        instructions.voice = "Make a checklist."
        try initial.saveInstructions(instructions)
        let restored = service()
        XCTAssertEqual(restored.writingInstructions, instructions)
        XCTAssertFalse(restored.voiceEnabled)
        XCTAssertFalse(restored.voiceUsesTools)
        XCTAssertEqual(restored.voiceInstructions, "Keep headings.")
        XCTAssertEqual(instructions.chatPrompt, "Prefer the project index.\n\nCite the title.")
        let single = instructions.voicePrompt(style: restored.voiceInstructions, tools: false)
        XCTAssertTrue(single.hasPrefix("Make a checklist."))
        XCTAssertTrue(single.contains("Keep headings."))
        XCTAssertTrue(single.contains("Return ONLY JSON"))
        XCTAssertFalse(single.contains("Prefer the project index."))
        let agent = instructions.voicePrompt(style: restored.voiceInstructions, tools: true)
        XCTAssertTrue(agent.hasPrefix("Prefer the project index.\n\nMake a checklist."))
        XCTAssertTrue(agent.contains("completedElsewhere"))
        XCTAssertFalse(agent.contains("Cite the title."))
        instructions.ask = WritingInstructions.askDefault
        try restored.saveInstructions(instructions)
        XCTAssertEqual(service().writingInstructions, instructions)
        for invalid in ["   ", "bad\0text", String(repeating: "🌙", count: 3001)] {
            var draft = instructions
            draft.voice = invalid
            XCTAssertThrowsError(try restored.saveInstructions(draft))
            XCTAssertEqual(service().writingInstructions, instructions)
        }
    }

    func testEditingInstructionsPreservesAutocompletePause() async throws {
        let service = try await ready()
        await router.set(status: 429, reply: "{}")
        _ = await service.suggest(request, for: library)
        let reason = try XCTUnwrap(service.problem)
        var draft = service.writingInstructions
        draft.voice = "Preserve lists."
        try service.saveInstructions(draft)
        XCTAssertEqual(service.problem, reason)
        _ = await service.suggest(request, for: library)
        let sent = await sentCount()
        XCTAssertEqual(sent, 1)
    }

    func testOnlyRelevantInstructionChangesCancelVoice() async throws {
        let edit = try VoiceEdit(note: "One", selection: NSRange(location: 0, length: 0), transcript: "Title")
        for tools in [false, true] {
            for section in ["ask", "general", "voice"] {
                let service = service()
                let provider = VoiceChangeProbe { [weak service] in
                    guard let service else { return }
                    var draft = service.writingInstructions
                    switch section {
                    case "ask": draft.ask += "!"
                    case "general": draft.general += "!"
                    default: draft.voice += "!"
                    }
                    try service.saveInstructions(draft)
                }
                service.alternateTools = ["sonnet": provider]
                try service.configureVoice(WritingChoice(kind: .claude, tool: "sonnet"), instructions: "", tools: tools)
                let shouldCancel = section == "voice" || (section == "general" && tools)
                do {
                    let reply = try await service.voiceEdit(edit, for: library, agent: tools ? provider : nil) { true }
                    XCTAssertFalse(shouldCancel)
                    XCTAssertEqual(reply, "Done")
                } catch is CancellationError {
                    XCTAssertTrue(shouldCancel)
                }
            }
        }
    }

    func testRouterToolsRequireConsentForAnUnsupportedOrLegacyVoiceChoice() async throws {
        let initial = try await ready()
        var model = try XCTUnwrap(initial.model)
        model.supportsTools = false
        try initial.configureVoice(WritingChoice(kind: .openRouter, model: model), instructions: "", tools: true)
        XCTAssertFalse(initial.routerToolsPreference)
        try await initial.loadModels()
        XCTAssertFalse(initial.voiceUsesTools)
        try editSavedSettings { $0.removeValue(forKey: "routerVoiceTools"); $0["voiceUsesTools"] = true }
        XCTAssertFalse(service().routerToolsPreference)
        XCTAssertFalse(service().voiceUsesTools)
    }

    func testRouterAgentRechecksAccessAfterKeychainAndAggregatesUsage() async throws {
        let service = try await utilityService()
        let choice = try XCTUnwrap(service.utilityConfiguration?.choice)
        let body = try JSONEncoder().encode(["model": try XCTUnwrap(choice.model?.id)])
        var current = true
        await keys.intercept { @MainActor in current = false }
        do {
            _ = try await service.agentExchange(body, choice: choice, revision: service.keyRevision, voice: false) { current }
            XCTFail("Sent after revocation")
        } catch is CancellationError {}
        let count = await sentCount()
        XCTAssertEqual(count, 0)
        let meter = RequestMeter()
        await router.set(status: 200, reply: #"{"choices":[{"finish_reason":"stop"}],"usage":{"total_tokens":5,"cost":0.25}}"#)
        try await RequestMeter.$current.withValue(meter) {
            for _ in 0..<2 {
                _ = try await service.agentExchange(body, choice: choice, revision: service.keyRevision, voice: true) { true }
            }
        }
        let reading = meter.reading.withLock { $0 }
        XCTAssertEqual(reading.tokens, 10)
        XCTAssertEqual(reading.dollars, 0.5)
    }

    func testVoiceAgentDefaultsOnAndRemembersOptOut() async throws {
        let initial = try await ready()
        XCTAssertFalse(initial.voiceUsesTools)
        let choice = WritingChoice(kind: .claude, tool: "sonnet")
        initial.alternateTools = ["sonnet": WritingToolSpy()]
        XCTAssertTrue(initial.voiceToolsPreference)
        try initial.configureVoice(choice, instructions: "")
        XCTAssertTrue(service().voiceUsesTools)
        try initial.configureVoice(choice, instructions: "", tools: false)
        XCTAssertFalse(service().voiceToolsPreference)
        try initial.configureVoice(choice, instructions: "")
        XCTAssertFalse(initial.voiceUsesTools)
        try initial.configureVoice(WritingChoice(kind: .openRouter, model: try XCTUnwrap(initial.model)), instructions: "", tools: true)
        XCTAssertTrue(initial.voiceUsesTools)
        XCTAssertTrue(service().voiceUsesTools)
    }

    func testAlternateToolsStopOnlyAfterTheirLastFeatureIsDisabled() async throws {
        let service = service()
        let claude = WritingToolSpy()
        let codex = WritingToolSpy()
        service.alternateTools = ["sonnet": claude, "gpt-6-sol": codex]
        let sonnet = WritingChoice(kind: .claude, tool: "sonnet")
        try service.configureAutocomplete(sonnet, libraries: [library])
        try service.configureVoice(WritingChoice(kind: .codex, tool: "gpt-6-sol"), instructions: "", tools: false)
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
        try initial.configureVoice(voice, instructions: "Keep headings.", tools: false)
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
        var overrides = service.writingInstructions
        overrides.voice = "Keep the original tense."
        try service.saveInstructions(overrides)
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
        XCTAssertEqual(messages.first?["content"], self.service().writingInstructions.voicePrompt(style: "Use checklists.", tools: false))
        XCTAssertTrue(messages.first?["content"]?.hasPrefix("Keep the original tense.") == true)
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

    func testConfirmingTheSameAccountResumesAutocompleteAfterSignIn() async throws {
        actor Account: SuggestionProvider {
            var signedIn = false
            func signIn() { signedIn = true }
            func reply(to _: SuggestionRequest, allowed _: @escaping @MainActor () -> Bool) async throws -> String {
                guard signedIn else { throw SuggestionError.unverifiedClaudePlan }
                return "<fill> stop here</fill>"
            }
        }
        let provider = Account()
        let service = SuggestionService(stateURL: folder.appendingPathComponent("state.json"), keys: keys, external: [.claude: provider],
                                        registeredRoot: { [weak self] _ in self?.root }, liveRoot: { [weak self] _ in self?.root },
                                        client: OpenRouterClient { [router] in await router.send($0) })
        let choice = WritingChoice(kind: .claude)
        try service.configureAutocomplete(choice, libraries: [library])
        _ = await service.suggest(request, for: library)
        XCTAssertEqual(service.problem, .unverifiedClaudePlan)
        await provider.signIn()
        try service.configureAutocomplete(choice, libraries: [library])
        XCTAssertNil(service.problem)
        let answer = await service.suggest(request, for: library)
        XCTAssertNotNil(answer)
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

extension SuggestionServiceTests {
    private var transformation: UtilityRequest { .transform(instruction: "Make a checklist", text: "Pack the tent") }

    private func utilityService() async throws -> SuggestionService {
        let service = service()
        try await service.replaceKey(with: "test-key")
        try await service.loadModels(selectDefault: false)
        try service.configureUtility(WritingChoice(kind: .openRouter, model: service.models.first), libraries: [library])
        return service
    }

    func testUtilityNeverInheritsExistingWritingPermissions() async throws {
        let original = try await ready()
        try original.setVoiceEnabled(true)
        let restored = service()
        XCTAssertNil(restored.utilityConfiguration)
        XCTAssertTrue(restored.utilityLibraries.isEmpty)
        XCTAssertFalse(restored.allowsUtility(in: library))
        let choice = try XCTUnwrap(restored.autocomplete)
        XCTAssertThrowsError(try restored.configureUtility(choice, libraries: []))
        XCTAssertThrowsError(try restored.configureUtility(WritingChoice(kind: .openRouter), libraries: [library]))
        try restored.configureUtility(choice, libraries: [library])
        let enabled = service()
        XCTAssertEqual(enabled.utilityConfiguration?.libraryIDs, [library])
        XCTAssertEqual(enabled.utilityConfiguration?.serviceName, "OpenRouter")
        XCTAssertEqual(enabled.utilityConfiguration?.modelName, choice.name)
        try enabled.pauseUtility()
        XCTAssertNil(service().utilityConfiguration)
        XCTAssertTrue(enabled.isEnabled(for: library))
        XCTAssertTrue(enabled.voiceEnabled)
        try editSavedSettings { $0["utility"] = ["choice": ["kind": "future"], "enabled": true] }
        let damaged = service()
        XCTAssertNil(damaged.utilityConfiguration)
        XCTAssertTrue(damaged.voiceEnabled)
        XCTAssertTrue(damaged.isEnabled(for: library))
        let count = await sentCount()
        XCTAssertEqual(count, 0)
    }

    func testUtilitySendsOnlyApprovedTextAndAccountsForRequests() async throws {
        let service = try await utilityService()
        let usage = UsageHistory(stateURL: folder.appendingPathComponent("state.json"))
        service.usage = usage
        try service.setVoiceInstructions("Private vocabulary")
        XCTAssertNil(service.autocomplete)
        XCTAssertFalse(service.voiceEnabled)
        let config = try XCTUnwrap(service.utilityConfiguration)
        await router.set(status: 200, reply: #"{"choices":[{"message":{"content":"  **Rain** [2]\n"},"finish_reason":"stop"}],"usage":{"total_tokens":42,"cost":0.001}}"#)
        let ask = UtilityRequest.ask(question: "Weather?", excerpts: ["Open [2]", "Rain"], followUp: "On Sunday")
        for request in [ask, transformation] {
            let reply = try await service.runUtility(request, configuration: config, libraries: [library]) { true }
            XCTAssertEqual(reply, request == ask ? "**Rain** [2]" : "  **Rain** [2]")
            let sent = await router.requests.last
            let data = try XCTUnwrap(sent?.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(body["tools"])
            XCTAssertEqual(body["max_tokens"] as? Int, request.tokens)
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("Private vocabulary"))
            let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
            XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
            let payload = try XCTUnwrap(messages.last?["content"])
            let json = try JSONSerialization.jsonObject(with: Data(payload.utf8))
            if request == ask {
                let value = try XCTUnwrap(json as? [String: Any])
                XCTAssertEqual(Set(value.keys), ["question", "excerpts", "followUp"])
                XCTAssertEqual(value["excerpts"] as? [[String: String]], [["label": "[1]", "text": "Open [2]"], ["label": "[2]", "text": "Rain"]])
                XCTAssertEqual(value["followUp"] as? String, "On Sunday")
                XCTAssertTrue(request.system.contains("Cite"))
            } else {
                XCTAssertEqual(json as? [String: String], ["instruction": "Make a checklist", "text": "Pack the tent"])
            }
        }
        let rows = await usage.rows(from: .now, through: .now)
        XCTAssertEqual(rows.first { $0.metric == .utility }?.value, 2)
        XCTAssertEqual(rows.first { $0.metric == .tokens }?.value, 84)
        XCTAssertEqual(rows.first { $0.metric == .nanoDollars }?.value, 2_000_000)
        XCTAssertFalse(rows.contains { $0.metric == .voice || $0.metric == .suggestions })
    }

    func testUtilityBudgetsAndIncompleteAnswers() async throws {
        let long = String(repeating: "🌧", count: 16000)
        let maximum = String(repeating: "🌧", count: 2000)
        let transform = UtilityRequest.transform(instruction: "Format", text: maximum)
        XCTAssertNoThrow(try transform.prompt())
        XCTAssertGreaterThanOrEqual(transform.tokens, maximum.utf8.count)
        XCTAssertThrowsError(try UtilityRequest.transform(instruction: "Format", text: maximum + "a").prompt())
        XCTAssertThrowsError(try UtilityRequest.ask(question: "?", excerpts: [long, "a"]).prompt())
        XCTAssertThrowsError(try UtilityRequest.ask(question: "?", excerpts: [], followUp: "Earlier").prompt())
        XCTAssertThrowsError(try UtilityRequest.ask(question: "?", excerpts: ["a"], followUp: long).prompt())
        XCTAssertThrowsError(try UtilityRequest.ask(question: "?", excerpts: Array(repeating: "a", count: 33)).prompt())
        XCTAssertThrowsError(try UtilityRequest.transform(instruction: long, text: "ok").prompt())
        for invalid in ["", " \n", "a\0b", long + "a"] {
            XCTAssertThrowsError(try transformation.response(invalid))
        }
        let service = try await utilityService()
        let config = try XCTUnwrap(service.utilityConfiguration)
        for reason in ["", #","finish_reason":null"#, #","finish_reason":"length""#] {
            await router.set(status: 200, reply: #"{"choices":[{"message":{"content":"Partial"}\#(reason)}]}"#)
            do {
                _ = try await service.runUtility(transformation, configuration: config, libraries: [library]) { true }
                XCTFail("Returned a truncated reply")
            } catch UtilityRequest.Failure.response {}
        }
    }

    func testUtilityRechecksPreviewAndRootAfterKeychain() async throws {
        let service = try await utilityService()
        let preview = try XCTUnwrap(service.utilityConfiguration)
        var current = true
        await keys.intercept { @MainActor in current = false }
        do {
            _ = try await service.runUtility(transformation, configuration: preview, libraries: [library]) { current }
            XCTFail("Sent stale text")
        } catch is CancellationError {}
        await keys.intercept { @MainActor [weak self] in self?.root = LibraryRootIdentity(systemNumber: 1, fileNumber: 3) }
        do {
            _ = try await service.runUtility(transformation, configuration: preview, libraries: [library]) { true }
            XCTFail("Sent after the folder changed")
        } catch is CancellationError {}
        XCTAssertNil(service.utilityConfiguration)
        XCTAssertFalse(service.allowsUtility(in: library))
        let count = await sentCount()
        XCTAssertEqual(count, 0)
    }

    func testUtilityRevocationCancelsAndInvalidatesOldPreviews() async throws {
        let service = try await utilityService()
        let preview = try XCTUnwrap(service.utilityConfiguration)
        let id = library
        await router.intercept { @MainActor in
            service.revoke(for: id)
            XCTAssertTrue(Task.isCancelled)
        }
        do {
            _ = try await service.runUtility(transformation, configuration: preview, libraries: [id]) { true }
            XCTFail("Accepted a revoked reply")
        } catch is CancellationError {}
        XCTAssertNil(service.utilityConfiguration)
        try service.configureUtility(try XCTUnwrap(service.utilityChoice), libraries: [id])
        XCTAssertNotEqual(service.utilityConfiguration, preview)
        do {
            _ = try await service.runUtility(transformation, configuration: preview, libraries: [id]) { true }
            XCTFail("Accepted a preview with an old grant")
        } catch UtilityRequest.Failure.access {}
    }

    func testUtilityRejectsMissingAndRevokedKeys() async throws {
        for removed in [true, false] {
            let service = try await utilityService()
            let preview = try XCTUnwrap(service.utilityConfiguration)
            if removed { await keys.remove() }
            await router.set(status: 401, reply: "{}")
            do {
                _ = try await service.runUtility(transformation, configuration: preview, libraries: [library]) { true }
                XCTFail("Accepted a missing or revoked key")
            } catch SuggestionError.key {}
            XCTAssertNil(service.utilityConfiguration)
            XCTAssertEqual(service.keyRejected, !removed)
            XCTAssertEqual(service.hasKey, !removed)
            try await service.replaceKey(with: "replacement")
            XCTAssertNil(service.utilityConfiguration)
        }
        let count = await sentCount()
        XCTAssertEqual(count, 1)
    }
}

private actor UtilityTool: SuggestionProvider, UtilityProvider {
    var timeouts: [Duration] = []
    var failure: SuggestionError?
    func fail(_ error: SuggestionError) { failure = error }
    var inputs: [(String, String)] = []
    func reply(to _: SuggestionRequest, allowed _: @escaping @MainActor () -> Bool) async throws -> String {
        XCTFail("Utility must not use autocomplete")
        return ""
    }

    func complete(_ prompt: String, system: String, within timeout: Duration, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        if let failure { throw failure }
        timeouts.append(timeout)
        guard await allowed() else { throw CancellationError() }
        inputs.append((prompt, system))
        if inputs.count == 1 { try await Task.sleep(for: .seconds(10)) }
        return "A full sentence. Another sentence."
    }
}

extension SuggestionServiceTests {
    func testUtilitySupersedesAnIsolatedHelperRequest() async throws {
        let service = service()
        let tool = UtilityTool()
        service.alternateTools["sonnet"] = tool
        try service.configureVoice(WritingChoice(kind: .claude, tool: "sonnet"), instructions: "Secret instructions")
        try service.configureUtility(WritingChoice(kind: .claude, tool: "sonnet"), libraries: [library])
        let preview = try XCTUnwrap(service.utilityConfiguration)
        let first = Task { try await service.runUtility(transformation, configuration: preview, libraries: [library]) { true } }
        for _ in 0..<200 where await tool.inputs.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        let started = await tool.inputs.count
        XCTAssertEqual(started, 1)
        let ask = UtilityRequest.ask(question: "When?", excerpts: ["Sunday"])
        let reply = try await service.runUtility(ask, configuration: preview, libraries: [library]) { true }
        XCTAssertEqual(reply, "A full sentence. Another sentence.")
        do {
            _ = try await first.value
            XCTFail("Returned a superseded reply")
        } catch is CancellationError {}
        let inputs = await tool.inputs
        let deadlines = await tool.timeouts
        XCTAssertEqual(deadlines, [.seconds(300), .seconds(150)])
        XCTAssertEqual(inputs.map { $0.1 }, [transformation.system, ask.system])
        XCTAssertFalse(inputs.last?.0.contains("tent") == true)
        XCTAssertFalse(inputs.last?.0.contains("followUp") == true)
        XCTAssertTrue(service.voiceEnabled)
    }
}

extension SuggestionServiceTests {
    func testUtilityPreservesMarkdownIndentationAndHardBreaks() throws {
        for text in ["    - Pack the tent  \n    - Pack the poles", "    let a = 1\r\n    print(a)  "] {
            XCTAssertEqual(try transformation.response(" \n\r\n" + text + "\r\n  "), text)
        }
    }

    func testUtilityThinkingAllowanceAndTimeoutBeforeDispatch() async throws {
        let service = try await utilityService()
        let thinker = try XCTUnwrap(service.models.first { $0.id == "a/thinker" })
        try service.configureUtility(WritingChoice(kind: .openRouter, model: thinker), libraries: [library])
        let preview = try XCTUnwrap(service.utilityConfiguration)
        let text = String(repeating: "a", count: UtilityRequest.transformTextLimit)
        do {
            _ = try await service.runUtility(.transform(instruction: "Clean", text: text + "!"), configuration: preview, libraries: [library]) { true }
            XCTFail("Sent oversized text")
        } catch UtilityRequest.Failure.transformTooLong {}
        let count = await sentCount()
        XCTAssertEqual(count, 0)
        await router.set(status: 200, reply: #"{"choices":[{"message":{"content":"Answer"},"finish_reason":"stop"}]}"#)
        let ask = UtilityRequest.ask(question: "When?", excerpts: ["Friday"])
        for request in [ask, .transform(instruction: "Clean", text: text)] {
            _ = try await service.runUtility(request, configuration: preview, libraries: [library]) { true }
            let sent = await router.requests.last
            let data = try XCTUnwrap(sent?.httpBody)
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(body["max_tokens"] as? Int, request == ask ? 4096 : 10240)
            XCTAssertEqual(sent?.timeoutInterval, request == ask ? 150 : 300)
        }
    }

    func testUtilityCatalogRefreshKeepsPreviewAndInFlightRequest() async throws {
        let service = service()
        try await service.replaceKey(with: "test")
        let stale = SuggestionModel(id: "a/plain", name: "Old", reasoning: nil, promptPrice: 1, completionPrice: 1)
        let choice = WritingChoice(kind: .openRouter, model: stale)
        try service.configureUtility(choice, libraries: [library])
        let preview = try XCTUnwrap(service.utilityConfiguration)
        await router.set(status: 200, reply: #"{"choices":[{"message":{"content":"Done"},"finish_reason":"stop"}]}"#)
        await router.intercept { @MainActor in
            try? await service.loadModels(selectDefault: false)
            XCTAssertFalse(Task.isCancelled)
        }
        for _ in 0..<2 {
            let result = try await service.runUtility(transformation, configuration: preview, libraries: [library]) { true }
            XCTAssertEqual(result, "Done")
            XCTAssertEqual(service.utilityConfiguration, preview)
            XCTAssertEqual(service.utilityConfiguration?.modelName, "Plain")
        }
        let id = library
        await router.intercept { @MainActor in
            var changed = choice
            changed.routing = .balanced
            try? service.configureUtility(changed, libraries: [id])
            XCTAssertTrue(Task.isCancelled)
        }
        do {
            _ = try await service.runUtility(transformation, configuration: preview, libraries: [id]) { true }
            XCTFail("Accepted the wrong routing")
        } catch is CancellationError {}
        XCTAssertNotEqual(service.utilityConfiguration, preview)
    }

    func testUtilityDelistedModelStaysPausedAfterRelaunch() async throws {
        let initial = service()
        try await initial.replaceKey(with: "test")
        let missing = SuggestionModel(id: "a/removed", name: "Removed", reasoning: nil, promptPrice: nil, completionPrice: nil)
        try initial.configureUtility(WritingChoice(kind: .openRouter, model: missing), libraries: [library])
        XCTAssertNotNil(initial.utilityConfiguration)
        try await initial.loadModels(selectDefault: false)
        XCTAssertNil(initial.utilityConfiguration)
        let restored = service()
        XCTAssertNil(restored.utilityConfiguration)
        XCTAssertEqual(restored.utilityLibraries, [library])
        XCTAssertEqual(restored.utilityChoice?.model?.id, missing.id)
    }

    func testUtilityKeyErrorSurvivesFailedSettingsWrite() async throws {
        let service = try await utilityService()
        let preview = try XCTUnwrap(service.utilityConfiguration)
        await router.set(status: 401, reply: "{}")
        let file = folder.appendingPathComponent("suggestions.json")
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        do {
            _ = try await service.runUtility(transformation, configuration: preview, libraries: [library]) { true }
            XCTFail("Accepted a rejected key")
        } catch SuggestionError.key {}
        XCTAssertTrue(service.keyRejected)
        XCTAssertNil(service.utilityConfiguration)
    }

    func testUtilityErrorsNeverPromiseAutomaticRetries() async throws {
        let service = service()
        let helper = UtilityTool()
        service.alternateTools["sonnet"] = helper
        try service.configureUtility(WritingChoice(kind: .claude, tool: "sonnet"), libraries: [library])
        let preview = try XCTUnwrap(service.utilityConfiguration)
        for failure in [SuggestionError.usageLimit("Claude Code"), .busy, .unavailable] {
            await helper.fail(failure)
            do {
                _ = try await service.runUtility(transformation, configuration: preview, libraries: [library]) { true }
                XCTFail("Expected a service failure")
            } catch let failure as UtilityRequest.Failure {
                XCTAssertFalse(failure.localizedDescription.contains("resume"))
                XCTAssertTrue(failure.localizedDescription.contains("Try again") || failure.localizedDescription.contains("try again"))
            }
        }
    }
}
