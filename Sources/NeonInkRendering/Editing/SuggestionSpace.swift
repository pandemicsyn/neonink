import AppKit

/// Display-only room below the line holding a suggestion, so wrapped lines never cover the note.
/// Live Preview applies it to its own paragraphs. Source has no paragraph delegate, so this fills in.
@MainActor
public final class SuggestionSpace: NSObject, @MainActor NSTextContentStorageDelegate {
    private weak var view: NSTextView?
    private var caret = 0
    public private(set) var height: CGFloat = 0
    /// Live Preview calls this when something it loaded may have moved the line.
    public var onLayoutChange: (() -> Void)?

    public init(in view: NSTextView) { self.view = view }

    public func reserve(_ height: CGFloat, at caret: Int) {
        guard height != self.height || (height > 0 && caret != self.caret) else { return }
        let previous = self.height > 0 ? paragraphRange(at: self.caret) : nil
        if (height > 0) != (self.height > 0) { followEdits(height > 0) }
        self.height = height
        self.caret = caret
        guard let content = view?.textContentStorage else { return }
        if height > 0, content.delegate == nil { content.delegate = self }
        if height == 0, content.delegate === self { content.delegate = nil }
        let next = height > 0 ? paragraphRange(at: caret) : nil
        if let previous, previous != next { refresh(previous) }
        if let next { refresh(next) }
    }

    public func textContentStorage(_ content: NSTextContentStorage, textParagraphWith range: NSRange) -> NSTextParagraph? {
        content.textStorage.flatMap { paragraph(nil, range: range, storage: $0) }
    }

    func paragraph(_ paragraph: NSTextParagraph?, range: NSRange, storage: NSTextStorage) -> NSTextParagraph? {
        guard height > 0, range.length > 0, caret <= storage.length, paragraphRange(at: caret) == range else { return paragraph }
        let display = NSMutableAttributedString(attributedString: paragraph?.attributedString ?? storage.attributedSubstring(from: range))
        let existing = display.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
        let style = (existing?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
        style.paragraphSpacing += height
        display.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: display.length))
        return NSTextParagraph(attributedString: display)
    }

    /// A finished image drop or a change on disk can edit text above the line. Without this the
    /// wrong paragraph would give its room back.
    private func followEdits(_ on: Bool) {
        let center = NotificationCenter.default
        guard on, let storage = view?.textStorage else { return center.removeObserver(self) }
        center.addObserver(self, selector: #selector(edited(_:)), name: NSTextStorage.didProcessEditingNotification, object: storage)
    }

    @objc private func edited(_ notification: Notification) {
        guard let storage = notification.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
        let end = NSMaxRange(storage.editedRange) - storage.changeInLength
        caret = min(end <= caret ? caret + storage.changeInLength : caret, storage.length)
    }

    private func paragraphRange(at offset: Int) -> NSRange? {
        guard let text = view?.textStorage?.mutableString, offset <= text.length else { return nil }
        return text.paragraphRange(for: NSRange(location: offset, length: 0))
    }

    /// New layout alone reuses the paragraph TextKit cached.
    private func refresh(_ range: NSRange) {
        guard range.length > 0, let content = view?.textContentStorage, let storage = content.textStorage else { return }
        content.performEditingTransaction { storage.edited(.editedAttributes, range: range, changeInLength: 0) }
    }
}
