import AppKit
import NeonInkCore
import NeonInkRendering

@MainActor
final class PreviewTextView: NSTextView {
    weak var preview: MarkdownLivePreview?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 1, event.modifierFlags.intersection([.shift, .command, .option]).isEmpty,
           preview?.handleClick(at: convert(event.locationInWindow, from: nil)) == true { return }
        super.mouseDown(with: event)
    }
}

/// A standalone harness for the same display code used in the app.
@MainActor
final class Editor: NSObject, NSTextViewDelegate {
    let scroll = NSScrollView()
    let view = PreviewTextView(usingTextLayoutManager: true)
    let live: MarkdownLivePreview

    init(_ window: NSWindow, source: String, preview: Bool, document: URL = sampleURL) {
        let appearance: ThemeAppearance = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .dark : .light
        let theme = AppearancePreferences.default.snapshot(for: appearance)
        let context = LivePreviewDocument(fileURL: document, libraryRoot: document.deletingLastPathComponent())
        live = MarkdownLivePreview(document: context, theme: theme)
        super.init()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false
        window.contentView = scroll
        view.frame = scroll.bounds
        view.autoresizingMask = [.width]
        view.isVerticallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainerInset = NSSize(width: 40, height: 24)
        view.isRichText = false
        view.allowsUndo = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.smartInsertDeleteEnabled = false
        let attributes = MarkdownLivePreview.bodyAttributes(for: theme)
        view.backgroundColor = theme.colors.readerBackground.nsColor
        view.textStorage?.setAttributedString(NSAttributedString(string: source, attributes: attributes))
        view.setSelectedRange(NSRange(location: 0, length: 0))
        view.typingAttributes = attributes
        view.delegate = self
        scroll.documentView = view
        window.makeFirstResponder(view)
        if preview { setPreview(true) }
    }

    func setPreview(_ enabled: Bool) {
        view.preview = enabled ? live : nil
        if enabled {
            live.attach(to: view)
            live.selectionDidChange()
        } else {
            live.detach()
        }
        view.scrollRangeToVisible(view.selectedRange())
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        view.preview?.selectionDidChange()
    }
}
