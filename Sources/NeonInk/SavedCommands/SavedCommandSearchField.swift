import AppKit
import SwiftUI

/// Handle list navigation where AppKit interprets the field editor's keys.
/// A handled command must never also move the caret or submit the field.
struct SavedCommandSearchField: NSViewRepresentable {
    let placeholder: String
    @Binding var text: String
    var focusRequest = 0
    let move: (Int) -> Void
    let submit: () -> Void
    let cancel: () -> Void
    var actions: (() -> Bool)?

    final class Field: NSTextField, NSTextFieldDelegate {
        var owner: SavedCommandSearchField?
        var focusedRequest: Int?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            requestFocus()
        }

        func requestFocus() {
            guard window != nil, focusedRequest != owner?.focusRequest else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let owner, let window, focusedRequest != owner.focusRequest,
                      window.makeFirstResponder(self) else { return }
                focusedRequest = owner.focusRequest
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            owner?.text = stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard let owner, !textView.hasMarkedText() else { return false }
            if let event = NSApp.currentEvent, event.type == .keyDown,
               !event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) { return false }
            switch selector {
            case #selector(NSResponder.moveUp(_:)): owner.move(-1)
            case #selector(NSResponder.moveDown(_:)): owner.move(1)
            case #selector(NSResponder.moveRight(_:)):
                guard QuickOpenSheet.canShowActions(query: owner.text, text: textView.string, selection: textView.selectedRange()) else { return false }
                return owner.actions?() == true
            case #selector(NSResponder.insertNewline(_:)):
                if !QuickOpenSheet.repeatingKey { owner.submit() }
            case #selector(NSResponder.cancelOperation(_:)):
                if !QuickOpenSheet.repeatingKey { owner.cancel() }
            default: return false
            }
            return true
        }
    }

    func makeNSView(context: Context) -> Field {
        let field = Field()
        field.delegate = field
        field.bezelStyle = .roundedBezel
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.placeholderString = placeholder
        field.setAccessibilityLabel(placeholder)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    func updateNSView(_ field: Field, context: Context) {
        field.owner = self
        if field.currentEditor() == nil, field.stringValue != text { field.stringValue = text }
        field.requestFocus()
    }
}
