import AppKit
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkRendering
import SwiftUI
import XCTest

@MainActor
final class AttachmentReceiptTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    @MainActor private struct Workspace {
        let store: AppStore
        let view: MarkdownSourceTextView
        let window: NSPanel
        let base: URL
        let library: LibraryRecord
        var root: URL { library.rootURL }
        var note: URL { root.appendingPathComponent("Trips/Iceland.md") }
        var attachments: URL { root.appendingPathComponent("Trips/attachments") }
        var receipts: AttachmentReceipts { store.sourceEditor.attachmentReceipts }

        func layout() { window.contentView?.layoutSubtreeIfNeeded() }
    }

    private static let model = Data("solid Ridge\nendsolid Ridge".utf8)

    private func editorView(in view: NSView) -> MarkdownSourceTextView? {
        view as? MarkdownSourceTextView ?? view.subviews.lazy.compactMap { self.editorView(in: $0) }.first
    }

    private func withWorkspace(_ source: String, _ body: @MainActor (Workspace) async throws -> Void) async throws {
        let base = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let root = base.appendingPathComponent("Notes", isDirectory: true)
        try writeUTF8(source, to: "Trips/Iceland.md", in: root)
        try writeUTF8("# Other", to: "Trips/Other.md", in: root)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path, rootIdentity: LibraryRootIdentity.capture(at: root))
        let (store, _, _) = try makeStore(appSupportDir: base, libraries: [library])
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession())
            .environment(AppSceneCoordinator()))
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 900, height: 640), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.orderOut(nil); window.contentView = nil }
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderBack(nil)
        store.openDocument(DocumentID(libraryID: library.id, relativePath: "Trips/Iceland.md"))
        await flushDocumentWork(store)
        let ready = await waitUntil {
            host.layoutSubtreeIfNeeded()
            return store.sourceEditor.mode == .live && self.editorView(in: host)?.livePreview != nil && self.editorView(in: host)?.attachments != nil
        }
        XCTAssertTrue(ready)
        try await body(Workspace(store: store, view: XCTUnwrap(editorView(in: host)), window: window, base: base, library: library))
        store.sourceEditor.selectMode(.read)
        _ = await store.sourceEditor.flushPendingDraft()
    }

    private func outside(_ name: String, _ data: Data = model, in space: Workspace) throws -> URL {
        try writeData(data, to: "Desktop/" + name, in: space.base)
    }

    /// The representations Finder puts beside a dragged file, including its
    /// file reference URL, name and legacy path list.
    private func finderBoard(_ files: [URL]) throws -> NSPasteboard {
        let board = NSPasteboard.withUniqueName()
        let items = try files.map { file in
            let item = NSPasteboardItem()
            let reference = try XCTUnwrap((file as NSURL).fileReferenceURL())
            item.setString(reference.absoluteString, forType: .fileURL)
            item.setString(file.lastPathComponent, forType: .string)
            item.setData(Data([0]), forType: .init("com.apple.finder.node"))
            return item
        }
        XCTAssertTrue(board.writeObjects(items))
        board.addTypes([.init("NSFilenamesPboardType")], owner: nil)
        board.setPropertyList(files.map(\.path), forType: .init("NSFilenamesPboardType"))
        return board
    }

    private func paste(_ files: [URL], at offset: Int? = nil, in space: Workspace) async throws {
        let board = try finderBoard(files)
        defer { board.releaseGlobally() }
        if let offset { space.view.setSelectedRange(NSRange(location: offset, length: 0)) }
        let before = space.view.string
        space.view.paste(from: board)
        let done = await waitUntil { space.view.string != before }
        XCTAssertTrue(done)
    }

    private func contents(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    /// Exercise registration, negotiation and insertion at the pointer with the
    /// app's own request, writer and saved file. Nothing stands in for the copy.
    func testFinderModelDropBelowFoldedHeadingsSavesTheExactLine() async throws {
        let source = "# Iceland\n\nLeave early.\n\n## Getting there\n\nFly north.\n\n## Packing\n\nWarm socks.\n\n## Highlights\n\nDrop here:\n\n## Last\n\nEnd."
        try await withWorkspace(source) { space in
            let view = space.view
            let ready = await waitUntil { space.layout(); return view.folding?.buttons.count == 5 }
            XCTAssertTrue(ready)
            let regions = try XCTUnwrap(space.store.folds.model?.regions)
            let folded = regions.filter { region in
                let label = (source as NSString).substring(with: NSRange(region.label.utf16))
                return label.contains("Getting there") || label.contains("Packing")
            }
            XCTAssertEqual(folded.count, 2)
            for region in folded { view.folding?.toggle(region.id) }
            XCTAssertEqual(view.foldFilter?.hidden.count, 2)
            space.layout()

            let file = try outside("Ridge model.stl", in: space)
            let board = try finderBoard([file])
            defer { board.releaseGlobally() }
            let offset = NSMaxRange((source as NSString).range(of: "Drop here:"))
            let glyph = space.window.convertFromScreen(view.firstRect(forCharacterRange: NSRange(location: offset - 1, length: 1), actualRange: nil))
            let point = NSPoint(x: glyph.maxX + 20, y: glyph.midY)
            let drag = AttachmentDrag(board)
            drag.draggingDestinationWindow = space.window
            drag.draggingSourceOperationMask = [.copy, .link, .generic, .move, .delete]
            drag.draggingLocation = point
            let host = try XCTUnwrap(space.window.contentView)
            var target = host.hitTest(host.superview?.convert(point, from: nil) ?? point)
            while let candidate = target, board.availableType(from: candidate.registeredDraggedTypes) == nil { target = candidate.superview }
            let destination = try XCTUnwrap(target)
            XCTAssertTrue(destination === view, "Found \(destination)")
            XCTAssertEqual(destination.draggingEntered(drag), .copy)
            XCTAssertEqual(destination.draggingUpdated(drag), .copy)
            XCTAssertTrue(destination.prepareForDragOperation(drag))
            XCTAssertTrue(destination.performDragOperation(drag))
            destination.concludeDragOperation(drag)
            let dropped = await waitUntil { view.string != source }
            XCTAssertTrue(dropped)

            let link = "[Ridge model.stl](attachments/Ridge%20model.stl)"
            let expected = source.replacingOccurrences(of: "Drop here:", with: "Drop here:" + link)
            XCTAssertEqual(view.string, expected)
            XCTAssertEqual(view.selectedRange(), NSRange(location: offset + link.utf16.count, length: 0))
            XCTAssertEqual(view.foldFilter?.hidden.count, 2, "A visible drop must leave the folds closed")
            XCTAssertEqual(try Data(contentsOf: space.attachments.appendingPathComponent("Ridge model.stl")), Self.model)
            XCTAssertEqual(try Data(contentsOf: file), Self.model)
            _ = await space.store.sourceEditor.session.save()
            XCTAssertEqual(try Data(contentsOf: space.note), Data(expected.utf8))

            // The caret is beside the new link, so the keyboard can open it.
            XCTAssertEqual(view.livePreview?.selectedModel?.name, "Ridge model.stl")
            XCTAssertTrue(view.accessibilityCustomActions()?.contains { $0.name == "Preview model Ridge model.stl" } == true)
            XCTAssertTrue(view.previewSelectedModel())
            let id = try XCTUnwrap(space.store.currentDocumentID)
            XCTAssertEqual(space.store.activeSTLPreview, .libraryAsset(libraryID: id.libraryID, relativePath: "Trips/attachments/Ridge model.stl", sourceDocumentID: id))
        }
    }

    func testReceiptsNameOnlyNewCopiesThroughUndoAndRedo() async throws {
        try await withWorkspace("Notes: ") { space in
            let undo = try XCTUnwrap(space.view.undoManager)
            let id = try XCTUnwrap(space.store.currentDocumentID)
            try writeData(Self.model, to: "Models/Inside.stl", in: space.root)

            // A file from this library needs no copy or message.
            try await paste([space.root.appendingPathComponent("Models/Inside.stl")], at: 7, in: space)
            XCTAssertEqual(space.view.string, "Notes: [Inside.stl](../Models/Inside.stl)")
            XCTAssertNil(space.receipts.latest)
            XCTAssertFalse(FileManager.default.fileExists(atPath: space.attachments.path))
            undo.undo()

            let taken = Data([1, 2, 3])
            try writeData(taken, to: "Trips/attachments/Ridge.stl", in: space.root)
            let ridge = try outside("Ridge.stl", in: space)
            try await paste([ridge], at: 7, in: space)
            let first = try XCTUnwrap(space.receipts.receipt(for: id))
            XCTAssertEqual(first.copies, ["Trips/attachments/Ridge 2.stl"])
            XCTAssertEqual(first.title, "Copied “Ridge 2.stl” into “Trips/attachments”")
            XCTAssertEqual(first.detail, "Undo removes the link and keeps the file.")
            XCTAssertTrue(space.receipts.isExpanded)
            let inserted = space.view.string
            for _ in 0..<2 {
                undo.undo()
                XCTAssertEqual(space.view.string, "Notes: ")
                XCTAssertEqual(contents(space.attachments), ["Ridge 2.stl", "Ridge.stl"])
                undo.redo()
                XCTAssertEqual(space.view.string, inserted)
                XCTAssertEqual(contents(space.attachments), ["Ridge 2.stl", "Ridge.stl"])
            }
            XCTAssertEqual(space.receipts.latest, first)
            XCTAssertEqual(try Data(contentsOf: space.attachments.appendingPathComponent("Ridge.stl")), taken)

            // An identical file is reused. Keep the earlier receipt within reach.
            space.receipts.toggle()
            try await paste([ridge], in: space)
            XCTAssertEqual(contents(space.attachments), ["Ridge 2.stl", "Ridge.stl"])
            XCTAssertEqual(space.receipts.latest, first)
            XCTAssertFalse(space.receipts.isExpanded)

            try await paste([outside("Peak.stl", Data([7]), in: space), ridge, outside("Slope.stl", Data([8]), in: space)], in: space)
            let batch = try XCTUnwrap(space.receipts.latest)
            XCTAssertEqual(batch.copies, ["Trips/attachments/Peak.stl", "Trips/attachments/Slope.stl"])
            XCTAssertEqual(batch.title, "Copied 2 files into “Trips/attachments”")
            XCTAssertEqual(batch.detail, "Undo removes the links and keeps the files. 1 file was already in this library.")

            // Read replaces the editor. The receipt belongs to this note only.
            space.store.sourceEditor.selectMode(.source)
            XCTAssertEqual(space.receipts.receipt(for: id), batch)
            XCTAssertNil(space.receipts.receipt(for: DocumentID(libraryID: id.libraryID, relativePath: "Trips/Other.md")))
            for mode in [MarkdownWorkspaceMode.read, .live] {
                space.store.sourceEditor.selectMode(mode)
                let switched = await waitUntil { space.layout(); return space.store.sourceEditor.mode == mode }
                XCTAssertTrue(switched, "\(mode)")
                await flushDocumentWork(space.store)
                XCTAssertEqual(space.receipts.receipt(for: id), batch, "\(mode)")
            }
        }
    }

    func testShowInFinderChecksTheCopyAgain() async throws {
        try await withWorkspace("") { space in
            try await paste([outside("Ridge.stl", in: space), outside("Peak.stl", Data([7]), in: space)], in: space)
            let receipt = try XCTUnwrap(space.receipts.latest)
            var shown: [[String]] = []
            @MainActor func copies(_ names: String...) -> [String] {
                names.map { space.attachments.appendingPathComponent($0).resolvingSymlinksInPath().path }
            }
            let both = copies("Ridge.stl", "Peak.stl")
            @MainActor func show() async {
                space.store.banners.dismissBanner()
                await space.store.showInFinder(receipt) { shown.append($0.map { $0.resolvingSymlinksInPath().path }) }
            }
            await show()
            XCTAssertEqual(shown, [both])
            XCTAssertNil(space.store.statusBanner)

            // Never follow a link that replaced the copy.
            let ridge = space.attachments.appendingPathComponent("Ridge.stl")
            try FileManager.default.removeItem(at: ridge)
            try FileManager.default.createSymbolicLink(at: ridge, withDestinationURL: space.base.appendingPathComponent("Desktop/Ridge.stl"))
            await show()
            XCTAssertEqual(shown.last, copies("Peak.stl"))
            XCTAssertEqual(space.store.statusBanner?.kind, .warning)
            XCTAssertTrue(space.store.statusBanner?.message.contains("1 of 2 files") == true)

            // A cloud-only copy stays in the cloud.
            let count = shown.count
            let drive = ICloudDrive(metadata: { _ in ICloudMetadata(isUbiquitous: true, availability: .cloudOnly) },
                                    startDownload: { _ in XCTFail("Show in Finder must not download") })
            await ICloudDrive.$current.withValue(drive) { await show() }
            XCTAssertEqual(shown.count, count)

            // The folder may have been excluded or gone offline in the meantime.
            let index = try XCTUnwrap(space.store.libraries.firstIndex { $0.id == space.library.id })
            space.store.libraries[index].exclusions = ["attachments"]
            await show()
            XCTAssertEqual(shown.count, count)
            space.store.libraries[index].exclusions = space.library.exclusions
            space.store.offlineLibraryIDs.insert(space.library.id)
            await show()
            XCTAssertEqual(shown.count, count)
            XCTAssertEqual(space.store.statusBanner?.kind, .warning)
            space.store.offlineLibraryIDs.remove(space.library.id)
        }
    }

    func testReplacementReceiptWaitsForPointerExitAndCountsInterruptedLinks() async throws {
        let library = LibraryRecord(displayName: "Notes", rootPath: "/private/tmp/none")
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "A.md"))
        let receipts = AttachmentReceipts(delay: .zero)
        let result = AttachmentResult(markdown: "[A](A) [B](B)", copies: ["attachments/B"])
        let request = EditorAttachmentController.Request(copy: { _ in result }, current: { true }, context: context)
        let mixed = try XCTUnwrap(request.record(result, of: 2, linked: false))
        XCTAssertEqual(mixed.detail, "The note changed before we could add the links. The file is still in the folder.")
        receipts.record(AttachmentReceipt(context: context, copies: ["attachments/A"]), voiceOverEnabled: false)
        let first = try XCTUnwrap(receipts.dismissal)
        receipts.pointer(inside: true)
        receipts.record(mixed, voiceOverEnabled: false)
        XCTAssertNil(receipts.dismissal)
        await first.value
        XCTAssertTrue(receipts.isExpanded)
        XCTAssertEqual(receipts.latest, mixed)
        receipts.pointer(inside: false)
        let closing = try XCTUnwrap(receipts.dismissal)
        await closing.value
        XCTAssertFalse(receipts.isExpanded)
        receipts.record(mixed, voiceOverEnabled: true)
        XCTAssertNil(receipts.dismissal)
        XCTAssertTrue(receipts.isExpanded)
    }

    func testReceiptClosesAfterADelayAndStaysWithinReach() async throws {
        let library = LibraryRecord(displayName: "Notes", rootPath: "/private/tmp/none")
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "A.md"))
        let receipts = AttachmentReceipts(delay: .milliseconds(40))
        receipts.record(AttachmentReceipt(context: context, copies: []))
        XCTAssertNil(receipts.latest)
        let receipt = AttachmentReceipt(context: context, copies: ["attachments/A.stl"], linked: false)
        XCTAssertEqual(receipt.detail, "The note changed before we could add the link. The file is still in the folder.")
        receipts.record(receipt)
        receipts.pointer(inside: true)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(receipts.isExpanded, "Don’t close under the pointer")
        receipts.pointer(inside: false)
        if !NSWorkspace.shared.isVoiceOverEnabled {
            let closed = await waitUntil { !receipts.isExpanded }
            XCTAssertTrue(closed)
        }
        XCTAssertEqual(receipts.latest, receipt)
        if receipts.isExpanded { receipts.toggle() }
        receipts.toggle()
        receipts.pointer(inside: true)
        receipts.pointer(inside: false)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertTrue(receipts.isExpanded, "A message someone reopened waits for them")
    }

    func testInterruptedCopyCanBeFoundFromTheOriginalNote() async {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        let library = LibraryRecord(displayName: "Notes", rootPath: "/private/tmp/none")
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "A.md"))
        let receipts = AttachmentReceipts()
        var warning: String?
        view.attachments = EditorAttachmentController(message: { text, failed in if failed { warning = text } }) {
            .init(copy: { _ in AttachmentResult(markdown: "[A.stl](attachments/A.stl)", copies: ["attachments/A.stl"]) },
                  current: { true }, context: context, receipts: receipts)
        }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.setString("file:///private/tmp/A.stl", forType: .fileURL)
        view.paste(from: board)
        view.isEditable = false
        let warned = await waitUntil { warning != nil }
        XCTAssertTrue(warned)
        XCTAssertEqual(view.string, "")
        XCTAssertEqual(receipts.receipt(for: context.source)?.linked, false)
        XCTAssertEqual(receipts.latest?.copies, ["attachments/A.stl"])
    }

    func testMessageKeepsTheNewLinkVisibleAndFitsNarrowWindows() async throws {
        let source = (0..<60).map { "Line \($0)" }.joined(separator: "\n") + "\n"
        try await withWorkspace(source) { space in
            let view = space.view
            space.window.makeFirstResponder(view)
            space.layout()
            let scroll = try XCTUnwrap(view.enclosingScrollView)
            let height = scroll.frame.height
            try await paste([outside("A very long name for a relief model of the north shore.stl", in: space)], at: source.utf16.count, in: space)
            let caretIsVisible: @MainActor () -> Bool = {
                let caret = view.convert(space.window.convertFromScreen(view.firstRect(forCharacterRange: view.selectedRange(), actualRange: nil)), from: nil)
                return caret.minY >= view.visibleRect.minY && caret.maxY <= view.visibleRect.maxY
            }
            let settled = await waitUntil { space.layout(); return scroll.frame.height < height && view.insertionAwaitingResize == nil }
            XCTAssertTrue(settled)
            XCTAssertTrue(caretIsVisible())
            let hint = try XCTUnwrap(view.modelHint)
            let hinted = await waitUntil { hint.hint == .caret(name: "A very long name for a relief model of the north shore.stl") }
            XCTAssertTrue(hinted)
            for width in [CGFloat(900), 420, 300] {
                space.window.setContentSize(NSSize(width: width, height: 640))
                space.layout()
                let frame = scroll.convert(scroll.bounds, to: space.window.contentView)
                XCTAssertGreaterThan(frame.height, 200, "\(width)")
                XCTAssertLessThanOrEqual(frame.maxX, width + 1, "\(width)")
            }
            // Closing it returns the space. Source has no model hint.
            space.receipts.toggle()
            space.window.setContentSize(NSSize(width: 900, height: 640))
            let returned = await waitUntil { space.layout(); return abs(scroll.frame.height - height) <= 1 }
            XCTAssertTrue(returned, "\(scroll.frame.height) \(height)")
            space.store.sourceEditor.selectMode(.source)
            let plain = await waitUntil { space.layout(); return view.livePreview == nil && hint.hint == nil }
            XCTAssertTrue(plain)
            XCTAssertFalse(view.previewSelectedModel())
        }
    }

    func testModelHintAnswersTheEventsItsTrackingAreaSends() {
        let hint = EditorModelHint()
        // AppKit raises an exception if the owner is missing any of these.
        for selector in [
            #selector(NSResponder.mouseEntered(with:)),
            #selector(NSResponder.mouseMoved(with:)),
            #selector(NSResponder.mouseExited(with:))
        ] {
            XCTAssertTrue(hint.responds(to: selector), "\(selector)")
        }
    }

    func testMessageFitsNarrowWidths() {
        let library = LibraryRecord(displayName: "Notes", rootPath: "/private/tmp/none")
        let context = WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: "A.md"))
        let receipts = AttachmentReceipts()
        let receipt = AttachmentReceipt(context: context, copies: ["attachments/A.stl"])
        let colors = AppearancePreferences.default.snapshot(for: .light).colors
        let host = NSHostingView(rootView: AttachmentReceiptCard(receipt: receipt, receipts: receipts, colors: colors) {})
        for width in [CGFloat(700), 320, 240] {
            host.frame = NSRect(x: 0, y: 0, width: width, height: 200)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThan(host.fittingSize.height, 200)
        }
        func height(at width: CGFloat) -> CGFloat {
            NSHostingView(rootView: AttachmentReceiptCard(receipt: receipt, receipts: receipts, colors: colors) {}.frame(width: width)).fittingSize.height
        }
        // The 24-point button row has 8 points of padding above and below it.
        let wide = height(at: 700)
        XCTAssertGreaterThanOrEqual(wide, 40)
        // A narrow card puts that row under the message, 8 points down.
        XCTAssertGreaterThanOrEqual(height(at: 320), wide + 31)
    }

    @MainActor private final class Widths {
        var metrics: CGFloat = 0
        var accessories: CGFloat = 0
        var metricsFrame = CGRect.zero
        var accessoriesFrame = CGRect.zero
    }

    func testStatusBarKeepsThePositionAndDropsTitlesFirst() async throws {
        try await withWorkspace("") { space in
            let view = space.view
            space.window.makeFirstResponder(view)
            try await paste([outside("Ridge.stl", in: space)], in: space)
            let hint = try XCTUnwrap(view.modelHint)
            let hinted = await waitUntil { hint.hint == .caret(name: "Ridge.stl") }
            XCTAssertTrue(hinted)
            let receipts = space.receipts
            let colors = AppearancePreferences.default.snapshot(for: .light).colors
            let widths = Widths()
            func position() -> some View {
                Text("Ln 1234, Col 56 (789 selected)").font(.system(size: 11, design: .monospaced)).lineLimit(1)
            }
            let ideal = NSHostingView(rootView: position()).fittingSize.width
            let receipt = try XCTUnwrap(receipts.latest)
            @MainActor func fittingWidth(_ view: some View) -> CGFloat { NSHostingView(rootView: view).fittingSize.width }
            @MainActor func actions(hintTitle: Bool, receiptTitle: Bool) -> CGFloat {
                fittingWidth(EditorModelHintView(hint: hint, colors: colors, showsTitle: hintTitle)) + 12
                    + fittingWidth(AttachmentReceiptButton(receipt: receipt, receipts: receipts, colors: colors, showsTitle: receiptTitle))
            }
            let host = NSHostingView(rootView: EditorStatusRow {
                position()
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.metrics = $0 }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("row")) } action: { widths.metricsFrame = $0 }
            } accessories: {
                EditorStatusAccessories(hint: hint, receipt: receipt, receipts: receipts, colors: colors)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { widths.accessories = $0 }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("row")) } action: { widths.accessoriesFrame = $0 }
            }.coordinateSpace(.named("row")))
            let window = NSPanel(contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 30), styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            defer { window.orderOut(nil); window.contentView = nil }
            window.orderBack(nil)
            var shown: [CGFloat] = []
            for width in [CGFloat(700), ideal + 200, ideal + 70] {
                widths.accessories = 0
                window.setContentSize(NSSize(width: width, height: 30))
                let settled = await waitUntil { host.layoutSubtreeIfNeeded(); return widths.accessories > 0 }
                XCTAssertTrue(settled, "\(width)")
                XCTAssertGreaterThanOrEqual(widths.metrics, ideal - 1, "\(width)")
                XCTAssertLessThanOrEqual(widths.metrics + widths.accessories, width, "\(width)")
                shown.append(widths.accessories)
            }
            XCTAssertEqual(shown, shown.sorted(by: >))
            XCTAssertEqual(Set(shown).count, 3, "Each step gives up one title: \(shown)")
            // Each row has room for exactly these two buttons, so neither can be missing.
            let compact = actions(hintTitle: false, receiptTitle: false)
            let expected = [actions(hintTitle: true, receiptTitle: true), actions(hintTitle: true, receiptTitle: false), compact]
            for (width, both) in zip(shown, expected) { XCTAssertEqual(width, both, accuracy: 2.5) }

            // With just enough room for both icons, nothing overlaps or leaves the row.
            window.setContentSize(NSSize(width: 700, height: 30))
            let widened = await waitUntil { host.layoutSubtreeIfNeeded(); return widths.accessories > compact + 10 }
            XCTAssertTrue(widened)
            let tight = ceil(ideal + 24 + compact) + 4
            window.setContentSize(NSSize(width: tight, height: 30))
            let fits = await waitUntil {
                host.layoutSubtreeIfNeeded()
                return abs(widths.accessories - compact) <= 2.5 && widths.accessoriesFrame.maxX <= tight + 1
                    && widths.metricsFrame.minX >= -1 && widths.metricsFrame.maxX <= widths.accessoriesFrame.minX + 1
            }
            XCTAssertTrue(fits, "\(tight) \(widths.metricsFrame) \(widths.accessoriesFrame)")
        }
    }

    func testPreviewButtonStaysWhenKeyboardFocusLeavesTheText() async throws {
        try await withWorkspace("[Ridge](Ridge.stl)\n\n[Peak](Peak.stl)\n\nEnd") { space in
            let view = space.view
            let hint = try XCTUnwrap(view.modelHint)
            space.window.makeFirstResponder(nil)
            view.setSelectedRange(NSRange(location: 2, length: 0))
            hint.update()
            XCTAssertNil(hint.hint, "Don’t offer it before someone is writing")
            space.window.makeFirstResponder(view)
            hint.update()
            XCTAssertEqual(hint.hint, .caret(name: "Ridge.stl"))
            space.window.makeFirstResponder(nil)
            hint.update()
            XCTAssertEqual(hint.hint, .caret(name: "Ridge.stl"))
            var opened: [String] = []
            view.onOpenLink = { opened.append($0) }
            hint.preview()
            XCTAssertEqual(opened, ["Ridge.stl"])

            // Clicking a sidebar also takes focus. The hint still tells the truth.
            space.window.makeFirstResponder(nil)
            hint.update()
            XCTAssertFalse(hint.shortcutWorks)
            space.layout()
            view.textLayoutManager?.textViewportLayoutController.layoutViewport()
            @MainActor func point(at text: String) throws {
                let offset = (view.string as NSString).range(of: text).location + 1
                let rect = try XCTUnwrap(view.livePreview?.glyphRect(at: offset))
                let event = try XCTUnwrap(NSEvent.mouseEvent(
                    with: .mouseMoved, location: view.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil), modifierFlags: [], timestamp: 0,
                    windowNumber: space.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
                ))
                hint.mouseMoved(with: event)
                hint.update()
            }
            try point(at: "Ridge")
            XCTAssertEqual(hint.hint, .caret(name: "Ridge.stl"), "The pointer often rests on the link someone clicked")
            try point(at: "Peak")
            XCTAssertEqual(hint.hint, .pointer(name: "Peak.stl"))
            space.window.makeFirstResponder(view)
            hint.update()
            XCTAssertEqual(hint.hint, .caret(name: "Ridge.stl"))
            XCTAssertTrue(hint.shortcutWorks)
            view.researchCovered = true
            hint.update()
            XCTAssertNil(hint.hint)
            view.researchCovered = false
            space.window.makeFirstResponder(view)
            hint.update()
            XCTAssertEqual(hint.hint, .caret(name: "Ridge.stl"))
            try point(at: "End")
            view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
            hint.update()
            XCTAssertNil(hint.hint)
        }
    }

    func testFoldingUpdatesTheHintUnderAStillPointer() async throws {
        let source = "Start\n\n## Packing\n\nWarm socks.\n\nRain jacket.\n\n## Models\n\n[Ridge](Ridge.stl)\n\nEnd"
        try await withWorkspace(source) { space in
            let view = space.view
            let hint = try XCTUnwrap(view.modelHint)
            let ready = await waitUntil { space.layout(); return view.folding?.buttons.count == 2 }
            XCTAssertTrue(ready)
            space.window.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: 0, length: 0))
            view.textLayoutManager?.textViewportLayoutController.layoutViewport()
            let rect = try XCTUnwrap(view.livePreview?.glyphRect(at: (source as NSString).range(of: "Ridge").location + 1))
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: .mouseMoved, location: view.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: space.window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0
            ))
            hint.mouseMoved(with: event)
            // Wait for the queued update so it can't stand in for the one after folding.
            let pointed = await waitUntil { hint.hint == .pointer(name: "Ridge.stl") }
            XCTAssertTrue(pointed)

            let region = try XCTUnwrap(space.store.folds.model?.regions.first {
                (source as NSString).substring(with: NSRange($0.label.utf16)).contains("Packing")
            })
            view.folding?.toggle(region.id)
            XCTAssertEqual(view.foldFilter?.hidden.count, 1)
            let cleared = await waitUntil { hint.hint == nil }
            XCTAssertTrue(cleared, "Collapsing moved the link away")
            view.folding?.toggle(region.id)
            XCTAssertTrue(view.foldFilter?.hidden.isEmpty ?? true)
            let restored = await waitUntil { hint.hint == .pointer(name: "Ridge.stl") }
            XCTAssertTrue(restored, "Expanding moved the link back")
            XCTAssertEqual(view.selectedRange(), NSRange(location: 0, length: 0))
        }
    }

    func testPreviewButtonDoesNotFollowSomeoneToAnotherNote() async throws {
        try await withWorkspace("[Ridge](Ridge.stl)") { space in
            try writeUTF8("[Peak](Peak.stl)", to: "Trips/Peak.md", in: space.root)
            let view = space.view
            let hint = try XCTUnwrap(view.modelHint)
            space.window.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: 2, length: 0))
            hint.update()
            XCTAssertEqual(hint.hint, .caret(name: "Ridge.stl"))
            space.window.makeFirstResponder(nil)
            space.store.openDocument(DocumentID(libraryID: space.library.id, relativePath: "Trips/Peak.md"))
            await flushDocumentWork(space.store)
            let host = try XCTUnwrap(space.window.contentView)
            let opened = await waitUntil { space.layout(); return self.editorView(in: host)?.string == "[Peak](Peak.stl)" && self.editorView(in: host)?.modelHint != nil }
            XCTAssertTrue(opened)
            let current = try XCTUnwrap(editorView(in: host))
            XCTAssertTrue(space.window.firstResponder !== current)
            let currentHint = try XCTUnwrap(current.modelHint)
            currentHint.update()
            XCTAssertNotNil(current.livePreview?.selectedModel)
            XCTAssertNil(currentHint.hint)
            XCTAssertTrue(space.window.makeFirstResponder(current))
            currentHint.update()
            XCTAssertEqual(currentHint.hint, .caret(name: "Peak.stl"))
        }
    }

    func testMessageOpenForAnotherNoteStillKeepsTheNewLinkVisible() async {
        let library = LibraryRecord(displayName: "Notes", rootPath: "/private/tmp/none")
        func context(_ path: String) -> WikiLibrary {
            WikiLibrary(library: library, source: DocumentID(libraryID: library.id, relativePath: path))
        }
        for (previous, waits) in [("Other.md", true), ("A.md", false)] {
            let view = MarkdownSourceTextView.makeTextKit2Editor()
            let receipts = AttachmentReceipts()
            receipts.record(AttachmentReceipt(context: context(previous), copies: ["attachments/B.stl"]))
            let current = context("A.md")
            view.attachments = EditorAttachmentController(message: { _, _ in }) {
                .init(copy: { _ in AttachmentResult(markdown: "[A.stl](attachments/A.stl)", copies: ["attachments/A.stl"]) },
                      current: { true }, context: current, receipts: receipts)
            }
            let board = NSPasteboard.withUniqueName()
            defer { board.releaseGlobally() }
            board.setString("file:///private/tmp/A.stl", forType: .fileURL)
            view.paste(from: board)
            let recorded = await waitUntil { receipts.latest?.copies == ["attachments/A.stl"] }
            XCTAssertTrue(recorded)
            XCTAssertEqual(view.insertionAwaitingResize != nil, waits, previous)
        }
    }

    func testChordInsideATaskOpensItsModelAndElsewhereTogglesTheTask() async throws {
        let source = "- [ ] Print [Ridge](Ridge.stl) today"
        try await withWorkspace(source) { space in
            let view = space.view
            space.window.makeFirstResponder(view)
            var opened: [String] = []
            view.onOpenLink = { opened.append($0) }
            @MainActor func press() throws -> Bool {
                let window = space.window.windowNumber
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [.option, .command], timestamp: 0, windowNumber: window,
                    context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
                )
                return view.performKeyEquivalent(with: try XCTUnwrap(event))
            }
            view.setSelectedRange(NSRange(location: (source as NSString).range(of: "Ridge").location, length: 0))
            XCTAssertTrue(try press())
            XCTAssertEqual(opened, ["Ridge.stl"])
            XCTAssertEqual(view.string, source)
            XCTAssertEqual(view.accessibilityCustomActions()?.suffix(2).map(\.name), ["Preview model Ridge.stl", "Toggle Task"])
            view.setSelectedRange(NSRange(location: source.utf16.count, length: 0))
            XCTAssertTrue(try press())
            XCTAssertEqual(opened, ["Ridge.stl"])
            XCTAssertTrue(view.string.hasPrefix("- [x]"))
        }
    }
}
