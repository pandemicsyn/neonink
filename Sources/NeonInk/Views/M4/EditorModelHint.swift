import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

/// Shows how to preview the model link beside the insertion point or under
/// the pointer. The hint lives in the status bar and never moves the text.
@MainActor @Observable
final class EditorModelHint: NSObject {
    enum Hint: Equatable {
        case caret(name: String)
        case pointer(name: String)
    }

    private(set) var hint: Hint?
    /// The editor handles the shortcut only while it has keyboard focus.
    private(set) var shortcutWorks = false
    @ObservationIgnored private weak var view: MarkdownSourceTextView?
    @ObservationIgnored private var tracking: NSTrackingArea?
    @ObservationIgnored private var pointer: NSPoint?
    @ObservationIgnored private var scheduled = false

    /// A tracking area doesn't retain its owner.
    isolated deinit {
        if let tracking { view?.removeTrackingArea(tracking) }
    }

    func attach(_ view: MarkdownSourceTextView) {
        detach()
        self.view = view
        view.modelHint = self
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        view.addTrackingArea(area)
        tracking = area
        refresh()
    }

    func detach() {
        if let tracking { view?.removeTrackingArea(tracking) }
        if view?.modelHint === self { view?.modelHint = nil }
        tracking = nil
        pointer = nil
        view = nil
        if hint != nil { hint = nil }
    }

    /// Selection and theme changes can arrive inside a SwiftUI update.
    /// Coalesce them and publish afterwards.
    func refresh() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            scheduled = false
            update()
        }
    }

    /// A kept hint belongs to one note.
    func reset() {
        if hint != nil { hint = nil }
        refresh()
    }

    func update() {
        var next: Hint?
        let focused = view?.window?.firstResponder === view && view != nil
        if let view, view.onOpenLink != nil, !view.researchCovered, let preview = view.livePreview {
            let selected = preview.selectedModel
            let pointed = pointer.flatMap { preview.modelLink(at: view.convert($0, from: nil)) }
            // Keep the button while keyboard focus moves from the text to it,
            // unless the pointer is on a different link.
            var keepsCaret = false
            if case .caret = hint { keepsCaret = pointed == nil || pointed == selected }
            if let selected, focused || keepsCaret {
                next = .caret(name: selected.name)
            } else if let pointed {
                next = .pointer(name: pointed.name)
            }
        }
        if next != hint { hint = next }
        if focused != shortcutWorks { shortcutWorks = focused }
    }

    func preview() { _ = view?.previewSelectedModel() }

    /// This isn't an NSResponder, so Swift would export these as `mouseEnteredWith:`
    /// and AppKit would raise an exception. Spell out the names AppKit sends.
    @objc(mouseEntered:) func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }

    @objc(mouseMoved:) func mouseMoved(with event: NSEvent) {
        pointer = event.locationInWindow
        refresh()
    }

    @objc(mouseExited:) func mouseExited(with event: NSEvent) {
        pointer = nil
        refresh()
    }
}

struct EditorModelHintView: View {
    let hint: EditorModelHint
    let colors: ThemePaletteColors
    var showsTitle = true

    var body: some View {
        switch hint.hint {
        case .caret(let name):
            Button { hint.preview() } label: {
                HStack(spacing: 4) {
                    Image(systemName: "cube")
                    if showsTitle { Text(hint.shortcutWorks ? "Preview Model ⌥⌘↩" : "Preview Model").lineLimit(1) }
                }
                .foregroundStyle(colors.accent.swiftUIColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .fixedSize()
            .help("Preview “\(name)” in 3D" + (hint.shortcutWorks ? " (⌥⌘↩)" : ""))
            .accessibilityLabel("Preview Model, \(name)")
            .accessibilityIdentifier("editor.model.preview")
        case .pointer:
            Text(showsTitle ? "⌘-click to preview the model" : "⌘-click")
                .font(.system(size: 11))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .lineLimit(1)
                .fixedSize()
                // The link already explains this. VoiceOver has its own action.
                .accessibilityHidden(true)
        case nil: EmptyView()
        }
    }
}

/// Lay out the line and column first. Accessories get the rest of the width.
struct EditorStatusRow<Metrics: View, Accessories: View>: View {
    @ViewBuilder let metrics: Metrics
    @ViewBuilder let accessories: Accessories

    var body: some View {
        HStack(spacing: 12) {
            metrics.layoutPriority(2)
            Spacer(minLength: 0)
            accessories.layoutPriority(1)
        }
    }
}

/// Give up titles before the line and column lose any space.
struct EditorStatusAccessories: View {
    let hint: EditorModelHint
    let receipt: AttachmentReceipt?
    let receipts: AttachmentReceipts?
    let colors: ThemePaletteColors

    var body: some View {
        if hint.hint != nil || receipt != nil {
            ViewThatFits(in: .horizontal) {
                row(hintTitle: true, receiptTitle: true)
                row(hintTitle: true, receiptTitle: false)
                row(hintTitle: false, receiptTitle: false)
            }
        }
    }

    private func row(hintTitle: Bool, receiptTitle: Bool) -> some View {
        HStack(spacing: 12) {
            EditorModelHintView(hint: hint, colors: colors, showsTitle: hintTitle)
            if let receipt, let receipts {
                AttachmentReceiptButton(receipt: receipt, receipts: receipts, colors: colors, showsTitle: receiptTitle)
            }
        }
    }
}
