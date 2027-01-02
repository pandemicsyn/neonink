import Foundation
@testable import NeonInk
import NeonInkCore
@testable import NeonInkKit
import XCTest

private actor SetupKeys: SetupKeyStore {
    private var afterInsert: (@Sendable () async -> Void)?
    private var failRemoval = false

    func simulate(failRemoval: Bool = false, afterInsert: @escaping @Sendable () async -> Void) {
        self.failRemoval = failRemoval
        self.afterInsert = afterInsert
    }

    func insertIfAbsent(_ value: String) async -> Bool {
        guard key == nil else { return false }
        key = value
        await afterInsert?()
        return true
    }

    func removeIfMatching(_ value: String) throws -> Bool {
        if failRemoval { throw SuggestionError.keychain }
        guard key == value else { return false }
        key = nil
        return true
    }

    private var key: String?
    func load() -> String? { key }
    func replace(with key: String?) { self.key = key }
}

private struct SetupProvider: SuggestionProvider, VoiceEditProvider, UtilityProvider {
    func reply(to request: SuggestionRequest, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        XCTFail("Setup sent a suggestion request")
        throw SuggestionError.unavailable
    }

    func edit(_ prompt: String, system: String, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        XCTFail("Setup sent a voice request")
        throw SuggestionError.unavailable
    }

    func complete(_ prompt: String, system: String, within timeout: Duration, allowed: @escaping @MainActor () -> Bool) async throws -> String {
        XCTFail("Setup sent a utility request")
        throw SuggestionError.unavailable
    }
}

@MainActor
final class WritingSetupTests: XCTestCase {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let identity = LibraryRootIdentity(systemNumber: 1, fileNumber: 2)
    private let keys = SetupKeys()
    private let codex = WritingChoice(kind: .codex)
    private let claude = WritingChoice(kind: .claude)

    private var library: LibraryRecord {
        LibraryRecord(displayName: "Field Notes", rootPath: "/example", rootIdentity: identity)
    }

    private func service(live: (() -> LibraryRootIdentity?)? = nil) -> SuggestionService {
        let root = identity
        return SuggestionService(stateURL: folder.appendingPathComponent("state.json"), keys: keys,
                                 external: [.codex: SetupProvider(), .claude: SetupProvider()],
                                 registeredRoot: { _ in root }, liveRoot: { _ in if let live { return live() }; return root },
                                 client: OpenRouterClient { request in
                                     XCTAssertEqual(request.httpMethod, "GET")
                                     XCTAssertEqual(request.url?.lastPathComponent, "models")
                                     return (Data(#"{"data":[{"id":"example/model","name":"Example","architecture":{"input_modalities":["text"],"output_modalities":["text"]},"pricing":{"prompt":"0.01","completion":"0.01"}}]}"#.utf8), 200)
                                 })
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Opt in with NEONINK_TEST_SETUP_KEYCHAIN=1. A unique service and account
    /// keep this test isolated from the app and from other test processes.
    func testSetupRollbackOnlyDeletesItsOwnKeychainEntry() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["NEONINK_TEST_SETUP_KEYCHAIN"] == "1")
        let service = "app.neonink.setup-test.\(UUID().uuidString)"
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let setup = APIKeychain(service: service, label: "Neon Ink test", file: file)
        let settings = APIKeychain(service: service, label: "Neon Ink test", file: file)
        let inserted = try await setup.insertIfAbsent("example")
        guard inserted else { return XCTFail("Test service already exists") }
        addTeardownBlock { try await setup.replace(with: nil) }

        let duplicate = try await settings.insertIfAbsent("different")
        XCTAssertFalse(duplicate)
        let original = try await settings.load()
        XCTAssertEqual(original, "example")
        let removed = try await setup.removeIfMatching("example")
        XCTAssertTrue(removed)
        let empty = try await settings.load()
        XCTAssertNil(empty)

        let reinserted = try await setup.insertIfAbsent("example")
        XCTAssertTrue(reinserted)
        try await settings.replace(with: "example")
        let removedNewerKey = try await setup.removeIfMatching("example")
        XCTAssertFalse(removedNewerKey)
        let saved = try await settings.load()
        XCTAssertEqual(saved, "example")
    }

    func testManualRecheckAnnouncesEvenAnUnchangedAnswerAndDropsLateResults() {
        var draft = WritingSetupDraft()
        let first = draft.checkID
        XCTAssertNil(draft.receive(.signedOut, for: .codex, check: first))
        XCTAssertNotNil(draft.receive(.signedOut, for: .claude, check: first))
        draft.recheck()
        XCTAssertNil(draft.receive(.signedOut, for: .codex, check: draft.checkID))
        XCTAssertNil(draft.receive(.signedOut, for: .claude, check: draft.checkID))
        draft.recheck(requested: true)
        XCTAssertNil(draft.receive(.ready(models: ["haiku"]), for: .claude, check: first))
        XCTAssertNil(draft.accounts[.claude])
        XCTAssertNil(draft.receive(.signedOut, for: .codex, check: draft.checkID))
        let announcement = draft.receive(.signedOut, for: .claude, check: draft.checkID)
        XCTAssertEqual(announcement, draft.accountSummary)
    }

    func testSuggestsLunaThenSonnetThenOpenRouterOnlyWhenReady() async throws {
        let service = service()
        try await service.replaceKey(with: "example")
        var draft = WritingSetupDraft()
        draft.accounts[.claude] = .ready(models: ["haiku", "sonnet", "opus"])
        XCTAssertNil(draft.suggestedService(in: service))
        draft.accounts[.codex] = .ready(models: ["gpt-6-sol", "gpt-6-luna"])
        XCTAssertEqual(draft.suggestedService(in: service), .codex)
        XCTAssertEqual(draft.modelChoice(for: .codex, selected: nil).tool, "gpt-6-luna")
        XCTAssertEqual(draft.modelChoice(for: .claude, selected: nil).tool, "sonnet")

        draft.accounts[.codex] = .ready(models: ["gpt-6-sol"])
        XCTAssertNil(draft.modelChoice(for: .codex, selected: nil).tool)
        XCTAssertEqual(draft.suggestedService(in: service), .claude)
        draft.accounts[.claude] = .ready(models: ["haiku"])
        XCTAssertNil(draft.modelChoice(for: .claude, selected: nil).tool)
        XCTAssertEqual(draft.suggestedService(in: service), .openRouter)
        try await service.replaceKey(with: nil)
        XCTAssertNil(draft.suggestedService(in: service))
        XCTAssertTrue(draft.choices.isEmpty)
        XCTAssertEqual(draft.action, "Continue without models")
    }

    func testOpenRouterUsesOnlyDeepSeekFlashLatestAndRespectsManualSelections() async throws {
        let service = service()
        var draft = WritingSetupDraft()
        draft.accounts = [.codex: .missing, .claude: .signedOut]
        let other = try await router(service)
        let model = try XCTUnwrap(other.model)
        let latest = SuggestionModel(id: "~deepseek/deepseek-flash-latest", name: "DeepSeek: DeepSeek Flash Latest",
                                     reasoning: .off, promptPrice: 0.00000015, completionPrice: 0.0000006)
        let v4 = SuggestionModel(id: "~deepseek/deepseek-v4-flash-latest", name: "DeepSeek: DeepSeek V4 Flash Latest",
                                 reasoning: .off, promptPrice: nil, completionPrice: nil)
        XCTAssertEqual(latest.setupName, "DeepSeek Flash Latest")
        XCTAssertEqual(model.setupName, model.name)
        XCTAssertNil(draft.suggestedService(in: service))
        XCTAssertNil(draft.modelChoice(for: .openRouter, selected: nil).model)
        XCTAssertNil(draft.modelChoice(for: .openRouter, selected: nil, catalog: [model, v4]).model)
        XCTAssertEqual(draft.modelChoice(for: .openRouter, selected: nil, catalog: [v4, model, latest]).model, latest)
        XCTAssertEqual(draft.modelChoice(for: .openRouter, selected: other, catalog: [latest, model]), other)
        XCTAssertNil(draft.modelChoice(for: .openRouter, selected: other, catalog: [latest]).model)

        draft.stage(other, for: .utility, key: "example", keyRevision: service.keyRevision)
        XCTAssertEqual(draft.suggestedService(in: service), .openRouter)
        XCTAssertEqual(draft.choices[.utility], other)
        try await service.replaceKey(with: "changed")
        XCTAssertNil(draft.suggestedService(in: service))
    }

    func testSuggestionsNeverOptInOrOverwriteChoices() {
        let service = service()
        var draft = WritingSetupDraft()
        XCTAssertFalse(draft.includeSample)
        XCTAssertTrue(draft.choices.isEmpty)
        draft.accounts = [.codex: .ready(models: WritingChoice.options(.codex)), .claude: .ready(models: ["sonnet"])]
        let sol = WritingChoice(kind: .codex, tool: "gpt-6-sol")
        draft.stage(sol, for: .utility)
        XCTAssertEqual(draft.modelChoice(for: .codex, selected: draft.choices[.utility]), sol)
        XCTAssertEqual(draft.modelChoice(for: .codex, selected: draft.choices[.voice]), codex)
        var cleared = sol
        cleared.tool = nil
        XCTAssertNil(draft.modelChoice(for: .codex, selected: cleared).tool)
        XCTAssertNil(draft.choices[.voice])
        draft.accounts[.codex] = .checking
        XCTAssertNil(draft.suggestedService(in: service))
        XCTAssertEqual(draft.modelChoice(for: .codex, selected: draft.choices[.utility]), sol)
        draft.accounts[.codex] = .unsupported
        XCTAssertTrue(draft.summary.contains("Claude"))
        XCTAssertEqual(draft.suggestedService(in: service), .claude)
        draft.accounts[.claude] = .signedOut
        XCTAssertTrue(draft.summary.contains("updating Codex"))
        draft.accounts[.codex] = .unknown
        XCTAssertEqual(draft.choices[.utility], sol)
        XCTAssertFalse(draft.available(sol))
        draft.stage(nil, for: .utility)
        XCTAssertEqual(draft.action, "Continue without models")
    }

    func testServiceActionsMatchAccountAndModelAvailability() {
        for kind in [SuggestionServiceKind.codex, .claude] {
            let available = WritingSetupService.account(.ready(models: WritingChoice.options(kind)), for: kind)
            XCTAssertEqual(available.detail, "Signed in")
            XCTAssertEqual(available.action.rawValue, "Choose model…")
            for status in [WritingAccountStatus.checking, .signedOut, .unknown, .missing, .unsupported, .ready(models: [])] {
                XCTAssertEqual(WritingSetupService.account(status, for: kind).action, .setUp)
            }
        }
        XCTAssertEqual(WritingSetupService.openRouter(hasKey: false, rejected: false, enteredKey: "").action, .addKey)
        XCTAssertEqual(WritingSetupService.openRouter(hasKey: false, rejected: false, enteredKey: "example").action, .choose)
        XCTAssertEqual(WritingSetupService.openRouter(hasKey: true, rejected: false, enteredKey: "").action, .choose)
        let rejected = WritingSetupService.openRouter(hasKey: true, rejected: true, enteredKey: "")
        XCTAssertEqual(rejected.detail, "Key rejected")
        XCTAssertEqual(rejected.action, .setUp)
    }

    func testTwoSignInsStillRequireChoosingAndSavingEachTool() async throws {
        let service = service()
        let personal = library
        var draft = WritingSetupDraft()
        draft.accounts = [.codex: .ready(models: WritingChoice.options(.codex)), .claude: .ready(models: WritingChoice.options(.claude))]
        XCTAssertTrue(draft.summary.contains("default model"))
        XCTAssertTrue(draft.summary.contains("Codex and Claude Code"))
        XCTAssertEqual(draft.suggestedService(in: service), .codex)
        XCTAssertEqual(draft.action, "Continue without models")
        XCTAssertFalse(draft.includeSample)
        draft.includeSample = true
        XCTAssertEqual(draft.action, "Continue without models")
        XCTAssertTrue(draft.choices.isEmpty)

        service.alternateTools["sonnet"] = SetupProvider()
        let selected = WritingChoice(kind: .claude, tool: "sonnet")
        draft.stage(selected, for: .utility)
        XCTAssertEqual(draft.action, "Save and continue")
        XCTAssertNil(service.utilityChoice)
        XCTAssertEqual(draft.suggestedService(in: service), .codex)
        XCTAssertNil(draft.choices[.voice])
        try await draft.save(to: service, library: personal)
        let saved = self.service()
        saved.alternateTools["sonnet"] = SetupProvider()
        XCTAssertEqual(saved.utilityChoice, selected)
        XCTAssertTrue(saved.allowsUtility(in: personal.id))
        XCTAssertNil(saved.autocomplete)
        XCTAssertFalse(saved.voiceEnabled)
    }

    func testSaveOnlyGrantsChosenLibraryAndPreservesExistingTools() async throws {
        let service = service()
        let personal = library
        let sample = library
        let other = library
        try service.configureUtility(codex, libraries: [other.id])
        try service.configureVoice(claude, instructions: "Keep headings")
        var draft = WritingSetupDraft()
        draft.accounts = [.codex: .ready(models: ["gpt-6-luna"]), .claude: .ready(models: ["haiku"])]
        draft.stage(codex, for: .utility)
        draft.stage(claude, for: .autocomplete)
        XCTAssertFalse(service.allowsUtility(in: personal.id))
        XCTAssertNil(service.autocomplete)
        try await draft.save(to: service, library: personal)
        let reopened = self.service()
        XCTAssertEqual(reopened.utilityLibraries, [personal.id, other.id])
        XCTAssertTrue(reopened.isEnabled(for: personal.id))
        XCTAssertFalse(reopened.isEnabled(for: sample.id))
        XCTAssertFalse(reopened.isEnabled(for: other.id))
        XCTAssertEqual(reopened.voiceChoice, claude)
        XCTAssertEqual(reopened.voiceInstructions, "Keep headings")
    }

    func testConflictingOrStaleGrantsRejectWholeSave() async throws {
        let service = service()
        let other = library
        try service.configureAutocomplete(codex, libraries: [other.id])
        try service.pauseAutocomplete()
        do {
            try await service.saveSetup(for: library, utility: claude, completion: codex, voice: codex, newKey: nil)
            XCTFail("Setup must not resume another library")
        } catch SuggestionService.SetupError.sharedSettings {}
        XCTAssertNil(service.utilityChoice)
        XCTAssertTrue(service.autocompletePaused)
        XCTAssertFalse(service.voiceEnabled)
        var moved = library
        moved.rootIdentity = LibraryRootIdentity(systemNumber: 1, fileNumber: 3)
        do {
            try await service.saveSetup(for: moved, utility: claude, completion: nil, voice: nil, newKey: nil)
            XCTFail("The selected folder changed")
        } catch SuggestionError.folder {}
        XCTAssertNil(service.utilityChoice)
    }

    func testRouterCatalogAndStagingLeaveSettingsUntouchedUntilSave() async throws {
        let service = service()
        let models = try await service.setupModels()
        let choice = WritingChoice(kind: .openRouter, model: try XCTUnwrap(models.first))
        var draft = WritingSetupDraft()
        draft.stage(choice, for: .voice, key: "example")
        XCTAssertFalse(service.hasKey)
        XCTAssertNil(service.model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        draft.stage(nil, for: .voice)
        XCTAssertTrue(draft.key.isEmpty)
        draft.stage(choice, for: .voice, key: "example")
        try await draft.save(to: service, library: library)
        XCTAssertTrue(service.voiceEnabled)
        XCTAssertNil(service.utilityChoice)
        XCTAssertNil(service.autocomplete)
        let key = await keys.load()
        XCTAssertEqual(key, "example")
    }

    func testFailedSettingsWriteRollsBackNewKeyAndGrants() async throws {
        let service = service()
        let models = try await service.setupModels()
        let choice = WritingChoice(kind: .openRouter, model: try XCTUnwrap(models.first))
        try Data().write(to: folder)
        do {
            try await service.saveSetup(for: library, utility: choice, completion: claude, voice: codex, newKey: "example")
            XCTFail("A file blocks the preferences directory")
        } catch SuggestionError.storage {}
        let key = await keys.load()
        XCTAssertNil(key)
        XCTAssertFalse(service.hasKey)
        XCTAssertNil(service.utilityChoice)
        XCTAssertNil(service.autocomplete)
        XCTAssertNil(service.voiceChoice)
    }

    private func router(_ service: SuggestionService) async throws -> WritingChoice {
        let models = try await service.setupModels()
        return WritingChoice(kind: .openRouter, model: try XCTUnwrap(models.first))
    }

    func testSharedKeyCanBeCorrectedOrClearedIndependently() async throws {
        let service = service()
        let choice = try await router(service)
        var draft = WritingSetupDraft()
        draft.stage(codex, for: .utility)
        draft.stage(choice, for: .autocomplete, key: "first", keyRevision: service.keyRevision)
        draft.stage(choice, for: .voice, key: "corrected", keyRevision: service.keyRevision)
        XCTAssertEqual(draft.key, "corrected")
        XCTAssertEqual(draft.choices[.autocomplete], choice)
        XCTAssertTrue(choice.model?.setupPricing(autocomplete: true).contains("1,000 suggestions") == true)
        XCTAssertTrue(choice.model?.setupPricing(autocomplete: false).contains("per million tokens") == true)
        draft.clearRouter()
        XCTAssertEqual(draft.choices, [.utility: codex])
        XCTAssertTrue(draft.key.isEmpty)
        XCTAssertNil(draft.keyRevision)
    }

    func testExistingSecretRequiresMatchingInput() async throws {
        let service = service()
        let choice = try await router(service)
        await keys.replace(with: "existing")
        do {
            try await service.saveSetup(for: library, utility: choice, completion: nil, voice: nil, newKey: "different")
            XCTFail("Setup must not replace an orphan key")
        } catch SuggestionService.SetupError.existingKey {}
        let key = await keys.load()
        XCTAssertEqual(key, "existing")
        XCTAssertNil(service.utilityChoice)
        XCTAssertFalse(service.hasKey)
        try await service.saveSetup(for: library, utility: choice, completion: nil, voice: nil, newKey: "existing")
        XCTAssertTrue(service.hasKey)
        XCTAssertEqual(service.utilityChoice, choice)
    }

    func testChangedSettingsKeyInvalidatesPendingChoice() async throws {
        let service = service()
        let choice = try await router(service)
        try await service.replaceKey(with: "first")
        var draft = WritingSetupDraft()
        draft.stage(choice, for: .utility, keyRevision: service.keyRevision)
        try await service.replaceKey(with: "second")
        do {
            try await draft.save(to: service, library: library)
            XCTFail("The key selected during setup changed")
        } catch SuggestionService.SetupError.keyChanged {}
        XCTAssertNil(service.utilityChoice)
        let key = await keys.load()
        XCTAssertEqual(key, "second")
    }

    func testMissingSavedSecretDoesNotGrantAccess() async throws {
        let service = service()
        let choice = try await router(service)
        try await service.replaceKey(with: "saved")
        await keys.replace(with: nil)
        do {
            try await service.saveSetup(for: library, utility: choice, completion: nil, voice: nil, newKey: nil)
            XCTFail("The saved key disappeared")
        } catch SuggestionService.SetupError.missingKey {}
        XCTAssertNil(service.utilityChoice)
        XCTAssertFalse(service.changingKey)
    }

    func testConcurrentSecretSurvivesRollback() async throws {
        let service = service()
        let choice = try await router(service)
        await keys.simulate { [keys] in await keys.replace(with: "concurrent") }
        do {
            try await service.saveSetup(for: library, utility: choice, completion: nil, voice: nil, newKey: "new")
            XCTFail("A different key appeared during insertion")
        } catch SuggestionService.SetupError.rollback {}
        let key = await keys.load()
        XCTAssertEqual(key, "concurrent")
        XCTAssertFalse(service.hasKey)
        XCTAssertNil(service.utilityChoice)
    }

    func testFolderChangesWhileKeychainIsOpen() async throws {
        @MainActor final class Folder {
            var moved = false
        }
        let current = Folder()
        let root = identity
        let service = service { current.moved ? nil : root }
        let choice = try await router(service)
        await keys.simulate { @MainActor in current.moved = true }
        do {
            try await service.saveSetup(for: library, utility: choice, completion: nil, voice: nil, newKey: "new")
            XCTFail("The chosen folder is gone")
        } catch SuggestionError.folder {}
        let key = await keys.load()
        XCTAssertNil(key)
        XCTAssertNil(service.utilityChoice)
        XCTAssertFalse(service.changingKey)
    }

    func testRollbackFailureIsReportedAndPreservesConcurrentSettings() async throws {
        let service = service()
        let choice = try await router(service)
        await keys.simulate(failRemoval: true) { @MainActor in try? service.setVoiceInstructions("New instructions") }
        do {
            try await service.saveSetup(for: library, utility: choice, completion: nil, voice: nil, newKey: "new")
            XCTFail("Concurrent settings must win")
        } catch SuggestionService.SetupError.rollback {}
        let key = await keys.load()
        XCTAssertEqual(key, "new")
        XCTAssertEqual(service.voiceInstructions, "New instructions")
        XCTAssertFalse(service.hasKey)
        XCTAssertNil(service.utilityChoice)
    }

    func testVoiceSetupDefaultsToToolsAndSavesAnExplicitOptOut() async throws {
        let service = service()
        var draft = WritingSetupDraft()
        draft.accounts[.codex] = .ready(models: WritingChoice.options(.codex))
        draft.stage(codex, for: .voice)
        try await draft.save(to: service, library: library)
        XCTAssertTrue(self.service().voiceUsesTools)
        try service.setVoiceEnabled(false)
        draft.stage(codex, for: .voice, voiceTools: false)
        try await draft.save(to: service, library: library)
        XCTAssertFalse(self.service().voiceUsesTools)
        draft.stage(nil, for: .voice)
        XCTAssertNil(draft.voiceTools)
    }

    func testSetupCanChooseADifferentModelAfterTurningVoiceOff() async throws {
        let service = service()
        let personal = library
        try service.configureVoice(codex, instructions: "Keep headings")
        try service.setVoiceEnabled(false)
        var draft = WritingSetupDraft()
        draft.accounts[.codex] = .ready(models: WritingChoice.options(.codex))
        draft.accounts[.claude] = .ready(models: WritingChoice.options(.claude))
        XCTAssertNil(draft.configured(.voice, in: service, library: personal))
        draft.stage(claude, for: .voice)
        draft.stage(codex, for: .utility)
        try await draft.save(to: service, library: personal)
        let restored = self.service()
        XCTAssertEqual(restored.voiceChoice, claude)
        XCTAssertTrue(restored.voiceEnabled)
        XCTAssertEqual(restored.voiceInstructions, "Keep headings")
        XCTAssertTrue(restored.allowsUtility(in: personal.id))
    }

    func testOverviewReadsSettingsWithoutStagingAndVoiceCannotBeReplaced() async throws {
        let service = service()
        let personal = library
        let draft = WritingSetupDraft()
        try service.configureUtility(codex, libraries: [personal.id])
        try service.configureAutocomplete(claude, libraries: [personal.id])
        try service.configureVoice(codex, instructions: "Keep headings")
        XCTAssertEqual(draft.configured(.utility, in: service, library: personal), codex)
        XCTAssertEqual(draft.configured(.autocomplete, in: service, library: personal), claude)
        XCTAssertNil(draft.configured(.utility, in: service, library: library))
        XCTAssertEqual(draft.configured(.voice, in: service, library: library), codex)
        XCTAssertTrue(draft.choices.isEmpty)
        try await draft.save(to: service, library: personal)
        do {
            try await service.saveSetup(for: personal, utility: nil, completion: nil, voice: claude, newKey: nil)
            XCTFail("Voice is shared across all notes")
        } catch SuggestionService.SetupError.sharedSettings {}
        XCTAssertEqual(service.voiceChoice, codex)
        XCTAssertEqual(service.voiceInstructions, "Keep headings")
        XCTAssertTrue(service.isEnabled(for: personal.id))
        XCTAssertTrue(service.allowsUtility(in: personal.id))
    }
}
