import AppKit

extension PassageSelectionController {
    func appendSelectionActions(to menu: NSMenu) {
        let summary = selectionSummary
        guard summary.isActionable else { return }
        if menu.items.contains(where: { $0 is PassageMenuItem }) { return }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        let actions: [(String, PassageActionIntent, String)] = [
            ("Private Highlight", .highlight, "highlighter"),
            ("Private Note…", .privateNote, "lock"),
            ("Shared Comment…", .sharedComment, "bubble.left"),
            ("Research Selection…", .research, PassageResearch.symbol)
        ]
        for (title, intent, icon) in actions {
            let item = PassageMenuItem(title: title, action: #selector(PassageMenuItem.invoke), keyEquivalent: "")
            item.target = item
            item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            item.performAction = { [weak self] in
                guard let self, selectionSummary == summary else { return }
                requestSelectionAction(intent)
            }
            menu.addItem(item)
        }
    }
}

private final class PassageMenuItem: NSMenuItem {
    var performAction: (() -> Void)?
    @objc func invoke() { performAction?() }
}
