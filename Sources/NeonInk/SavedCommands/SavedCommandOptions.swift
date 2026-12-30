import AppKit
import SwiftUI

/// A SwiftUI menu can't open from a keyboard command. This native button
/// opens the same menu for a click, VoiceOver or a request from the list.
struct SavedCommandOptions: NSViewRepresentable {
    let name: String
    /// A new value opens the menu once.
    let request: UUID?
    let edit: () -> Void
    let duplicate: () -> Void
    let delete: () -> Void

    @MainActor final class Coordinator: NSObject {
        var options: SavedCommandOptions
        var handled: UUID?

        init(_ options: SavedCommandOptions) {
            self.options = options
            handled = options.request
        }

        @objc func open(_ button: NSButton) {
            let menu = NSMenu()
            for (title, action) in [("Edit", #selector(edit)), ("Duplicate", #selector(duplicate)), ("Delete…", #selector(delete))] {
                menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
            }
            menu.popUp(positioning: menu.items.first, at: NSPoint(x: 0, y: button.isFlipped ? button.bounds.maxY : 0), in: button)
        }

        @objc private func edit() { options.edit() }
        @objc private func duplicate() { options.duplicate() }
        @objc private func delete() { options.delete() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: "ellipsis.circle", accessibilityDescription: nil) ?? NSImage(),
                              target: context.coordinator, action: #selector(Coordinator.open))
        button.isBordered = false
        button.setAccessibilityRole(.menuButton)
        button.toolTip = "More actions (→)"
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        let coordinator = context.coordinator
        coordinator.options = self
        button.setAccessibilityLabel("More actions for " + name)
        guard let request, request != coordinator.handled else { return }
        coordinator.handled = request
        // Menu tracking blocks, so wait until this view update finishes.
        Task { [weak button] in
            guard let button, button.window != nil else { return }
            coordinator.open(button)
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSButton, context: Context) -> CGSize? {
        CGSize(width: 24, height: 24)
    }
}
