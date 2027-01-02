import AVKit
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor final class ReaderVideoTests: XCTestCase {
    func testLivePlayerFollowsParagraphAndCaret() async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let library = LibraryRecord(displayName: "Clips", rootPath: root.path)
        let source = DocumentID(libraryID: library.id, relativePath: "Trip.md")
        let context = WikiLibrary(library: library, source: source)
        let demo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("demo/media/Neon-Ink-Lagoon.mp4")
        try FileManager.default.copyItem(at: demo, to: root.appendingPathComponent("Lake.mp4"))
        let editor = MarkdownSourceTextView.makeTextKit2Editor()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 520), styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = editor
        defer { editor.livePreview?.detach(); window.contentView = nil }
        let markdown = "# Reflections\n\nFrom the shore.\n\n![Reflections](Lake.mp4)\n\nEvening"
        editor.string = markdown
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        editor.setPresentation(.init(fileURL: root.appendingPathComponent("Trip.md"), libraryRoot: root, wiki: context), theme: AppearancePreferences.default.snapshot(for: .light))
        let layout = try XCTUnwrap(editor.textLayoutManager)
        for _ in 0..<100 where editor.videoViews.isEmpty {
            layout.ensureLayout(for: layout.documentRange)
            editor.layoutSubtreeIfNeeded()
            editor.updateVideos()
            try await Task.sleep(for: .milliseconds(20))
        }
        let offset = (markdown as NSString).range(of: "![").location
        let video = try XCTUnwrap(editor.videoViews[offset])
        XCTAssertGreaterThan(video.frame.minY, editor.textContainerOrigin.y + 30)
        XCTAssertEqual(video.frame.width, 480)
        let cursorArea = try XCTUnwrap(video.trackingAreas.first { $0.owner === video && $0.options.contains(.cursorUpdate) })
        XCTAssertTrue(cursorArea.options.contains(.inVisibleRect))
        let hover = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0))
        NSCursor.iBeam.push()
        video.cursorUpdate(with: hover)
        let pointer = NSCursor.current
        NSCursor.pop()
        XCTAssertEqual(pointer, NSCursor.arrow)
        XCTAssertEqual(video.accessibilityLabel(), "Reflections")
        editor.insertText("New paragraph.\n\n", replacementRange: NSRange(location: 0, length: 0))
        layout.ensureLayout(for: layout.documentRange)
        editor.updateVideos()
        let shifted = (editor.string as NSString).range(of: "![").location
        XCTAssertGreaterThan(shifted, offset)
        XCTAssertTrue(editor.videoViews[shifted] === video)
        editor.setSelectedRange(NSRange(location: shifted + 2, length: 0))
        editor.livePreview?.selectionDidChange()
        layout.ensureLayout(for: layout.documentRange)
        editor.updateVideos()
        XCTAssertTrue(editor.videoViews.isEmpty)
        XCTAssertEqual(editor.string, "New paragraph.\n\n" + markdown)
    }

    func testLocalMP4Playback() async throws {
        _ = NSApplication.shared
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let demo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("demo/media/Neon-Ink-Lagoon.mp4")
        try FileManager.default.copyItem(at: demo, to: root.appendingPathComponent("Lake.MP4"))
        let source = "![Reflection](Lake.MP4)\n\n![[Lake.MP4|240]]\n\n[Link](Lake.MP4)\n\n![[Missing.mp4]]"
        let (loaded, _) = try await renderMarkdown(source, in: root)
        let library = LibraryRecord(id: loaded.id.libraryID, displayName: "Test", rootPath: root.path)
        let theme = AppearancePreferences.default.snapshot(for: .light)
        let images = WikiImages(WikiLibrary(library: library, source: loaded.id))
        let doc = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: [], snapshot: theme, contentWidth: 360, images: images)
        XCTAssertTrue(doc.attributedString.string.contains("File not found"))
        XCTAssertTrue(doc.attributedString.string.contains("Link"))
        func presentation(_ document: RenderedMarkdownDocument) -> SelectableReaderView {
            SelectableReaderView(renderedDocument: document, sourceText: source, sourceRevision: nil, documentFormat: .markdown, isSourceMode: false, themeSnapshot: theme, findMatches: [], activeFindMatchIndex: 0, findRevision: 0, scrollTarget: nil, scrollRequestRevision: 0, onContentWidthChange: { _ in }, onReadingPositionChange: { _, _ in }, onLinkTap: { _ in })
        }
        let parent = presentation(doc)
        let coordinator = parent.makeCoordinator()
        let scroll = coordinator.makeScrollView()
        scroll.frame = NSRect(x: 0, y: 0, width: 400, height: 640)
        let window = NSWindow(contentRect: scroll.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = scroll
        defer { window.contentView = nil }
        scroll.layoutSubtreeIfNeeded()
        coordinator.applyViewUpdate(parent)
        let reader = try XCTUnwrap(coordinator.textView)
        let views = reader.videoViews.values.sorted { $0.frame.minY < $1.frame.minY }
        XCTAssertEqual(views.count, 2)
        let first = try XCTUnwrap(views.first)
        XCTAssertGreaterThan(first.frame.width, 240)
        XCTAssertLessThanOrEqual(first.frame.width, 360)
        XCTAssertEqual(views.last?.frame.width, 240)
        XCTAssertLessThan(first.frame.maxY, try XCTUnwrap(views.last?.frame.minY))
        let player = try XCTUnwrap(first.player)
        let item = try XCTUnwrap(player.currentItem)
        for _ in 0..<200 where item.status == .unknown { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(item.status, .readyToPlay, String(describing: item.error))
        XCTAssertEqual(player.rate, 0)
        let sought = await player.seek(to: CMTime(seconds: 1, preferredTimescale: 600))
        XCTAssertTrue(sought)
        player.isMuted = true
        player.play()
        for _ in 0..<100 where player.currentTime().seconds <= 1 { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertGreaterThan(player.currentTime().seconds, 1)
        let resized = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: [], snapshot: theme, contentWidth: 300, images: images)
        coordinator.applyViewUpdate(presentation(resized))
        XCTAssertTrue(reader.videoViews[0] === first)
        XCTAssertGreaterThan(player.currentTime().seconds, 1)
        XCTAssertNotNil(first.actionPopUpButtonMenu)
        reader.researchCovered = true
        XCTAssertEqual(player.rate, 0)
        reader.researchCovered = false
        try Data("replacement".utf8).write(to: root.appendingPathComponent("Lake.MP4"), options: .atomic)
        let replaced = await MarkdownDocumentRenderer.render(document: try XCTUnwrap(loaded.parsedDocument), outline: [], snapshot: theme, contentWidth: 300, images: images)
        coordinator.applyViewUpdate(presentation(replaced))
        XCTAssertNotNil(reader.videoViews[0])
        XCTAssertFalse(reader.videoViews[0] === first)
        SelectableReaderView.dismantleNSView(scroll, coordinator: coordinator)
        XCTAssertEqual(player.rate, 0)
        XCTAssertTrue(reader.videoViews.isEmpty)
    }
}
