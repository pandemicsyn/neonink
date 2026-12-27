import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct UnavailableLink {
    let href: String
    let source: DocumentID
    let revision: String?
    let name: String
    private let knownAttachment: Bool

    init(href: String, source: DocumentID, revision: String?, knownAttachment: Bool = false) {
        let asset = AttachmentAction.target(href, from: source) ?? MarkdownAttachment.path(href, from: source.relativePath)
        self.knownAttachment = knownAttachment || asset != nil
        self.href = href
        self.source = source
        self.revision = revision
        let path = asset ?? WikiLink.decode(href)?.path ?? URLComponents(string: href)?.path ?? href
        name = (path as NSString).lastPathComponent
    }

    var kind: String {
        if knownAttachment { return "Attachment" }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty || DocumentFormat.from(fileExtension: ext) != nil ? "Note" : "Attachment"
    }
}

struct UnavailableLinkView: View {
    let reference: UnavailableLink
    let library: String
    let offline: Bool
    let retry: () -> Void
    let search: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(reference.name, systemImage: "exclamationmark.triangle").font(.headline)
                .lineLimit(3).truncationMode(.middle)
            Text(offline ? "Reconnect \(library) and try again." : "\(reference.kind) unavailable in \(library). Check the name or try again.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Retry", action: retry).keyboardShortcut(.defaultAction)
                Button("Search This Library", action: search).disabled(offline)
            }
        }.padding(16).frame(width: 302, alignment: .leading)
    }
}

/// The popover and gutter indicator never participate in text layout.
@MainActor final class LinkFeedback: NSObject {
    private(set) var reference: UnavailableLink?
    var editorPoint: NSPoint?
    private var popover: NSPopover?
    private var marker: NSButton?
    private var keyMonitor: Any?
    private var releaseMonitor: Any?
    private var retry: (() -> Void)?

    isolated deinit {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        if let releaseMonitor { NSEvent.removeMonitor(releaseMonitor) }
    }

    func clear() {
        stopHandlingKeys()
        retry = nil
        NotificationCenter.default.removeObserver(self)
        marker?.removeFromSuperview()
        marker = nil
        popover?.close()
        popover = nil
        reference = nil
    }

    func show(_ reference: UnavailableLink, in view: NSTextView?, point: NSPoint?, content: UnavailableLinkView) {
        clear()
        self.reference = reference
        let label = "\(reference.kind) unavailable, \(reference.name)"
        AccessibilityNotification.Announcement(label).post()
        guard let view, let window = view.window else { return }
        let position = point ?? view.visibleRect.origin
        var anchor = NSRect(x: position.x, y: position.y - 7, width: 4, height: 16)
        if !view.visibleRect.intersects(anchor) {
            anchor = NSRect(x: view.visibleRect.midX, y: view.visibleRect.minY + 12, width: 4, height: 16)
        } else {
            let button = NSButton(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: label)!, target: self, action: #selector(reopen))
            button.isBordered = false
            button.contentTintColor = .systemOrange
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.frame = NSRect(x: 4, y: anchor.midY - 9, width: 18, height: 18)
            view.addSubview(button)
            marker = button
        }
        view.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(invalidate), name: NSView.frameDidChangeNotification, object: view)
        NotificationCenter.default.addObserver(self, selector: #selector(invalidate), name: NSText.didChangeNotification, object: view)
        NotificationCenter.default.addObserver(self, selector: #selector(invalidate), name: NSWindow.didResizeNotification, object: window)
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: content)
        self.popover = popover
        retry = content.retry
        NotificationCenter.default.addObserver(self, selector: #selector(stopHandlingKeys), name: NSPopover.willCloseNotification, object: popover)
        present(relativeTo: anchor, of: view)
    }

    enum Command { case dismiss, retry, consumeRepeat }

    static func command(key: UInt16, modifiers: NSEvent.ModifierFlags, composing: Bool, repeating: Bool = false) -> Command? {
        guard !composing, modifiers.isDisjoint(with: [.command, .option, .control, .shift, .function]) else { return nil }
        switch key {
        case 53: return repeating ? .consumeRepeat : .dismiss
        case 36, 76: return repeating ? .consumeRepeat : .retry
        default: return nil
        }
    }

    private func present(relativeTo anchor: NSRect, of view: NSView) {
        guard let popover, let window = view.window else { return }
        stopHandlingKeys()
        popover.show(relativeTo: anchor, of: view, preferredEdge: .maxY)
        // A transient popover can leave the host's search or filter field key.
        // Handle only plain Escape and Return before they reach that field.
        guard popover.isShown else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window, weak popover] event in
            guard let self, let window, let popover, popover.isShown, let recipient = event.window,
                  recipient === window || recipient === popover.contentViewController?.view.window,
                  recipient.isKeyWindow, recipient.attachedSheet == nil,
                  let command = Self.command(key: event.keyCode, modifiers: event.modifierFlags,
                                             composing: (recipient.firstResponder as? NSTextView)?.hasMarkedText() == true,
                                             repeating: event.isARepeat) else { return event }
            if !event.isARepeat {
                self.waitForRelease(of: event.keyCode)
                // A key popover can have its own focused control. Let it
                // handle the initial press, then suppress any repeats.
                if recipient !== window { return event }
            }
            switch command {
            case .dismiss: popover.performClose(nil)
            case .retry: self.retry?()
            case .consumeRepeat: break
            }
            return nil
        }
    }

    enum HeldKeyAction { case finish, pass, consume }

    static func heldKeyAction(held: UInt16, key: UInt16, keyUp: Bool, repeating: Bool) -> HeldKeyAction {
        if keyUp { return key == held ? .finish : .pass }
        guard repeating else { return .finish }
        return key == held ? .consume : .pass
    }

    /// Retry may replace the popover with a sheet whose default action opens
    /// an attachment. Follow only this held key across that window change.
    private func waitForRelease(of key: UInt16) {
        if let releaseMonitor { NSEvent.removeMonitor(releaseMonitor) }
        releaseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }
            let action = Self.heldKeyAction(held: key, key: event.keyCode, keyUp: event.type == .keyUp,
                                            repeating: event.type == .keyDown && event.isARepeat)
            switch action {
            case .finish:
                if let releaseMonitor = self.releaseMonitor { NSEvent.removeMonitor(releaseMonitor) }
                self.releaseMonitor = nil
            case .consume: return nil
            case .pass: break
            }
            return event
        }
    }

    @objc private func stopHandlingKeys() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    @objc private func invalidate() { clear() }

    @objc private func reopen() {
        guard let marker else { return }
        present(relativeTo: marker.bounds, of: marker)
    }
}

extension AppStore {
    func unavailableReference(_ href: String, knownAttachment: Bool = false) {
        guard let source = currentDocumentID, let library = library(for: source.libraryID) else { return }
        let reference = UnavailableLink(href: href, source: source, revision: currentDocumentRevision, knownAttachment: knownAttachment)
        let view: NSTextView?
        let point: NSPoint?
        if sourceEditor.isEditing {
            let editor = sourceEditor.readingPosition.view
            view = editor
            point = linkFeedback.editorPoint
        } else {
            view = passageSelection.linkView
            let index = (view as? NeonInkTextView)?.reader?.projection.displayed(passageSelection.linkIndex) ?? passageSelection.linkIndex
            if let view, let window = view.window, index < (view.textStorage?.length ?? 0) {
                let rect = view.firstRect(forCharacterRange: NSRange(location: index, length: 1), actualRange: nil)
                let local = view.convert(window.convertFromScreen(rect), from: nil)
                point = NSPoint(x: local.midX, y: local.midY)
            } else { point = nil }
        }
        let content = UnavailableLinkView(reference: reference, library: libraryLabel(for: library.id), offline: offlineLibraryIDs.contains(library.id),
                                          retry: { [weak self] in self?.recoverReference(reference, search: false) },
                                          search: { [weak self] in self?.recoverReference(reference, search: true) })
        linkFeedback.show(reference, in: view, point: point, content: content)
    }

    func recoverReference(_ reference: UnavailableLink, search: Bool) {
        linkFeedback.clear()
        guard currentDocumentID == reference.source, currentDocumentRevision == reference.revision,
              let library = library(for: reference.source.libraryID) else { return }
        if search, !offlineLibraryIDs.contains(library.id) {
            isDistractionFree = false
            replaceSearchQuery((reference.name as NSString).deletingPathExtension, scope: .library(library.id))
        } else if let wiki = WikiLink.decode(reference.href) {
            followWiki(wiki, source: reference.source, library: library, retry: true)
        } else {
            handleLinkTap(rawHref: reference.href)
        }
    }
}
