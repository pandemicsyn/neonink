import AppKit
import NeonInkCore
import SwiftUI

final class NeonInkLayoutManager: NSLayoutManager {
    var codeBlockRanges: [NSRange] = []
    var blockquoteRanges: [NSRange] = []
    var codeBackgroundColor: NSColor = .quaternaryLabelColor
    var codeBorderColor: NSColor = .separatorColor
    var blockquoteTintColor: NSColor = .clear

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)

        guard let textContainer = textContainers.first else { return }
        let visibleCharRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)

        if !codeBlockRanges.isEmpty {
            for charRange in codeBlockRanges {
                let intersection = NSIntersectionRange(charRange, visibleCharRange)
                guard intersection.length > 0 else { continue }
                let glyphRange = self.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
                guard glyphRange.length > 0 else { continue }
                var rect = boundingRect(forGlyphRange: glyphRange, in: textContainer)
                rect.origin.x = origin.x + 2
                rect.origin.y += origin.y - 6
                rect.size.width = max(rect.width, textContainer.containerSize.width - 4)
                rect.size.height += 12

                let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
                codeBackgroundColor.setFill()
                path.fill()
                codeBorderColor.withAlphaComponent(0.6).setStroke()
                path.lineWidth = 1
                path.stroke()
            }
        }
    }
}

final class NeonInkTextView: NSTextView {
    var onLinkTap: ((String) -> Void)?

    override func clicked(onLink link: Any, at charIndex: Int) {
        if let url = link as? URL {
            onLinkTap?(url.absoluteString)
        } else if let str = link as? String {
            onLinkTap?(str)
        } else {
            super.clicked(onLink: link, at: charIndex)
        }
    }
}

struct SelectableReaderView: NSViewRepresentable {
    let renderedDocument: RenderedMarkdownDocument?
    let sourceText: String?
    let sourceRevision: String?
    let documentFormat: DocumentFormat
    let isSourceMode: Bool
    let themeSnapshot: ResolvedThemeSnapshot
    let findMatches: [NSRange]
    let activeFindMatchIndex: Int
    let findRevision: Int
    let scrollTarget: AppStore.ScrollTarget?
    let scrollRequestRevision: Int
    let onContentWidthChange: (CGFloat) -> Void
    let onReadingPositionChange: (Int, Double) -> Void
    let onLinkTap: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = themeSnapshot.colors.readerBackground.nsColor

        let textStorage = NSTextStorage()
        let layoutManager = NeonInkLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        textStorage.addLayoutManager(layoutManager)

        let textContainer = NSTextContainer(size: NSSize(width: 720, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        let textView = NeonInkTextView(frame: .zero, textContainer: textContainer)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.importsGraphics = false
        textView.allowsUndo = false
        textView.usesFindBar = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isHorizontallyResizable = false
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.drawsBackground = true
        textView.backgroundColor = themeSnapshot.colors.readerBackground.nsColor
        textView.textContainerInset = NSSize(width: 40, height: 28)
        textView.onLinkTap = { [weak coordinator = context.coordinator] href in
            coordinator?.parent.onLinkTap(href)
        }
        textView.setAccessibilityRole(.textArea)
        textView.setAccessibilityLabel("Document reader")

        scrollView.documentView = textView
        scrollView.contentView.postsBoundsChangedNotifications = true

        context.coordinator.scrollView = scrollView
        context.coordinator.textView = textView
        context.coordinator.layoutManager = layoutManager
        context.coordinator.installObservers()

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self

        guard let textView = coordinator.textView,
              let layoutManager = coordinator.layoutManager else {
            return
        }

        let colors = themeSnapshot.colors
        scrollView.backgroundColor = colors.readerBackground.nsColor
        textView.backgroundColor = colors.readerBackground.nsColor
        textView.selectedTextAttributes = [
            .backgroundColor: colors.selection.nsColor
        ]
        textView.linkTextAttributes = [
            .foregroundColor: colors.link.nsColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
            .cursor: NSCursor.pointingHand
        ]
        layoutManager.codeBackgroundColor = colors.codeBackground.nsColor
        layoutManager.codeBorderColor = colors.border.nsColor

        coordinator.updateColumnInsets()

        let contentSignature = ContentSignature(
            isSourceMode: isSourceMode,
            sourceRevision: isSourceMode ? sourceRevision : nil,
            sourceLength: isSourceMode ? (sourceText?.utf16.count ?? 0) : 0,
            renderedIdentity: isSourceMode ? nil : renderedDocument.map { ObjectIdentifier($0.attributedString) },
            themeSnapshot: isSourceMode ? themeSnapshot : nil
        )

        if coordinator.lastContentSignature != contentSignature {
            coordinator.lastContentSignature = contentSignature
            coordinator.isApplyingProgrammaticUpdate = true
            defer {
                DispatchQueue.main.async {
                    coordinator.isApplyingProgrammaticUpdate = false
                }
            }

            if isSourceMode, let sourceText {
                let attr = MarkdownDocumentRenderer.makeSourceAttributedString(
                    text: sourceText,
                    snapshot: themeSnapshot
                )
                layoutManager.codeBlockRanges = []
                layoutManager.blockquoteRanges = []
                textView.textStorage?.setAttributedString(attr)
            } else if let renderedDocument {
                layoutManager.codeBlockRanges = renderedDocument.codeBlockRanges
                layoutManager.blockquoteRanges = renderedDocument.blockquoteRanges
                textView.textStorage?.setAttributedString(renderedDocument.attributedString)
            } else {
                layoutManager.codeBlockRanges = []
                layoutManager.blockquoteRanges = []
                textView.textStorage?.setAttributedString(NSAttributedString())
            }
            // For ordinary notes, lay out a continuous document so outline jumps
            // aren't clamped to the first laid-out viewport. Keep large files lazy.
            layoutManager.allowsNonContiguousLayout = (textView.textStorage?.length ?? 0) > 131_072
            textView.needsDisplay = true
        }

        if coordinator.lastFindRevision != findRevision {
            coordinator.lastFindRevision = findRevision
            coordinator.applyFindHighlights(
                matches: findMatches,
                activeIndex: activeFindMatchIndex,
                accentColor: colors.accent.nsColor
            )
        }

        if coordinator.lastScrollRequestRevision != scrollRequestRevision, let target = scrollTarget {
            coordinator.lastScrollRequestRevision = scrollRequestRevision
            coordinator.applyScrollTarget(target)
        }
    }

    struct ContentSignature: Equatable {
        let isSourceMode: Bool
        let sourceRevision: String?
        let sourceLength: Int
        let renderedIdentity: ObjectIdentifier?
        let themeSnapshot: ResolvedThemeSnapshot?
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: SelectableReaderView
        weak var scrollView: NSScrollView?
        weak var textView: NeonInkTextView?
        weak var layoutManager: NeonInkLayoutManager?

        var lastContentSignature: ContentSignature?
        var lastFindRevision: Int = -1
        var lastScrollRequestRevision: Int = -1
        var lastReportedWidth: CGFloat = 0
        var isApplyingProgrammaticUpdate = false

        private var boundsObserver: NSObjectProtocol?
        private var frameObserver: NSObjectProtocol?
        private var scrollReportWorkItem: DispatchWorkItem?

        init(_ parent: SelectableReaderView) {
            self.parent = parent
        }

        isolated deinit {
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
            }
            if let frameObserver {
                NotificationCenter.default.removeObserver(frameObserver)
            }
            scrollReportWorkItem?.cancel()
        }

        func installObservers() {
            guard let scrollView else { return }
            boundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleScrollBoundsChange()
                }
            }
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateColumnInsets()
                }
            }
            scrollView.postsFrameChangedNotifications = true
        }

        func updateColumnInsets() {
            guard let scrollView, let textView else { return }
            let viewportWidth = scrollView.contentSize.width
            guard viewportWidth > 80 else { return }

            let desiredColumnWidth = CGFloat(parent.themeSnapshot.typography.columnWidth)
            let horizontalPadding = max(28, floor((viewportWidth - desiredColumnWidth) / 2))
            let newInset = NSSize(width: horizontalPadding, height: 28)
            if abs(textView.textContainerInset.width - newInset.width) > 0.5 {
                textView.textContainerInset = newInset
            }

            let effectiveTextWidth = max(280, viewportWidth - horizontalPadding * 2)
            if abs(effectiveTextWidth - lastReportedWidth) > 12 {
                lastReportedWidth = effectiveTextWidth
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.parent.onContentWidthChange(effectiveTextWidth)
                }
            }
        }

        func applyFindHighlights(matches: [NSRange], activeIndex: Int, accentColor: NSColor) {
            guard let layoutManager, let storage = layoutManager.textStorage else { return }
            let fullRange = NSRange(location: 0, length: storage.length)
            if fullRange.length > 0 {
                layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
            }

            let passiveColor = accentColor.withAlphaComponent(0.22)
            let activeColor = accentColor.withAlphaComponent(0.55)
            for (index, range) in matches.enumerated() {
                guard NSMaxRange(range) <= storage.length else { continue }
                layoutManager.addTemporaryAttribute(
                    .backgroundColor,
                    value: index == activeIndex ? activeColor : passiveColor,
                    forCharacterRange: range
                )
            }
        }

        func applyScrollTarget(_ target: AppStore.ScrollTarget) {
            guard let textView, layoutManager != nil, textView.textContainer != nil,
                  let scrollView else { return }
            let totalLength = textView.textStorage?.length ?? 0
            guard totalLength > 0 else {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
                return
            }

            let targetOffset: Int
            switch target {
            case .characterOffset(let offset):
                targetOffset = min(max(0, offset), max(0, totalLength - 1))
            case .anchor(let anchor):
                if !parent.isSourceMode, let rendered = parent.renderedDocument {
                    targetOffset = rendered.resolveCharacterOffset(for: anchor)
                } else if parent.isSourceMode,
                          let sourceText = parent.sourceText,
                          !anchor.snippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !anchor.headingPath.isEmpty {
                    let sourceSnapshot = AnchorDocumentSnapshot.source(text: sourceText, format: parent.documentFormat)
                    targetOffset = ReadingAnchorRemapper.remap(anchor: anchor, to: sourceSnapshot).utf16Offset
                } else {
                    targetOffset = min(max(0, anchor.characterOffset), max(0, totalLength - 1))
                }
            case .headingSlug(let slug):
                if let heading = parent.renderedDocument?.heading(forSlug: slug) {
                    targetOffset = min(max(0, heading.range.location), max(0, totalLength - 1))
                } else {
                    targetOffset = 0
                }
            case .range(let range):
                targetOffset = min(max(0, range.location), max(0, totalLength - 1))
            }

            isApplyingProgrammaticUpdate = true
            DispatchQueue.main.async { [weak self] in
                guard let self,
                      let textView = self.textView,
                      let layoutManager = self.layoutManager,
                      let textContainer = textView.textContainer,
                      let scrollView = self.scrollView else { return }
                let clamped = min(max(0, targetOffset), max(0, (textView.textStorage?.length ?? 1) - 1))
                let charRange = NSRange(location: clamped, length: min(1, max(0, (textView.textStorage?.length ?? 0) - clamped)))
                let glyphRange = layoutManager.glyphRange(forCharacterRange: charRange, actualCharacterRange: nil)
                layoutManager.ensureLayout(forCharacterRange: charRange)
                let rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                let targetY = max(0, rect.origin.y + textView.textContainerInset.height - 24)
                let maxScrollY = max(0, textView.frame.height - scrollView.contentSize.height)
                let clampedY = min(targetY, maxScrollY)
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: clampedY))
                scrollView.reflectScrolledClipView(scrollView.contentView)

                DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                    self?.isApplyingProgrammaticUpdate = false
                    self?.reportVisibleReadingPosition()
                }
            }
        }

        private func handleScrollBoundsChange() {
            guard !isApplyingProgrammaticUpdate else { return }
            scrollReportWorkItem?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.reportVisibleReadingPosition()
                }
            }
            scrollReportWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        }

        private func reportVisibleReadingPosition() {
            guard !isApplyingProgrammaticUpdate,
                  let scrollView, let textView, let layoutManager,
                  let textContainer = textView.textContainer,
                  let storage = textView.textStorage, storage.length > 0 else { return }

            let visibleRect = scrollView.contentView.bounds
            let maxScrollY = max(1, textView.frame.height - visibleRect.height)
            let fraction = min(max(0, Double(visibleRect.origin.y / maxScrollY)), 1)

            let samplePoint = NSPoint(
                x: 8,
                y: max(0, visibleRect.origin.y - textView.textContainerInset.height + 24)
            )
            let glyphIndex = layoutManager.glyphIndex(for: samplePoint, in: textContainer)
            let charIndex = min(
                max(0, layoutManager.characterIndexForGlyph(at: glyphIndex)),
                max(0, storage.length - 1)
            )
            parent.onReadingPositionChange(charIndex, fraction)
        }
    }
}
