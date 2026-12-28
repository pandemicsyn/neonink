import AppKit
@testable import NeonInk
@testable import NeonInkCore
@testable import NeonInkRendering
import XCTest

@MainActor
final class AttachmentAccessibilityTests: XCTestCase {
    func testLinkPopoverClaimsOnlyDismissAndRetryOutsideTextComposition() {
        XCTAssertEqual(LinkFeedback.command(key: 53, modifiers: [], composing: false), .dismiss)
        XCTAssertEqual(LinkFeedback.command(key: 36, modifiers: [], composing: false), .retry)
        XCTAssertEqual(LinkFeedback.command(key: 76, modifiers: .numericPad, composing: false), .retry)
        for key: UInt16 in [36, 53, 76] {
            XCTAssertEqual(LinkFeedback.command(key: key, modifiers: [], composing: false, repeating: true), .consumeRepeat)
            XCTAssertNil(LinkFeedback.command(key: key, modifiers: [], composing: true))
            XCTAssertNil(LinkFeedback.command(key: key, modifiers: [], composing: true, repeating: true))
            for flags: NSEvent.ModifierFlags in [.command, .shift, .option, .control, .function] {
                XCTAssertNil(LinkFeedback.command(key: key, modifiers: flags, composing: false))
                XCTAssertNil(LinkFeedback.command(key: key, modifiers: flags, composing: false, repeating: true))
            }
        }
        for key: UInt16 in [0, 48, 49, 125, 126] {
            XCTAssertNil(LinkFeedback.command(key: key, modifiers: [], composing: false))
        }
    }

    func testDismissAndRetryRepeatsEndOnReleaseOrTheNextPress() {
        for key: UInt16 in [36, 53, 76] {
            XCTAssertEqual(LinkFeedback.heldKeyAction(held: key, key: key, keyUp: false, repeating: true), .consume)
            XCTAssertEqual(LinkFeedback.heldKeyAction(held: key, key: 48, keyUp: true, repeating: false), .pass)
            XCTAssertEqual(LinkFeedback.heldKeyAction(held: key, key: 48, keyUp: false, repeating: true), .pass)
            XCTAssertEqual(LinkFeedback.heldKeyAction(held: key, key: key, keyUp: true, repeating: false), .finish)
            XCTAssertEqual(LinkFeedback.heldKeyAction(held: key, key: 48, keyUp: false, repeating: false), .finish)
            XCTAssertEqual(LinkFeedback.heldKeyAction(held: key, key: key, keyUp: false, repeating: false), .finish)
        }
    }

    func testExtensionlessImageHasLiveKeyboardActionAndNamedRecovery() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = LibraryRecord(displayName: "Field Notes", rootPath: root.path)
        let source = DocumentID(libraryID: library.id, relativePath: "Notes/Trip.md")
        let context = WikiLibrary(library: library, source: source)
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        view.string = "![](../Sky)"
        view.setSelectedRange(NSRange(location: 3, length: 0))
        let document = LivePreviewDocument(fileURL: root.appendingPathComponent(source.relativePath), libraryRoot: root, wiki: context)
        view.setPresentation(document, theme: AppearancePreferences.default.snapshot(for: .light))
        defer { view.livePreview?.detach() }
        let href = try XCTUnwrap(view.livePreview?.selectedAttachment?.href)
        XCTAssertEqual(MarkdownAttachment.path(href, from: source.relativePath), "Sky")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        XCTAssertTrue(window.makeFirstResponder(view))
        var opened: [String] = []
        view.onOpenLink = { opened.append($0) }
        let press = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.option, .command], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        ))
        XCTAssertTrue(view.performKeyEquivalent(with: press))
        XCTAssertEqual(opened.map { MarkdownAttachment.path($0, from: source.relativePath) }, ["Sky"])
        for link in [href, AttachmentAction.download("Sky", from: source)] {
            let feedback = UnavailableLink(href: link, source: source, revision: nil)
            XCTAssertEqual(feedback.name, "Sky")
            XCTAssertEqual(feedback.kind, "Attachment")
        }
        XCTAssertEqual(UnavailableLink(href: "Sky", source: source, revision: nil).kind, "Note")
    }

    func testImageNamesExistingReaderLink() throws {
        _ = NSApplication.shared
        let view = NeonInkTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        let window = NSWindow(contentRect: view.frame, styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.isEditable = false
        let link = try XCTUnwrap(WikiLink.matches("![[Blue hour.png|North ridge]]").first)
        let text = NSMutableAttributedString()
        for href in [link.href, MarkdownAttachment.href(for: "Images/Harbor.png")] {
            let attachment = NSTextAttachment()
            attachment.image = NSImage(size: NSSize(width: 240, height: 100))
            let image = NSMutableAttributedString(attachment: attachment)
            image.addAttribute(.link, value: try XCTUnwrap(URL(string: href)), range: NSRange(location: 0, length: 1))
            text.append(image)
            text.append(NSAttributedString(string: "\n"))
        }
        view.textStorage?.setAttributedString(text)
        view.layoutManager?.ensureLayout(for: try XCTUnwrap(view.textContainer))
        let links = (view.accessibilityChildren() ?? []).compactMap { $0 as? NSAccessibilityProtocol }.filter { $0.accessibilityRole() == .link }
        XCTAssertEqual(links.count, 2)
        for child in links {
            let href = try XCTUnwrap(child.accessibilityURL()).absoluteString
            XCTAssertEqual(child.accessibilityTitle(), WikiLink.decode(href) == nil ? "Harbor.png, image attachment" : "North ridge")
        }
        XCTAssertEqual(links.filter { $0.accessibilityTitle() == "North ridge" }.count, 1)
        XCTAssertTrue(links.allSatisfy { $0.accessibilityHelp() == "Show attachment options" })
    }

    func testLiveActionFollowsCaretAndRejectsStaleImage() throws {
        let view = MarkdownSourceTextView.makeTextKit2Editor()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 500, height: 300), styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let document = LivePreviewDocument(fileURL: root.appendingPathComponent("Note.md"), libraryRoot: root)
        view.string = "Other\n![[Blue hour.png|240]]\n![[Harbor.png]]"
        view.setSelectedRange(NSRange(location: NSMaxRange((view.string as NSString).range(of: "|240]]")), length: 0))
        view.setPresentation(document, theme: AppearancePreferences.default.snapshot(for: .light))
        defer { view.livePreview?.detach() }
        var opened: [String] = []
        view.onOpenLink = { opened.append($0) }
        let action = try XCTUnwrap(view.accessibilityCustomActions()?.first { $0.name == "Show attachment options for Blue hour.png, image attachment" })
        let caret = view.firstRect(forCharacterRange: view.selectedRange(), actualRange: nil)
        let local = view.convert(window.convertFromScreen(caret), from: nil)
        XCTAssertTrue(action.handler?() == true)
        XCTAssertGreaterThan(view.linkPoint.y, 0)
        XCTAssertEqual(view.linkPoint.y, local.midY, accuracy: 1)
        XCTAssertEqual(opened.map { WikiLink.decode($0)?.path }, ["Blue hour.png"])
        view.setSelectedRange(NSRange(location: 0, length: 0))
        XCTAssertFalse(action.handler?() == true)
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        XCTAssertEqual(view.livePreview?.selectedAttachment.flatMap { WikiLink.decode($0.href) }?.path, "Harbor.png")
        XCTAssertFalse(action.handler?() == true, "The action belongs to the first image")
        XCTAssertEqual(opened.count, 1)
    }
}
