import AppKit
import WebKit

/// Keep selection and copying available without handing report links to
/// Quick Look, Downloads, or the default browser.
public final class IsolatedHTMLWebView: WKWebView {
    override public init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        super.allowsLinkPreview = false
        allowsBackForwardNavigationGestures = false
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override public var allowsLinkPreview: Bool {
        get { false }
        set { super.allowsLinkPreview = false }
    }

    override public func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        menu.allowsContextMenuPlugIns = false
        menu.automaticallyInsertsWritingToolsItems = false
        for item in menu.items where !Self.isTextAction(item) {
            menu.removeItem(item)
        }
    }

    private static func isTextAction(_ item: NSMenuItem) -> Bool {
        guard !item.hasSubmenu else { return false }
        switch item.identifier?.rawValue {
        case "WKMenuItemIdentifierCopy", "WKMenuItemIdentifierSelectAll": return true
        case "copy:", "selectAll:", nil:
            return item.action == #selector(NSText.copy(_:)) || item.action == #selector(NSResponder.selectAll(_:))
        default: return false
        }
    }
}
