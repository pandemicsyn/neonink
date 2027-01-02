import AppKit
@testable import NeonInk
import NeonInkCore
@testable import NeonInkKit
import SwiftUI
import XCTest

private actor Keys: SuggestionKeyStore {
    var key: String?
    func load() -> String? { key }
    func replace(with key: String?) { self.key = key }
}

private actor Sent {
    private(set) var count = 0
    private(set) var bodies: [String] = []
    private var replies: [Data] = []
    func prepare(_ data: [Data]) { replies = data }
    func add(_ request: URLRequest) -> Data? {
        count += 1
        bodies.append(String(decoding: request.httpBody ?? Data(), as: UTF8.self))
        return replies.isEmpty ? nil : replies.removeFirst()
    }
}

/// Which notes may send text, and whether Settings explains it in the space it has.
@MainActor
final class SuggestionAccessTests: XCTestCase {
    private var root: URL!
    private var store: AppStore!
    private var library: LibraryRecord!
    private let sent = Sent()
    private let request = SuggestionRequest(before: "If they differ,", after: "")

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("NeonInkTests-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = AppStore(persistence: PersistenceStore(fileURL: root.appendingPathComponent("state.json")), autoLaunchRestore: false)
        library = LibraryRecord(displayName: "Notes", rootPath: folder.path, exclusions: ["Private.md", "Journal/"],
                                rootIdentity: LibraryRootIdentity.capture(at: folder))
        store.libraries = [library]
        store.suggestionService = service(external: [:])
    }

    override func tearDown() async throws {
        store.shutdownMonitoring()
        try? FileManager.default.removeItem(at: root)
    }

    private func service(external: [SuggestionServiceKind: any SuggestionProvider]) -> SuggestionService {
        SuggestionService(stateURL: root.appendingPathComponent("state.json"), keys: Keys(), external: external,
                          registeredRoot: { [weak self] in self?.store.library(for: $0)?.rootIdentity },
                          liveRoot: { [weak self] in self?.store.library(for: $0).flatMap { LibraryRootIdentity.capture(at: $0.rootURL) } },
                          client: OpenRouterClient { [sent] request in
                              if request.httpMethod != "POST" {
                                  return (Data(#"{"data":[{"id":"anthropic/claude-haiku-5.5","name":"Anthropic: Claude Haiku 5.5","architecture":{"input_modalities":["text"],"output_modalities":["text"]},"pricing":{"prompt":"0.0000001","completion":"0.0000005"}}]}"#.utf8), 200)
                              }
                              if let reply = await sent.add(request) { return (reply, 200) }
                              return (Data(#"{"choices":[{"message":{"content":"<fill> stop</fill>"},"finish_reason":"stop"}]}"#.utf8), 200)
                          })
    }

    private func turnOn() async throws {
        try await store.suggestionService.setKind(.openRouter)
        try await store.suggestionService.replaceKey(with: "sk-or-test")
        try await store.suggestionService.loadModels()
        try store.suggestionService.setOn(true, for: library.id)
    }

    private func note(_ path: String) -> DocumentID { DocumentID(libraryID: library.id, relativePath: path) }

    func testRouterSearchReadCitationFollowUpAndVoiceWithoutServer() async throws {
        try store.persistCurrentState()
        try await turnOn()
        let service = store.suggestionService
        let choice = try XCTUnwrap(service.autocomplete)
        try service.configureUtility(choice, libraries: [library.id])
        let text = "Ferry at noon."
        try writeUTF8(text, to: "Ferry.md", in: library.rootURL)
        try writeUTF8("Ferry secret", to: "Private.md", in: library.rootURL)
        try await scan(store, library)
        let index = try await store.searchCoordinator.openIndex().index
        try await index.upsert(SearchRecord(libraryID: library.id, relativePath: "Ferry.md", revision: sha256(text),
                                            title: "Ferry", headings: [], body: text, outboundLinks: []))
        let id = library.id.uuidString
        let search = try tool("search", ["library_id": id, "query": "Ferry noon"])
        let read = try tool("read_document", ["library_id": id, "path": "Ferry.md"])
        let answer = try response(["content": """
        {"answer":"At noon [1]","sources":[{"library_id":"\(id)","path":"Ferry.md","quote":"at noon"}]}
        """])
        await sent.prepare([search, read, answer, answer, read, try response(["content": #"{"insert":"Noon"}"#])])
        let session = AskSession(store: store, question: "Which ferry?")
        XCTAssertNil(try XCTUnwrap(AskAgentScope(store)).server)
        session.askAgent()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.answer?.sources.first?.id, note("Ferry.md"), session.notice ?? "")
        session.followUp()
        session.question = "When?"
        session.askAgent()
        try await waitFor { !session.busy }
        XCTAssertEqual(session.answer?.text, "At noon [1]")
        store.currentDocumentID = note("Ferry.md")
        try service.configureVoice(choice, instructions: "", tools: true)
        let writer = try XCTUnwrap(store.voiceWriter(for: note("Ferry.md")))
        let edit = try VoiceEdit(note: "", selection: NSRange(location: 0, length: 0), transcript: "Insert the time")
        let result = try await writer.send(edit) { true }
        XCTAssertEqual(try edit.replacement(for: result).text, "Noon")
        let bodies = await sent.bodies
        XCTAssertEqual(bodies.count, 6)
        guard bodies.count == 6 else { return }
        XCTAssertFalse(bodies[0].contains(text))
        XCTAssertTrue(bodies[1].contains(text))
        XCTAssertTrue(bodies[3].contains("Which ferry?"))
        XCTAssertFalse(bodies[4].contains("Which ferry?"))
        XCTAssertTrue(bodies[5].contains(text))
        for body in bodies {
            XCTAssertTrue(body.contains("get_backlinks"))
            XCTAssertTrue(body.contains("require_parameters"))
            XCTAssertFalse(body.contains("propose_"))
            XCTAssertFalse(body.contains("Ferry secret"))
        }
        session.followUp()
        XCTAssertTrue(bodies[4].contains("activeDocument"))
        XCTAssertTrue(bodies[4].contains("8192"))
        await sent.prepare([try tool("read_document", ["library_id": id, "path": "Private.md"]), answer])
        session.question = "Private?"
        session.askAgent()
        try await waitFor { !session.busy }
        XCTAssertNotNil(session.answer)
        let last = await sent.bodies.last
        XCTAssertTrue(last?.contains("Unavailable") == true)
        XCTAssertFalse(last?.contains("Ferry secret") == true)
        try service.pauseUtility()
        session.checkScope()
        XCTAssertNil(session.answer)
        XCTAssertFalse(try XCTUnwrap(store.voiceWriter(for: note("Ferry.md"))).tools)
    }

    private func tool(_ name: String, _ arguments: [String: String]) throws -> Data {
        let function = ["name": name, "arguments": String(decoding: try JSONEncoder().encode(arguments), as: UTF8.self)]
        let call: [String: Any] = ["id": name, "type": "function", "function": function]
        return try response(["content": NSNull(), "tool_calls": [call]])
    }

    private func response(_ fields: [String: Any]) throws -> Data {
        var message = fields
        message["role"] = "assistant"
        let choice: [String: Any] = ["message": message, "finish_reason": fields["tool_calls"] == nil ? "stop" : "tool_calls"]
        return try JSONSerialization.data(withJSONObject: ["choices": [choice]])
    }

    func testOnlyIncludedNotesInAnEnabledLibraryGetSuggestions() async throws {
        XCTAssertNil(store.suggestionSource(for: note("Plan.md")))
        try await turnOn()
        let source = try XCTUnwrap(store.suggestionSource(for: note("Plan.md")))
        let reply = await source.suggest(request)
        XCTAssertEqual(reply, " stop")
        for path in ["Private.md", "Journal/Monday.md"] { XCTAssertNil(store.suggestionSource(for: note(path)), path) }
        XCTAssertNil(store.suggestionSource(for: DocumentID?.none))

        // Excluding the note while it’s open stops the source the editor already holds.
        library.exclusions.append("Plan.md")
        store.libraries = [library]
        let blocked = await source.suggest(request)
        XCTAssertNil(blocked)
        let count = await sent.count
        XCTAssertEqual(count, 1)
    }

    func testDraftsFollowTheNameAndFolderTheyWouldBeSavedWith() async throws {
        try await turnOn()
        func draft(_ name: String, _ directory: String = "", choose: Bool = false) -> NoteDraft {
            var buffer = NoteBuffer(id: UUID(), location: NoteLocation(library, directory), text: "Text", name: name)
            buffer.requiresChoice = choose
            buffer.parent = library.rootIdentity
            return NoteDraft(buffer)
        }
        let open = draft("Plan")
        let source = try XCTUnwrap(store.suggestionSource(for: open))
        XCTAssertNil(store.suggestionSource(for: draft("Private")))
        XCTAssertNil(store.suggestionSource(for: draft("Monday", "Journal")))
        XCTAssertNil(store.suggestionSource(for: draft("Plan", choose: true)))
        let disconnected = draft("Plan")
        disconnected.disconnected = true
        XCTAssertNil(store.suggestionSource(for: disconnected))
        XCTAssertNil(store.suggestionSource(for: NoteDraft(NoteBuffer(id: UUID(), text: "Text"))))

        // Until the folder has been read, “Plan” could still become “Plan 2”.
        open.probe = Task {}
        XCTAssertNil(store.suggestionSource(for: open))
        open.probe = nil
        open.buffer.parent = nil
        XCTAssertNil(store.suggestionSource(for: open))
        open.buffer.parent = library.rootIdentity
        XCTAssertNotNil(store.suggestionSource(for: open))

        open.buffer.name = "Private"
        let reply = await source.suggest(request)
        XCTAssertNil(reply)
        let count = await sent.count
        XCTAssertEqual(count, 0)
    }

    func testTurningALibraryOnAndOffReachesAnOpenEditor() async throws {
        struct Host: View {
            let store: AppStore
            let id: DocumentID
            let undo: EditorUndoController

            var body: some View {
                EditorTextViewBridge(text: .constant("Text"), selection: .constant(.init()), documentID: "note",
                                     themeSnapshot: store.activeThemeSnapshot, undoController: undo)
                    .environment(\.suggestionSource, store.suggestionSource(for: id))
            }
        }
        let undo = EditorUndoController()
        let controller = NSHostingController(rootView: Host(store: store, id: note("Plan.md"), undo: undo))
        let window = NSWindow(contentViewController: controller)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func settle(_ on: Bool) async throws {
            for _ in 0..<100 where (undo.textView?.suggestion != nil) != on || undo.textView == nil {
                controller.view.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertNotNil(undo.textView)
            XCTAssertEqual(undo.textView?.suggestion != nil, on)
        }
        try await settle(false)
        try await turnOn()
        try await settle(true)
        try store.suggestionService.setOn(false, for: library.id)
        try await settle(false)
    }

    func testUtilityRequiresAllAskSourcesAndAllowsOnlyExplicitTranscriptLibraries() async throws {
        try await turnOn()
        let service = store.suggestionService
        try service.configureUtility(try XCTUnwrap(service.autocomplete), libraries: [library.id])
        let config = try XCTUnwrap(store.utilityConfiguration)
        let ask = UtilityRequest.ask(question: "When?", excerpts: ["Friday"])
        let sources: [Set<DocumentID>] = [[], [note("Plan.md"), note("Private.md")], [note("Journal/Sky.md")]]
        for ids in sources {
            do {
                _ = try await store.runUtility(ask, configuration: config, documents: ids, libraries: [library.id]) { true }
                XCTFail("Sent without access to every source")
            } catch UtilityRequest.Failure.access {}
        }
        let transform = UtilityRequest.transform(instruction: "Sort", text: "Rain, clouds")
        let scopes: [Set<UUID>] = [[], [UUID()], [library.id, UUID()]]
        for ids in scopes {
            do {
                _ = try await store.runUtility(transform, configuration: config, documents: [], libraries: ids) { true }
                XCTFail("Sent without a library grant")
            } catch UtilityRequest.Failure.access {}
        }
        _ = try await store.runUtility(transform, configuration: config, documents: [], libraries: [library.id]) { true }
        let count = await sent.count
        XCTAssertEqual(count, 1)
    }

    func testSettingsFitTheMinimumWidthInEveryState() async throws {
        let width: CGFloat = 840 - 195 - 1
        func check(_ name: String, editing: WritingFeature? = nil) throws {
            let view = SuggestionSettingsView(store: store, editing: editing, probe: { .ready(models: WritingChoice.options($0)) })
            let controller = NSHostingController(rootView: view.frame(width: width, height: 900))
            let window = NSWindow(contentViewController: controller)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .aqua)
            defer { window.close() }
            controller.view.frame = NSRect(x: 0, y: 0, width: width, height: 900)
            controller.view.layoutSubtreeIfNeeded()
            let content = NSHostingController(rootView: view)
            XCTAssertLessThanOrEqual(content.sizeThatFits(in: NSSize(width: width, height: 900)).width, width, name)
            guard let shots = ProcessInfo.processInfo.environment["NEONINK_SUGGESTION_SNAPSHOTS"] else { return }
            let image = try XCTUnwrap(controller.view.bitmapImageRepForCachingDisplay(in: controller.view.bounds))
            controller.view.cacheDisplay(in: controller.view.bounds, to: image)
            try XCTUnwrap(image.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: shots).appendingPathComponent("settings-\(name).png"))
        }
        try check("off")
        try check("utility-setup", editing: .utility)
        try await store.suggestionService.setKind(.openRouter)
        try check("no-key", editing: .autocomplete)
        try await turnOn()
        try check("ready", editing: .autocomplete)
        try store.suggestionService.setVoiceEnabled(true)
        try store.suggestionService.configureVoice(try XCTUnwrap(store.suggestionService.autocomplete), instructions: "", tools: true)
        try check("voice-router", editing: .voice)
        try store.suggestionService.configureUtility(try XCTUnwrap(store.suggestionService.autocomplete), libraries: [library.id])
        try check("utility-router", editing: .utility)
        store.suggestionService = service(external: [.claude: ClaudeCodeSuggestions(), .codex: CodexSuggestions()])
        try await store.suggestionService.setKind(.claude)
        try check("claude", editing: .autocomplete)
        try store.suggestionService.configureVoice(WritingChoice(kind: .codex), instructions: "")
        try check("voice-codex", editing: .voice)
        try store.suggestionService.configureUtility(WritingChoice(kind: .claude, tool: "haiku"), libraries: [library.id])
        try check("utility-claude", editing: .utility)
    }
}
