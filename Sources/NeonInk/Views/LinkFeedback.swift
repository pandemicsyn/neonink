import AppKit
import NeonInkCore
import SwiftUI

struct UnavailableLink {
    let href: String
    let source: DocumentID
    let revision: String?
    let name: String
    private let knownAttachment: Bool

    init(href: String, source: DocumentID, revision: String?, knownAttachment: Bool = false) {
        self.knownAttachment = knownAttachment
        self.href = href
        self.source = source
        self.revision = revision
        let path = WikiLink.decode(href)?.path ?? URLComponents(string: href)?.path ?? href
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

    func clear() {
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
        popover.show(relativeTo: anchor, of: view, preferredEdge: .maxY)
    }

    @objc private func invalidate() { clear() }

    @objc private func reopen() {
        guard let marker else { return }
        popover?.show(relativeTo: marker.bounds, of: marker, preferredEdge: .maxY)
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
            if let view, let window = view.window, passageSelection.linkIndex < (view.textStorage?.length ?? 0) {
                let rect = view.firstRect(forCharacterRange: NSRange(location: passageSelection.linkIndex, length: 1), actualRange: nil)
                let local = view.convert(window.convertFromScreen(rect), from: nil)
                point = NSPoint(x: local.midX, y: local.midY)
            } else { point = nil }
        }
        let content = UnavailableLinkView(reference: reference, library: library.displayName, offline: offlineLibraryIDs.contains(library.id),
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
            searchQuery = (reference.name as NSString).deletingPathExtension
            selectSearch(scope: .library(library.id))
        } else if let wiki = WikiLink.decode(reference.href) {
            followWiki(wiki, source: reference.source, library: library, retry: true)
        } else {
            handleLinkTap(rawHref: reference.href)
        }
    }
}
