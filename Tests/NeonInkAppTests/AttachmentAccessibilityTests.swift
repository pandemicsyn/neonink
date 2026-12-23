import AppKit
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class AttachmentAccessibilityTests: XCTestCase {
    func testImageNamesExistingReaderLink() throws {
        _ = NSApplication.shared
        let view = NeonInkTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        let window = NSWindow(contentRect: view.frame, styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.isEditable = false
        let attachment = NSTextAttachment()
        attachment.image = NSImage(size: NSSize(width: 240, height: 100))
        let link = try XCTUnwrap(WikiLink.matches("![[Blue hour.png|North ridge]]").first)
        let text = NSMutableAttributedString(attachment: attachment)
        text.addAttribute(.link, value: try XCTUnwrap(URL(string: link.href)), range: NSRange(location: 0, length: 1))
        view.textStorage?.setAttributedString(text)
        view.layoutManager?.ensureLayout(for: try XCTUnwrap(view.textContainer))
        let links = (view.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityProtocol }.filter { $0.accessibilityRole() == .link }
        XCTAssertEqual(links.count, 1)
        XCTAssertEqual(links.first?.accessibilityTitle(), "North ridge")
        XCTAssertEqual(links.first?.accessibilityHelp(), "Show attachment options")
    }

    func testLiveActionFollowsCaretAndRejectsStaleImage() throws {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let document = LivePreviewDocument(fileURL: root.appendingPathComponent("Note.md"), libraryRoot: root)
        view.string = "Other\n![[Blue hour.png|240]]"
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        view.setPresentation(document, theme: AppearancePreferences.default.snapshot(for: .light))
        defer { view.livePreview?.detach() }
        var opened: String?
        view.onOpenLink = { opened = $0 }
        let action = try XCTUnwrap(view.accessibilityCustomActions()?.first { $0.name == "Show attachment options for Blue hour.png, image attachment" })
        let caret = view.firstRect(forCharacterRange: view.selectedRange(), actualRange: nil)
        let local = view.convert(window.convertFromScreen(caret), from: nil)
        XCTAssertTrue(action.handler?() == true)
        XCTAssertGreaterThan(view.linkPoint.y, 0)
        XCTAssertEqual(view.linkPoint.y, local.midY, accuracy: 1)
        XCTAssertEqual(opened.flatMap(WikiLink.decode)?.path, "Blue hour.png")
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertFalse(action.handler?() == true)
    }
}
