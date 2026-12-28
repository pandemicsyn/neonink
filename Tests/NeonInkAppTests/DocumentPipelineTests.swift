import Foundation
@testable import NeonInk
import NeonInkCore
import NeonInkKit
import NeonInkRendering
import XCTest

@MainActor
final class DocumentPipelineTests: XCTestCase {
    private func fixture() throws -> (LibraryRecord, DocumentID, URL) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let id = DocumentID(libraryID: library.id, relativePath: "note.md")
        let file = root.appendingPathComponent(id.relativePath)
        try Data("# First".utf8).write(to: file)
        return (library, id, file)
    }

    func testSupersededReadCannotPublishEvenForSameSelection() async throws {
        let (library, id, _) = try fixture()
        let pipeline = DocumentPipeline()
        var delivered: [UInt64] = []
        pipeline.load(id, in: library, intent: .open(userInitiated: true), reviewStore: nil,
                      selection: { id }, prepare: { _ in true }, validate: {
                          pipeline.load(id, in: library, intent: .open(userInitiated: false), reviewStore: nil,
                                        selection: { id }, prepare: { _ in true }, validate: { true }) { _, token in delivered.append(token) }
                          return true
                      }) { _, _ in XCTFail("Superseded result published") }
        let first = try XCTUnwrap(pipeline.task)
        await first.value
        XCTAssertTrue(first.isCancelled)
        await pipeline.task?.value
        XCTAssertFalse(pipeline.isLoading)
        XCTAssertEqual(delivered, [pipeline.token])
        XCTAssertEqual(pipeline.document?.id, id)
        XCTAssertEqual(pipeline.receipt?.shouldMarkReadOnSuccess, false)
    }

    func testResetDuringLoadStopsLoadingAndPublishesNothing() async throws {
        let (library, id, _) = try fixture()
        let pipeline = DocumentPipeline()
        let (entered, enter) = AsyncStream.makeStream(of: Void.self)
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        defer { open.finish() }
        pipeline.load(id, in: library, intent: .open(userInitiated: true), reviewStore: nil,
                      selection: { id }, prepare: { _ in
                          enter.finish()
                          for await _ in gate {}
                          return true
                      }, validate: { true }) { _, _ in XCTFail("Reset load was published") }
        for await _ in entered {}
        let load = try XCTUnwrap(pipeline.task)
        XCTAssertTrue(pipeline.isLoading)
        pipeline.reset()
        XCTAssertFalse(pipeline.isLoading)
        XCTAssertNil(pipeline.document)
        open.finish()
        await load.value
        XCTAssertFalse(pipeline.isLoading)
        XCTAssertNil(pipeline.document)
        XCTAssertNil(pipeline.receipt)
    }

    func testRenameDuringFirstLoadKeepsReaderPendingUntilReplacementLoads() async throws {
        let (library, id, file) = try fixture()
        let renamed = DocumentID(libraryID: library.id, relativePath: "renamed.md")
        let pipeline = DocumentPipeline()
        var selected = id
        pipeline.load(id, in: library, intent: .open(userInitiated: true), reviewStore: nil,
                      selection: { selected }, prepare: { _ in true }, validate: {
                          selected = renamed
                          return true
                      }) { _, _ in XCTFail("Old path was published") }
        await pipeline.task?.value
        XCTAssertTrue(pipeline.isLoading)
        XCTAssertNil(pipeline.document)
        try FileManager.default.moveItem(at: file, to: file.deletingLastPathComponent().appendingPathComponent(renamed.relativePath))
        pipeline.load(renamed, in: library, intent: .reload, reviewStore: nil,
                      selection: { selected }, prepare: { _ in true }, validate: { true }) { _, _ in }
        await pipeline.task?.value
        XCTAssertEqual(pipeline.document?.id, renamed)
        XCTAssertFalse(pipeline.isLoading)
    }

    func testReloadRetainsLastGoodViewAndNeverMarksRead() async throws {
        let (library, id, file) = try fixture()
        let pipeline = DocumentPipeline()
        var delivered: [(text: String, revision: String, token: UInt64)] = []
        func load(_ intent: DocumentPipeline.Intent, valid: Bool = true) {
            pipeline.load(id, in: library, intent: intent, reviewStore: nil,
                          selection: { id }, prepare: { _ in true }, validate: { valid }) { result, token in
                XCTAssertTrue(valid)
                delivered.append((result.document.sourceText, result.document.contentRevision, token))
            }
        }
        load(.open(userInitiated: true))
        XCTAssertTrue(pipeline.isLoading)
        await pipeline.task?.value
        let token = pipeline.token
        XCTAssertEqual(delivered.map(\.text), ["# First"])
        XCTAssertEqual(delivered.last?.token, token)
        XCTAssertEqual(delivered.last?.revision, pipeline.document?.contentRevision)
        XCTAssertNil(pipeline.consumeReceipt(for: id, token: token + 1))
        XCTAssertNil(pipeline.consumeReceipt(for: DocumentID(libraryID: library.id, relativePath: "other.md"), token: token))
        XCTAssertEqual(pipeline.consumeReceipt(for: id, token: token)?.shouldMarkReadOnSuccess, true)
        XCTAssertNil(pipeline.consumeReceipt(for: id, token: token))
        try Data("# Second".utf8).write(to: file)
        load(.reload, valid: false)
        XCTAssertFalse(pipeline.isLoading)
        await pipeline.task?.value
        XCTAssertEqual(pipeline.document?.sourceText, "# First")
        XCTAssertNil(pipeline.receipt)
        XCTAssertEqual(delivered.count, 1)
        load(.reload)
        await pipeline.task?.value
        XCTAssertEqual(pipeline.document?.sourceText, "# Second")
        XCTAssertEqual(pipeline.receipt?.shouldMarkReadOnSuccess, false)
        XCTAssertEqual(delivered.map(\.text), ["# First", "# Second"])
        XCTAssertEqual(delivered.last?.token, pipeline.token)
        XCTAssertEqual(delivered.last?.revision, pipeline.document?.contentRevision)
        try FileManager.default.removeItem(at: file)
        load(.reload)
        await pipeline.task?.value
        XCTAssertEqual(pipeline.document?.sourceText, "# Second")
        XCTAssertNil(pipeline.receipt)
        XCTAssertEqual(delivered.count, 2)
    }

    func testShutdownCancelsOutstandingWorkAndDiscardsReceipts() async throws {
        let (library, id, _) = try fixture()
        let pipeline = DocumentPipeline()
        pipeline.load(id, in: library, intent: .open(userInitiated: true), reviewStore: nil,
                      selection: { id }, prepare: { _ in true }, validate: { true }) { _, _ in }
        await pipeline.task?.value
        let loaded = try XCTUnwrap(pipeline.document)
        XCTAssertNotNil(pipeline.receipt)
        pipeline.inboxReads.deferred = DeferredReadReceipt(token: pipeline.token, documentID: id,
                                                           revision: loaded.contentRevision, sourceText: nil, rejectedStoreRevision: nil)
        pipeline.inboxReads.task = Task { XCTAssertTrue(Task.isCancelled) }
        pipeline.render(loaded, selection: { id }, layout: .init(width: 500, theme: AppearanceStore().activeThemeSnapshot),
                        wiki: nil, imagesChanged: { _ in }) { _, _ in XCTFail("Published after shutdown") }
        let render = try XCTUnwrap(pipeline.rendering.task)
        pipeline.shutdown()
        await render.value
        await pipeline.inboxReads.task?.value
        XCTAssertTrue(render.isCancelled)
        XCTAssertFalse(pipeline.rendering.isRendering)
        XCTAssertNil(pipeline.receipt)
        XCTAssertNil(pipeline.inboxReads.deferred)
    }

    func testRenderRejectsChangedRevisionAndKeepsLastCompletedLayout() async throws {
        let (library, id, file) = try fixture()
        let pipeline = DocumentPipeline()
        let loaded = try DocumentLoader.load(documentID: id, in: library)
        pipeline.document = loaded
        let theme = AppearanceStore().activeThemeSnapshot
        let first = DocumentRendering.Layout(width: 500, theme: theme)
        let second = DocumentRendering.Layout(width: 640, theme: theme)
        var delivered: [ObjectIdentifier] = []
        func render(_ layout: DocumentRendering.Layout, accepted: Bool) {
            pipeline.render(loaded, selection: { id }, layout: layout, wiki: nil, imagesChanged: { _ in }) { rendered, _ in
                XCTAssertTrue(accepted)
                delivered.append(ObjectIdentifier(rendered.attributedString))
            }
        }
        render(first, accepted: true)
        await pipeline.rendering.task?.value
        let binding = try XCTUnwrap(pipeline.rendering.binding)
        XCTAssertEqual(delivered, [binding.attributedStringID])
        render(second, accepted: false)
        XCTAssertTrue(pipeline.rendering.canKeep(second, for: loaded))
        pipeline.rendering.cancel()
        await pipeline.rendering.task?.value
        XCTAssertEqual(delivered.count, 1)
        XCTAssertTrue(pipeline.rendering.canKeep(first, for: loaded))
        XCTAssertFalse(pipeline.rendering.canKeep(second, for: loaded))
        try Data("# Second".utf8).write(to: file)
        let replacement = try DocumentLoader.load(documentID: id, in: library)
        render(second, accepted: false)
        XCTAssertFalse(pipeline.rendering.canKeep(second, for: replacement))
        pipeline.document = replacement
        await pipeline.rendering.task?.value
        XCTAssertFalse(pipeline.rendering.isRendering)
        XCTAssertEqual(delivered.count, 1)
        XCTAssertEqual(pipeline.rendering.binding, binding)
        XCTAssertNil(pipeline.rendering.current(for: replacement))
        pipeline.reset()
        XCTAssertNil(pipeline.rendering.binding)
        XCTAssertNil(pipeline.rendering.document)
    }
}
