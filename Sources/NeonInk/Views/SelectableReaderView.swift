import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

final class NeonInkLayoutManager: NSLayoutManager {
    var codeBlockRanges: [NSRange] = []
    var codeBackgroundColor: NSColor = .quaternaryLabelColor
    var codeBorderColor: NSColor = .separatorColor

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
    weak var passageActions: PassageSelectionController?

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        passageActions?.appendSelectionActions(to: menu)
        return menu
    }

    private var focusedTag: (href: String, name: String)? {
        let selection = selectedRange()
        guard let storage = textStorage, selection.location < storage.length else { return nil }
        var range = NSRange()
        let value = storage.attribute(.link, at: selection.location, longestEffectiveRange: &range, in: NSRange(location: 0, length: storage.length))
        guard NSMaxRange(selection) <= NSMaxRange(range),
              let href = (value as? URL)?.absoluteString ?? value as? String,
              let name = TagLink.decode(href) else { return nil }
        return (href, name)
    }

    @discardableResult
    func selectTag(backwards: Bool) -> Bool {
        guard let storage = textStorage, storage.length > 0 else { return false }
        let selection = selectedRange()
        let pivot = min(storage.length, backwards ? selection.location : NSMaxRange(selection))
        let before = NSRange(location: 0, length: pivot)
        let after = NSRange(location: pivot, length: storage.length - pivot)
        for section in backwards ? [before, after] : [after, before] where section.length > 0 {
            var target: NSRange?
            storage.enumerateAttribute(.link, in: section, options: backwards ? .reverse : []) { value, range, stop in
                guard let href = (value as? URL)?.absoluteString ?? value as? String, TagLink.decode(href) != nil else { return }
                var whole = NSRange()
                _ = storage.attribute(.link, at: range.location, longestEffectiveRange: &whole, in: NSRange(location: 0, length: storage.length))
                target = whole
                stop.pointee = true
            }
            if let target {
                setSelectedRange(target)
                scrollRangeToVisible(target)
                return true
            }
        }
        return false
    }

    var onLinkTap: ((String) -> Void)?
    var onFirstResponderChange: ((Bool) -> Void)?
    var accessibleOverlayViews: [NSView] = []
    var accessibleOverlayActions: (() -> [NSAccessibilityCustomAction])?

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if event.charactersIgnoringModifiers?.lowercased() == "t", flags == .control || flags == [.control, .shift],
           selectTag(backwards: flags.contains(.shift)) { return }
        let range = selectedRange()
        var linkRange = NSRange()
        if flags.isEmpty,
           event.keyCode == 36 || event.keyCode == 76,
           let storage = textStorage, range.location < storage.length,
           let link = storage.attribute(.link, at: range.location, longestEffectiveRange: &linkRange, in: NSRange(location: 0, length: storage.length)),
           NSMaxRange(range) <= NSMaxRange(linkRange) {
            clicked(onLink: link, at: range.location)
            return
        }
        super.keyDown(with: event)
    }

    override func clicked(onLink link: Any, at charIndex: Int) {
        passageActions?.linkIndex = charIndex
        if let url = link as? URL {
            onLinkTap?(url.absoluteString)
        } else if let str = link as? String {
            onLinkTap?(str)
        } else {
            super.clicked(onLink: link, at: charIndex)
        }
    }

    var researchCovered = false {
        didSet {
            if researchCovered, window?.firstResponder === self { window?.makeFirstResponder(nil) }
        }
    }

    override var acceptsFirstResponder: Bool { !researchCovered && super.acceptsFirstResponder }

    override func becomeFirstResponder() -> Bool {
        guard !researchCovered else { return false }
        let accepted = super.becomeFirstResponder()
        if accepted {
            onFirstResponderChange?(true)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            onFirstResponderChange?(false)
        }
        return resigned
    }

    private func visibleAccessibleOverlays() -> [NSView] {
        accessibleOverlayViews.filter { $0.superview === self && !$0.isHidden }
    }

    /// Registering AppKit accessibility overrides can synchronously query the
    /// parent for its children again while resolving the link's identity.
    private var namingImageLinks = false

    override func accessibilityChildren() -> [Any]? {
        let base = super.accessibilityChildren() ?? []
        if !namingImageLinks {
            namingImageLinks = true
            for child in base { nameImageLink(child) }
            namingImageLinks = false
        }
        let overlays = visibleAccessibleOverlays()
        guard !overlays.isEmpty else { return base }
        // AppKit returns attachment proxies even for ignored spacer cells. Expose
        // only the unignored children to out-of-process accessibility clients.
        let children = NSAccessibility.unignoredChildren(from: base)
        let existing = Set(children.map { ObjectIdentifier($0 as AnyObject) })
        let extra = overlays.filter { !existing.contains(ObjectIdentifier($0)) }
        return children + extra
    }

    /// AppKit takes the title from the replacement character, even when
    /// the image has a description. Name the existing link, preserving AXPress.
    private nonisolated func nameImageLink(_ element: Any?) {
        guard let child = element as? NSAccessibilityProtocol,
              child.accessibilityRole() == .link, child.accessibilityTitle() == "\u{fffc}",
              let href = child.accessibilityURL()?.absoluteString else { return }
        if let link = WikiLink.decode(href), link.isImage {
            child.setAccessibilityTitle(link.imageDescription)
        } else if let path = MarkdownAttachment.path(href, from: "") {
            child.setAccessibilityTitle("\((path as NSString).lastPathComponent), image attachment")
        } else {
            return
        }
        child.setAccessibilityHelp("Show attachment options")
    }

    private func hitOverlay(atScreenPoint point: NSPoint) -> NSView? {
        guard let window else { return nil }
        let windowPoint = window.convertPoint(fromScreen: point)
        let localPoint = convert(windowPoint, from: nil)
        return visibleAccessibleOverlays().reversed().first { $0.frame.contains(localPoint) }
    }

    override nonisolated func accessibilityHitTest(_ point: NSPoint) -> Any? {
        if Thread.isMainThread, let overlay = MainActor.assumeIsolated({ self.hitOverlay(atScreenPoint: point) }) {
            return overlay.accessibilityHitTest(point) ?? overlay
        }
        let hit = super.accessibilityHitTest(point)
        if Thread.isMainThread { nameImageLink(hit) }
        return hit
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let base = super.accessibilityCustomActions() ?? []
        let overlayActions = accessibleOverlayActions?() ?? []
        var combined = base + overlayActions
        if let tag = focusedTag {
            combined.append(NSAccessibilityCustomAction(name: "Search tag " + tag.name) { [weak self] in
                guard let self, self.focusedTag?.href == tag.href, let onLinkTap = self.onLinkTap else { return false }
                onLinkTap(tag.href)
                return true
            })
        }
        return combined.isEmpty ? nil : combined
    }
}

struct SelectableReaderView: NSViewRepresentable {
    let documentID: DocumentID?
    let documentURL: URL?
    let renderedDocument: RenderedMarkdownDocument?
    let renderedDocumentBinding: AppStore.RenderedDocumentBinding?
    let sourceText: String?
    let sourceRevision: String?
    let documentFormat: DocumentFormat
    let isSourceMode: Bool
    let themeSnapshot: ResolvedThemeSnapshot
    let findMatches: [NSRange]
    let activeFindMatchIndex: Int
    let findRevision: Int
    let isBacklinkHighlight: Bool
    let scrollTarget: AppStore.ScrollTarget?
    let scrollRequestRevision: Int
    let passageSelectionController: PassageSelectionController?
    let mermaidSnapshotService: MermaidSnapshotService?
    let diagramViewer: ((DiagramWindowOrigin) -> MermaidDiagramZoomWindowController)?
    let onContentWidthChange: (CGFloat) -> Void
    let onReadingPositionChange: (Int, Double) -> Void
    let onLinkTap: (String) -> Void

    init(
        documentID: DocumentID? = nil,
        documentURL: URL? = nil,
        renderedDocument: RenderedMarkdownDocument?,
        renderedDocumentBinding: AppStore.RenderedDocumentBinding? = nil,
        sourceText: String?,
        sourceRevision: String?,
        documentFormat: DocumentFormat,
        isSourceMode: Bool,
        themeSnapshot: ResolvedThemeSnapshot,
        findMatches: [NSRange],
        activeFindMatchIndex: Int,
        findRevision: Int,
        isBacklinkHighlight: Bool = false,
        scrollTarget: AppStore.ScrollTarget?,
        scrollRequestRevision: Int,
        passageSelectionController: PassageSelectionController? = nil,
        mermaidSnapshotService: MermaidSnapshotService? = nil,
        diagramViewer: ((DiagramWindowOrigin) -> MermaidDiagramZoomWindowController)? = nil,
        onContentWidthChange: @escaping (CGFloat) -> Void,
        onReadingPositionChange: @escaping (Int, Double) -> Void,
        onLinkTap: @escaping (String) -> Void
    ) {
        self.documentID = documentID
        self.documentURL = documentURL?.standardizedFileURL
        self.renderedDocument = renderedDocument
        self.renderedDocumentBinding = renderedDocumentBinding
        self.sourceText = sourceText
        self.sourceRevision = sourceRevision
        self.documentFormat = documentFormat
        self.isSourceMode = isSourceMode
        self.themeSnapshot = themeSnapshot
        self.findMatches = findMatches
        self.activeFindMatchIndex = activeFindMatchIndex
        self.findRevision = findRevision
        self.isBacklinkHighlight = isBacklinkHighlight
        self.scrollTarget = scrollTarget
        self.scrollRequestRevision = scrollRequestRevision
        self.passageSelectionController = passageSelectionController
        self.mermaidSnapshotService = mermaidSnapshotService
        self.diagramViewer = diagramViewer
        self.onContentWidthChange = onContentWidthChange
        self.onReadingPositionChange = onReadingPositionChange
        self.onLinkTap = onLinkTap
    }

    var effectiveRenderedDocument: RenderedMarkdownDocument? {
        isSourceMode ? nil : currentRender
    }

    private var currentRender: RenderedMarkdownDocument? {
        guard let renderedDocument else { return nil }
        if let renderedDocumentBinding {
            guard renderedDocumentBinding.matches(
                documentID: documentID,
                contentRevision: sourceRevision,
                renderedDocument: renderedDocument
            ) else {
                return nil
            }
        }
        return renderedDocument
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.makeScrollView()
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        (scrollView.documentView as? NeonInkTextView)?.researchCovered = !context.environment.isEnabled
        context.coordinator.applyViewUpdate(self)
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.detachMermaidController()
        coordinator.detachFromPassageController()
        coordinator.teardownObservers()
    }

    struct ContentSignature: Equatable {
        let documentID: DocumentID?
        let documentURL: URL?
        let isSourceMode: Bool
        let documentFormat: DocumentFormat
        let sourceRevision: String?
        let sourceLength: Int
        let renderedIdentity: ObjectIdentifier?
        let themeSnapshot: ResolvedThemeSnapshot?
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        private struct PreservedSelection {
            let range: NSRange
            let preview: String
            let generation: UInt64
        }

        var parent: SelectableReaderView
        weak var scrollView: NSScrollView?
        weak var textView: NeonInkTextView?
        weak var layoutManager: NeonInkLayoutManager?

        var lastContentSignature: ContentSignature?
        var lastFindRevision: Int = -1
        var lastScrollRequestRevision: Int = -1
        var lastReportedWidth: CGFloat = 0
        var isApplyingProgrammaticUpdate = false
        var isApplyingTextStorageUpdate = false
        var hasPendingProgrammaticScrollReset: Bool {
            programmaticScrollResetWorkItem != nil
        }

        var currentThemeColors: ThemePaletteColors
        private var backlinkForegroundRange: NSRange?
        var currentFindMatches: [NSRange] = []
        var currentActiveFindIndex: Int = 0
        private var currentPassageHighlights: [PassageHighlight] = []

        private weak var passageController: PassageSelectionController?
        private var activePassageGeneration: UInt64 = 0
        private var preservedSelection: PreservedSelection?
        private var hasLoadedDocumentContent = false
        private(set) var currentDocumentIdentity: PassageDocumentIdentity?

        private var boundsObserver: NSObjectProtocol?
        private var frameObserver: NSObjectProtocol?
        private var scrollGeneration = 0
        private var restoredAnchor: ReadingAnchor?
        private var scrollReportWorkItem: DispatchWorkItem?
        private var programmaticScrollResetWorkItem: DispatchWorkItem?
        private(set) var mermaidController: MermaidReaderController?

        var surfaceKind: PassageSurfaceKind {
            if !parent.isSourceMode {
                return .renderedMarkdown
            }
            return parent.documentFormat == .html ? .htmlSource : .markdownSource
        }

        init(_ parent: SelectableReaderView) {
            self.parent = parent
            self.currentThemeColors = parent.themeSnapshot.colors
        }

        isolated deinit {
            mermaidController?.detach()
            teardownObservers()
            passageController?.detachAdapter(self)
        }

        func makeScrollView() -> NSScrollView {
            let appearance = Self.nsAppearance(for: parent.themeSnapshot)
            let scrollView = NSScrollView()
            scrollView.appearance = appearance
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = false
            scrollView.autohidesScrollers = true
            scrollView.drawsBackground = true
            scrollView.backgroundColor = parent.themeSnapshot.colors.readerBackground.nsColor

            let textStorage = NSTextStorage()
            let layoutManager = NeonInkLayoutManager()
            layoutManager.allowsNonContiguousLayout = true
            textStorage.addLayoutManager(layoutManager)

            let textContainer = NSTextContainer(size: NSSize(width: 720, height: CGFloat.greatestFiniteMagnitude))
            textContainer.widthTracksTextView = true
            textContainer.lineFragmentPadding = 0
            layoutManager.addTextContainer(textContainer)

            let textView = NeonInkTextView(frame: .zero, textContainer: textContainer)
            textView.appearance = appearance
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
            textView.backgroundColor = parent.themeSnapshot.colors.readerBackground.nsColor
            textView.textContainerInset = NSSize(width: 40, height: 28)
            textView.delegate = self
            textView.onLinkTap = { [weak self] href in
                self?.parent.onLinkTap(href)
            }
            textView.onFirstResponderChange = { [weak self] isFirstResponder in
                self?.handleFirstResponderChange(isFirstResponder: isFirstResponder)
            }
            textView.setAccessibilityRole(.textArea)
            textView.setAccessibilityLabel(
                Self.accessibilityLabel(
                    documentName: parent.documentID?.fileName ?? parent.documentURL?.lastPathComponent,
                    isSourceMode: parent.isSourceMode
                )
            )
            textView.setAccessibilityHelp(
                parent.passageSelectionController == nil
                    ? "Read and select document text."
                    : "Read document text, select a passage to annotate in Review, or use Control T to select a hashtag and Return to search this library."
            )

            scrollView.documentView = textView
            scrollView.contentView.postsBoundsChangedNotifications = true

            self.scrollView = scrollView
            self.textView = textView
            self.layoutManager = layoutManager
            installObservers()
            syncPassageSelectionController(parent.passageSelectionController)

            return scrollView
        }

        func applyViewUpdate(_ view: SelectableReaderView) {
            let backlinkChanged = parent.isBacklinkHighlight != view.isBacklinkHighlight
            parent = view

            guard let scrollView,
                  let textView,
                  let layoutManager else {
                return
            }

            let appearance = Self.nsAppearance(for: view.themeSnapshot)
            if scrollView.appearance?.name != appearance?.name {
                scrollView.appearance = appearance
            }
            if textView.appearance?.name != appearance?.name {
                textView.appearance = appearance
            }

            let desiredLabel = Self.accessibilityLabel(
                documentName: view.documentID?.fileName ?? view.documentURL?.lastPathComponent,
                isSourceMode: view.isSourceMode
            )
            if textView.accessibilityLabel() != desiredLabel {
                textView.setAccessibilityLabel(desiredLabel)
            }

            let colors = view.themeSnapshot.colors
            let colorsChanged = (currentThemeColors != colors)
            currentThemeColors = colors
            syncPassageSelectionController(view.passageSelectionController)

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

            updateColumnInsets()

            let effectiveRenderedDocument = view.effectiveRenderedDocument
            let contentSignature = ContentSignature(
                documentID: view.documentID,
                documentURL: view.documentURL?.standardizedFileURL,
                isSourceMode: view.isSourceMode,
                documentFormat: view.documentFormat,
                sourceRevision: view.sourceRevision,
                sourceLength: view.isSourceMode ? (view.sourceText?.utf16.count ?? 0) : 0,
                renderedIdentity: effectiveRenderedDocument.map { ObjectIdentifier($0.attributedString) },
                themeSnapshot: view.isSourceMode ? view.themeSnapshot : nil
            )

            var needsHighlightReapply = colorsChanged

            if lastContentSignature != contentSignature {
                cancelPendingScroll()
                let previousSignature = lastContentSignature
                let previousSelectedRange = textView.selectedRange()
                let previousVisibleLength = textView.textStorage?.length ?? 0
                let previousVisibleText: String? = (
                    previousSignature != nil
                        && previousSignature?.documentID == contentSignature.documentID
                        && previousSignature?.documentURL == contentSignature.documentURL
                        && previousSignature?.isSourceMode == contentSignature.isSourceMode
                        && previousSignature?.documentFormat == contentSignature.documentFormat
                        && previousSignature?.sourceRevision == contentSignature.sourceRevision
                        && contentSignature.sourceRevision != nil
                ) ? textView.textStorage?.string : nil

                lastContentSignature = contentSignature
                isApplyingProgrammaticUpdate = true
                isApplyingTextStorageUpdate = true
                defer {
                    isApplyingTextStorageUpdate = false
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.hasPendingProgrammaticScrollReset else { return }
                        self.isApplyingProgrammaticUpdate = false
                    }
                }

                if view.isSourceMode, let sourceText = view.sourceText {
                    let attr = MarkdownDocumentRenderer.makeSourceAttributedString(
                        text: sourceText,
                        snapshot: view.themeSnapshot
                    )
                    layoutManager.codeBlockRanges = []
                    textView.textStorage?.setAttributedString(attr)
                } else if let renderedDocument = effectiveRenderedDocument {
                    layoutManager.codeBlockRanges = renderedDocument.codeBlockRanges
                    textView.textStorage?.setAttributedString(renderedDocument.attributedString)
                    if let storage = textView.textStorage, !renderedDocument.mermaidDiagrams.isEmpty {
                        MermaidReaderController.installIgnoredPlaceholderAttachments(
                            for: renderedDocument.mermaidDiagrams,
                            in: storage
                        )
                    }
                } else {
                    layoutManager.codeBlockRanges = []
                    textView.textStorage?.setAttributedString(NSAttributedString())
                }
                // For ordinary notes, lay out a continuous document so outline jumps
                // aren't clamped to the first laid-out viewport. Keep large files lazy.
                layoutManager.allowsNonContiguousLayout = (textView.textStorage?.length ?? 0) > 131_072
                textView.needsDisplay = true

                let newVisibleLength = textView.textStorage?.length ?? 0
                let newVisibleText: String? = (previousVisibleText != nil && previousVisibleLength == newVisibleLength)
                    ? textView.textStorage?.string
                    : nil
                handleContentUpdate(
                    previousSignature: previousSignature,
                    newSignature: contentSignature,
                    previousVisibleText: previousVisibleText,
                    newVisibleText: newVisibleText,
                    previousSelectedRange: previousSelectedRange
                )
                // A downloaded embed can replace its filename with one attachment
                // character. Never apply old offsets to the newly rendered prose.
                if previousSelectedRange.length > 0, let previousVisibleText, let revision = contentSignature.sourceRevision,
                   newVisibleText != previousVisibleText, let current = textView.textStorage?.string,
                   let quote = TextQuoteAnchor.capture(in: previousVisibleText, range: previousSelectedRange, surface: .renderedMarkdown, revision: revision),
                   case .attached(let range) = quote.resolve(in: current, revision: revision, ignoringRangeHint: true) {
                    textView.setSelectedRange(range)
                }
                needsHighlightReapply = true
            }

            let previousIndex = currentActiveFindIndex
            currentActiveFindIndex = view.activeFindMatchIndex
            if lastFindRevision != view.findRevision || backlinkChanged {
                lastFindRevision = view.findRevision
                currentFindMatches = view.findMatches
                needsHighlightReapply = true
            }

            if needsHighlightReapply || (view.isBacklinkHighlight && previousIndex != currentActiveFindIndex) {
                reapplyTemporaryHighlights()
            } else if previousIndex != currentActiveFindIndex, let storage = layoutManager.textStorage {
                // Find results never overlap. Both ranges stay above passage fills, leaving
                // passage underlines and every other temporary attribute untouched.
                for index in [previousIndex, currentActiveFindIndex] where currentFindMatches.indices.contains(index) {
                    let range = currentFindMatches[index]
                    guard NSMaxRange(range) <= storage.length else { continue }
                    layoutManager.addTemporaryAttribute(
                        .backgroundColor,
                        value: findColor(active: index == currentActiveFindIndex),
                        forCharacterRange: range
                    )
                }
            }

            if lastScrollRequestRevision != view.scrollRequestRevision,
               let target = view.scrollTarget,
               hasLoadedDocumentContent {
                lastScrollRequestRevision = view.scrollRequestRevision
                var viewport: NSRect?
                if let entry = view.passageSelectionController?.returningSelection,
                   entry.documentID == view.documentID, entry.revision == view.sourceRevision,
                   let range = entry.selection, NSMaxRange(range) <= (textView.textStorage?.length ?? 0) {
                    view.passageSelectionController?.returningSelection = nil
                    textView.setSelectedRange(range)
                    viewport = entry.viewport
                }
                applyScrollTarget(target, viewport: viewport)
            }

            syncMermaidDiagrams(view: view, effectiveRenderedDocument: effectiveRenderedDocument)
        }

        private func syncMermaidDiagrams(
            view: SelectableReaderView,
            effectiveRenderedDocument: RenderedMarkdownDocument?
        ) {
            guard !view.isSourceMode, let rendered = effectiveRenderedDocument, !rendered.mermaidDiagrams.isEmpty else {
                detachMermaidController()
                return
            }
            guard let scrollView, let textView, let layoutManager else { return }

            let controller = mermaidController ?? MermaidReaderController(
                scrollView: scrollView,
                textView: textView,
                layoutManager: layoutManager
            ) { [weak self] work in
                guard let self else { return }
                let (priorText, priorProg) = (self.isApplyingTextStorageUpdate, self.isApplyingProgrammaticUpdate)
                (self.isApplyingTextStorageUpdate, self.isApplyingProgrammaticUpdate) = (true, true)
                defer { (self.isApplyingTextStorageUpdate, self.isApplyingProgrammaticUpdate) = (priorText, priorProg) }
                work()
            }
            mermaidController = controller
            controller.diagramViewer = view.diagramViewer
            controller.onHeightChange = { [weak self] in
                guard let self, let anchor = restoredAnchor else { return }
                restoreLine(anchor)
            }

            let width = lastReportedWidth > 0 ? lastReportedWidth : view.themeSnapshot.typography.layoutWidth
            controller.sync(
                documentID: view.documentID,
                documentURL: view.documentURL,
                sourceRevision: view.sourceRevision,
                renderedDocument: rendered,
                themeSnapshot: view.themeSnapshot,
                contentWidth: width,
                snapshotService: view.mermaidSnapshotService
            )
        }

        func detachMermaidController() {
            mermaidController?.detach()
            mermaidController = nil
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
            // A non-overlay scroller changes the clip width without resizing the
            // enclosing scroll view. Recenter before calculating diagram cache keys.
            frameObserver = NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.contentView,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.updateColumnInsets()
                }
            }
            scrollView.contentView.postsFrameChangedNotifications = true
        }

        private func cancelPendingScroll() {
            scrollGeneration &+= 1
            restoredAnchor = nil
            cancelPositionReports()
        }

        private func cancelPositionReports() {
            scrollReportWorkItem?.cancel()
            scrollReportWorkItem = nil
            programmaticScrollResetWorkItem?.cancel()
            programmaticScrollResetWorkItem = nil
            isApplyingProgrammaticUpdate = false
        }

        func teardownObservers() {
            cancelPendingScroll()
            if let boundsObserver {
                NotificationCenter.default.removeObserver(boundsObserver)
                self.boundsObserver = nil
            }
            if let frameObserver {
                NotificationCenter.default.removeObserver(frameObserver)
                self.frameObserver = nil
            }
        }

        // MARK: - Passage Controller Integration

        func syncPassageSelectionController(_ controller: PassageSelectionController?) {
            guard passageController !== controller else { return }
            let previous = passageController
            let hadPassageHighlights = !currentPassageHighlights.isEmpty
            if let previous {
                previous.detachAdapter(self)
            }
            passageController = controller
            textView?.passageActions = controller
            controller?.linkView = textView
            preservedSelection = nil
            currentPassageHighlights = []
            activePassageGeneration = 0

            if previous != nil || hadPassageHighlights {
                reapplyTemporaryHighlights()
            }

            if let controller {
                let identity = currentDocumentIdentity ?? makeDocumentIdentity(for: lastContentSignature)
                currentDocumentIdentity = identity
                activePassageGeneration = controller.attachAdapter(
                    self,
                    identity: identity,
                    isReady: hasLoadedDocumentContent
                )
            }
        }

        func detachFromPassageController() {
            if let passageController {
                passageController.detachAdapter(self)
                self.passageController = nil
            }
            preservedSelection = nil
            currentPassageHighlights = []
            activePassageGeneration = 0
            reapplyTemporaryHighlights()
        }

        func handleContentUpdate(
            previousSignature: ContentSignature?,
            newSignature: ContentSignature,
            previousVisibleText: String?,
            newVisibleText: String?,
            previousSelectedRange: NSRange = NSRange(location: 0, length: 0)
        ) {
            let documentAvailable: Bool = parent.isSourceMode
                ? (parent.sourceText != nil)
                : (parent.effectiveRenderedDocument != nil)

            let isSameDocumentReflow: Bool = {
                guard let previousSignature,
                      hasLoadedDocumentContent,
                      documentAvailable,
                      previousSignature.documentID == newSignature.documentID,
                      previousSignature.documentURL == newSignature.documentURL,
                      previousSignature.isSourceMode == newSignature.isSourceMode,
                      previousSignature.documentFormat == newSignature.documentFormat,
                      previousSignature.sourceRevision == newSignature.sourceRevision,
                      newSignature.sourceRevision != nil,
                      let previousVisibleText,
                      let newVisibleText,
                      previousVisibleText == newVisibleText else {
                    return false
                }
                return true
            }()

            hasLoadedDocumentContent = documentAvailable
            let identity = makeDocumentIdentity(for: newSignature)
            currentDocumentIdentity = identity

            if isSameDocumentReflow {
                // Theme or column-width reflow of the exact same document, revision, and text:
                // keep active generation, highlights, and live selection.
                if previousSelectedRange.length > 0,
                   let textView,
                   let storage = textView.textStorage {
                    let restored = UTF16TextUtilities.safeRange(previousSelectedRange, in: storage.mutableString)
                    if restored.length > 0 {
                        textView.setSelectedRange(restored)
                    }
                }
                return
            }

            preservedSelection = nil
            currentPassageHighlights = []
            if let textView, textView.selectedRange().length > 0 {
                textView.setSelectedRange(NSRange(location: 0, length: 0))
            }

            guard let passageController else { return }
            activePassageGeneration = passageController.beginDocumentReplacement(from: self, identity: identity)
            if documentAvailable {
                passageController.adapterDidBecomeReady(
                    self,
                    generation: activePassageGeneration,
                    identity: identity
                )
            }
        }

        func handleFirstResponderChange(isFirstResponder: Bool) {
            guard hasLoadedDocumentContent, let textView, let storage = textView.textStorage else { return }
            let liveRange = textView.selectedRange()

            if !isFirstResponder {
                if liveRange.length > 0 {
                    publishSelection(liveRange, in: storage, source: .preservedAcrossFocusLoss)
                } else {
                    publishPreservedSelectionIfCurrent()
                }
            } else if liveRange.length > 0 {
                if !publishSelection(liveRange, in: storage, source: .live) {
                    clearPublishedSelection()
                }
            } else {
                // First responder with an empty selection clears any stale focus-loss selection.
                clearPublishedSelection()
            }
        }

        // MARK: - NSTextViewDelegate

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isApplyingTextStorageUpdate,
                  hasLoadedDocumentContent,
                  let textView,
                  let storage = textView.textStorage else {
                return
            }

            let selectedRange = textView.selectedRange()
            let isUnfocusedInWindow = (textView.window != nil && textView.window?.firstResponder !== textView)

            if selectedRange.length > 0 {
                publishSelection(
                    selectedRange,
                    in: storage,
                    source: isUnfocusedInWindow ? .preservedAcrossFocusLoss : .live
                )
                return
            }

            // Selection is empty. If focus moved to another control (e.g., a SwiftUI toolbar button
            // or inspector field) keep the preserved selection alive for on-demand retrieval.
            if isUnfocusedInWindow, publishPreservedSelectionIfCurrent() {
                return
            }

            clearPublishedSelection()
        }

        @discardableResult
        private func publishSelection(
            _ range: NSRange,
            in storage: NSTextStorage,
            source: PassageSelectionSource
        ) -> Bool {
            let clamped = UTF16TextUtilities.safeRange(range, in: storage.mutableString)
            guard clamped.length > 0 else { return false }
            let preview = boundedPreview(in: storage, range: clamped)
            preservedSelection = PreservedSelection(
                range: clamped,
                preview: preview,
                generation: activePassageGeneration
            )
            passageController?.adapterDidUpdateSelection(
                self,
                generation: activePassageGeneration,
                utf16Range: clamped,
                previewText: preview,
                source: source
            )
            return true
        }

        @discardableResult
        private func publishPreservedSelectionIfCurrent() -> Bool {
            guard let preserved = preservedSelection,
                  preserved.generation == activePassageGeneration else {
                return false
            }
            passageController?.adapterDidUpdateSelection(
                self,
                generation: activePassageGeneration,
                utf16Range: preserved.range,
                previewText: preserved.preview,
                source: .preservedAcrossFocusLoss
            )
            return true
        }

        private func clearPublishedSelection() {
            preservedSelection = nil
            passageController?.adapterDidClearSelection(self, generation: activePassageGeneration)
        }

        // MARK: - Layout, Highlights & Scrolling

        static func nsAppearance(for snapshot: ResolvedThemeSnapshot) -> NSAppearance? {
            NSAppearance(named: snapshot.isDarkSurface ? .darkAqua : .aqua)
        }

        static func accessibilityLabel(documentName: String?, isSourceMode: Bool) -> String {
            let prefix = isSourceMode ? "Source view" : "Document reader"
            guard let documentName = documentName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !documentName.isEmpty else {
                return prefix
            }
            return "\(prefix): \(documentName)"
        }

        static func columnMetrics(
            viewportWidth: CGFloat,
            desiredColumnWidth: CGFloat
        ) -> (horizontalPadding: CGFloat, effectiveTextWidth: CGFloat) {
            let minPadding: CGFloat
            if viewportWidth >= 420 {
                minPadding = 28
            } else if viewportWidth <= 280 {
                minPadding = 14
            } else {
                let progress = (viewportWidth - 280) / 140
                minPadding = floor(14 + progress * 14)
            }
            let horizontalPadding = max(minPadding, floor((viewportWidth - desiredColumnWidth) / 2))
            let effectiveTextWidth = max(120, viewportWidth - horizontalPadding * 2)
            return (horizontalPadding, effectiveTextWidth)
        }

        func updateColumnInsets() {
            guard let scrollView, let textView else { return }
            let viewportWidth = scrollView.contentSize.width
            guard viewportWidth > 80 else { return }

            let desiredColumnWidth = parent.themeSnapshot.typography.layoutWidth
            let metrics = Self.columnMetrics(
                viewportWidth: viewportWidth,
                desiredColumnWidth: desiredColumnWidth
            )
            let newInset = NSSize(width: metrics.horizontalPadding, height: 28)
            if abs(textView.textContainerInset.width - newInset.width) > 0.5 {
                textView.textContainerInset = newInset
            }

            let effectiveTextWidth = metrics.effectiveTextWidth
            if abs(effectiveTextWidth - lastReportedWidth) > 12 {
                lastReportedWidth = effectiveTextWidth
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.parent.onContentWidthChange(effectiveTextWidth)
                }
            }
            if !isApplyingTextStorageUpdate { mermaidController?.handleViewportChanged() }
        }

        private func findColor(active: Bool) -> NSColor {
            currentThemeColors.accent.nsColor.withAlphaComponent(active ? 0.55 : 0.22)
        }

        func reapplyTemporaryHighlights() {
            guard let layoutManager, let storage = layoutManager.textStorage else { return }
            let fullRange = NSRange(location: 0, length: storage.length)
            if let previous = backlinkForegroundRange {
                let remaining = NSIntersectionRange(previous, fullRange)
                if remaining.length > 0 {
                    layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: remaining)
                }
                backlinkForegroundRange = nil
            }
            if fullRange.length > 0 {
                layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
                layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: fullRange)
                layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: fullRange)
            }

            // 1. Passive passage highlights first, then emphasized passage highlights on top.
            let orderedPassages = currentPassageHighlights.sorted { lhs, rhs in
                if lhs.isEmphasized != rhs.isEmphasized {
                    return !lhs.isEmphasized && rhs.isEmphasized
                }
                return lhs.utf16Range.location < rhs.utf16Range.location
            }
            for item in orderedPassages {
                guard NSMaxRange(item.utf16Range) <= storage.length else { continue }
                let roleColors = PassageHighlightPalette.colors(
                    for: item.role,
                    isEmphasized: item.isEmphasized,
                    themeColors: currentThemeColors
                )
                layoutManager.addTemporaryAttribute(
                    .backgroundColor,
                    value: roleColors.nsBackgroundColor,
                    forCharacterRange: item.utf16Range
                )
                layoutManager.addTemporaryAttribute(
                    .underlineStyle,
                    value: NSUnderlineStyle.single.rawValue,
                    forCharacterRange: item.utf16Range
                )
                layoutManager.addTemporaryAttribute(
                    .underlineColor,
                    value: roleColors.nsUnderlineColor,
                    forCharacterRange: item.utf16Range
                )
            }

            // 2. Find highlights on top so inline search results remain immediately legible.
            let accentColor = currentThemeColors.accent.nsColor
            let passiveColor = findColor(active: false)
            let activeColor = findColor(active: true)
            for (index, range) in currentFindMatches.enumerated() {
                guard NSMaxRange(range) <= storage.length else { continue }
                if parent.isBacklinkHighlight, index == currentActiveFindIndex {
                    layoutManager.addTemporaryAttributes([
                        .foregroundColor: currentThemeColors.text.nsColor,
                        .backgroundColor: accentColor.withAlphaComponent(0.32)
                    ], forCharacterRange: range)
                    backlinkForegroundRange = range
                    continue
                }
                layoutManager.addTemporaryAttribute(
                    .backgroundColor,
                    value: index == currentActiveFindIndex ? activeColor : passiveColor,
                    forCharacterRange: range
                )
            }
        }

        func applyScrollTarget(_ target: AppStore.ScrollTarget, viewport: NSRect? = nil) {
            guard let textView, layoutManager != nil, textView.textContainer != nil,
                  let scrollView else { return }
            cancelPendingScroll()
            let generation = scrollGeneration
            let totalLength = textView.textStorage?.length ?? 0
            guard totalLength > 0 else {
                scrollView.contentView.scroll(to: .zero)
                scrollView.reflectScrolledClipView(scrollView.contentView)
                return
            }

            let targetOffset: Int
            var alignHeading = false
            switch target {
            case .characterOffset(let offset):
                targetOffset = min(max(0, offset), max(0, totalLength - 1))
            case .anchor(let anchor):
                if !parent.isSourceMode, let rendered = parent.effectiveRenderedDocument {
                    let position = rendered.readingPosition(for: anchor, revision: parent.sourceRevision, source: parent.sourceText)
                    targetOffset = position.offset
                    if position.exact, viewport == nil, rendered.attributedString.length == totalLength {
                        restoredAnchor = anchor
                    }
                } else if parent.isSourceMode,
                          let sourceText = parent.sourceText,
                          !anchor.snippet.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !anchor.headingPath.isEmpty {
                    let sourceSnapshot = AnchorDocumentSnapshot.source(text: sourceText, format: parent.documentFormat)
                    targetOffset = sourceSnapshot.sourceOffset(for: anchor, rendered: parent.currentRender, revision: parent.sourceRevision)
                } else {
                    targetOffset = min(max(0, anchor.characterOffset), max(0, totalLength - 1))
                }
            case .diagram(let id):
                guard let diagram = parent.effectiveRenderedDocument?.mermaidDiagrams.first(where: { $0.id == id }) else { return }
                textView.window?.makeKeyAndOrderFront(nil)
                textView.window?.makeFirstResponder(textView)
                textView.scrollRangeToVisible(diagram.attachmentRange)
                mermaidController?.handleViewportChanged()
                textView.showFindIndicator(for: diagram.attachmentRange)
                AccessibilityNotification.Announcement("Diagram \(diagram.index + 1) in \(parent.documentID?.fileName ?? "the document")").post()
                return
            case .headingID(let id):
                guard let heading = parent.effectiveRenderedDocument?.headings.first(where: { $0.id == id }) else { return }
                alignHeading = true
                targetOffset = heading.range.location
            case .headingSlug(let slug):
                if let heading = parent.effectiveRenderedDocument?.heading(forSlug: slug) {
                    alignHeading = true
                    targetOffset = min(max(0, heading.range.location), max(0, totalLength - 1))
                } else {
                    targetOffset = 0
                }
            case .range(let range):
                targetOffset = min(max(0, range.location), max(0, totalLength - 1))
            }

            isApplyingProgrammaticUpdate = true
            DispatchQueue.main.async { [weak self] in
                guard let self, self.scrollGeneration == generation else { return }
                if let anchor = self.restoredAnchor {
                    self.restoreLine(anchor)
                    self.mermaidController?.handleViewportChanged()
                    // The initial viewport can be clamped while a diagram is
                    // still a placeholder. Keep the saved anchor until input.
                    self.isApplyingProgrammaticUpdate = false
                    return
                }
                let length = self.textView?.textStorage?.length ?? 0
                guard length > 0 else {
                    self.isApplyingProgrammaticUpdate = false
                    return
                }
                let clamped = min(max(0, targetOffset), max(0, length - 1))
                _ = self.scrollToCharacterRange(NSRange(location: clamped, length: 1), alignHeading: alignHeading)
                if let viewport, let view = self.textView, view.visibleRect.width == viewport.width {
                    view.scroll(viewport.origin)
                }
            }
        }

        /// A diagram may grow after the first scroll was clamped to the
        /// placeholder height. Repeat the alignment only until the reader moves.
        private func restoreLine(_ anchor: ReadingAnchor) {
            guard let position = anchor.viewport, let textView, let scrollView, let layoutManager,
                  let container = textView.textContainer else { return }
            let wasApplying = isApplyingProgrammaticUpdate
            isApplyingProgrammaticUpdate = true
            defer { isApplyingProgrammaticUpdate = wasApplying }
            if !layoutManager.allowsNonContiguousLayout {
                layoutManager.ensureLayout(for: container)
            }
            layoutManager.ensureLayout(forCharacterRange: NSRange(location: anchor.characterOffset, length: 1))
            let glyph = layoutManager.glyphIndexForCharacter(at: anchor.characterOffset)
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let y = line.minY + textView.textContainerOrigin.y - position.lineY
            let limit = max(0, textView.frame.height - scrollView.contentSize.height)
            let target = anchor.scrollFraction == 1 ? limit : min(max(0, y), limit)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: target))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }

        @discardableResult
        private func scrollToCharacterRange(_ charRange: NSRange, alignHeading: Bool = false) -> Bool {
            guard let textView,
                  let layoutManager,
                  let textContainer = textView.textContainer,
                  let scrollView,
                  let storage = textView.textStorage,
                  storage.length > 0 else {
                return false
            }

            cancelPendingScroll()
            let clampedLocation = min(max(0, charRange.location), max(0, storage.length - 1))
            let measureLength = max(1, min(max(1, charRange.length), storage.length - clampedLocation))
            let layoutRange = NSRange(location: clampedLocation, length: measureLength)

            isApplyingProgrammaticUpdate = true
            layoutManager.ensureLayout(forCharacterRange: layoutRange)
            let glyphRange = layoutManager.glyphRange(forCharacterRange: layoutRange, actualCharacterRange: nil)
            let rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            let viewportHeight = scrollView.contentSize.height
            // Keep the selected heading under the reading position sample 24 points from the top.
            let topMargin = alignHeading ? 16 : max(24, floor(viewportHeight * 0.20))
            let targetY = max(0, rect.origin.y + textView.textContainerInset.height - topMargin)
            let maxScrollY = max(0, textView.frame.height - viewportHeight)
            let clampedY = min(targetY, maxScrollY)

            scrollView.contentView.scroll(to: NSPoint(x: 0, y: clampedY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            mermaidController?.handleViewportChanged()

            schedulePositionReport()
            return true
        }

        private func schedulePositionReport() {
            programmaticScrollResetWorkItem?.cancel()
            let resetWork = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated {
                    self?.programmaticScrollResetWorkItem = nil
                    self?.isApplyingProgrammaticUpdate = false
                    self?.reportVisibleReadingPosition()
                }
            }
            programmaticScrollResetWorkItem = resetWork
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: resetWork)
        }

        private func handleScrollBoundsChange() {
            if !isApplyingProgrammaticUpdate { restoredAnchor = nil }
            mermaidController?.handleViewportChanged()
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

        func flushReadingPosition() {
            guard scrollReportWorkItem != nil || programmaticScrollResetWorkItem != nil else { return }
            cancelPositionReports()
            reportVisibleReadingPosition()
        }

        private func reportVisibleReadingPosition() {
            scrollReportWorkItem = nil
            guard !isApplyingProgrammaticUpdate, restoredAnchor == nil,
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

        private func boundedPreview(in storage: NSTextStorage, range: NSRange) -> String {
            let previewLength = min(range.length, PassageSelectionSummary.maxPreviewUTF16Length)
            let previewRange = NSRange(location: range.location, length: previewLength)
            return UTF16TextUtilities.safeSubstring(in: storage.mutableString, range: previewRange)
        }

        private func makeDocumentIdentity(for signature: ContentSignature?) -> PassageDocumentIdentity {
            let normalizedURL = (signature?.documentURL ?? parent.documentURL)?.standardizedFileURL
            let docID = signature?.documentID ?? parent.documentID
            let stableDocToken: String = {
                if let docID {
                    return "\(docID.libraryID.uuidString):\(docID.relativePath)"
                }
                if let normalizedURL {
                    return normalizedURL.path
                }
                return ""
            }()
            let token: String
            if let signature {
                let renderedToken = signature.renderedIdentity.map { String(describing: $0) } ?? "nil"
                token = "\(stableDocToken)|\(signature.isSourceMode)|\(signature.documentFormat.rawValue)|\(signature.sourceRevision ?? "")|\(signature.sourceLength)|\(renderedToken)"
            } else {
                token = stableDocToken.isEmpty ? "uninitialized" : "\(stableDocToken)|uninitialized"
            }
            return PassageDocumentIdentity(
                surface: surfaceKind,
                documentURL: normalizedURL,
                contentRevision: signature?.sourceRevision ?? parent.sourceRevision,
                contentToken: token
            )
        }
    }
}

// MARK: - PassageSurfaceAdapter

extension SelectableReaderView.Coordinator: PassageSurfaceAdapter {
    private func validatedSurface(
        expectedGeneration: UInt64
    ) -> Result<(textView: NeonInkTextView, storage: NSTextStorage), PassageBridgeFailure> {
        guard expectedGeneration == activePassageGeneration else {
            return .failure(
                .staleDocumentGeneration(expected: expectedGeneration, current: activePassageGeneration)
            )
        }
        guard hasLoadedDocumentContent else {
            return .failure(
                .surfaceNotReady(
                    surface: surfaceKind,
                    reason: "The document is still loading. Try again in a moment."
                )
            )
        }
        guard let textView, let storage = textView.textStorage else {
            return .failure(.noActiveSurface)
        }
        return .success((textView, storage))
    }

    private func validatedStorage(
        expectedGeneration: UInt64
    ) -> Result<NSTextStorage, PassageBridgeFailure> {
        validatedSurface(expectedGeneration: expectedGeneration).map(\.storage)
    }

    func capturePassageSnapshot(
        expectedGeneration: UInt64
    ) async -> Result<PassageDocumentSnapshot, PassageBridgeFailure> {
        let textView: NeonInkTextView
        let storage: NSTextStorage
        switch validatedSurface(expectedGeneration: expectedGeneration) {
        case .success(let surface):
            textView = surface.textView
            storage = surface.storage
        case .failure(let failure):
            return .failure(failure)
        }

        let visibleText = storage.string
        let nsVisible = visibleText as NSString
        let liveRange = textView.selectedRange()
        let isFirstResponderInWindow = (textView.window != nil && textView.window?.firstResponder === textView)
        let isUnfocusedInWindow = (textView.window != nil && textView.window?.firstResponder !== textView)

        let resolvedRange: NSRange?
        let selectionSource: PassageSelectionSource
        if liveRange.length > 0 {
            let safe = UTF16TextUtilities.safeRange(liveRange, in: nsVisible)
            if safe.length > 0 {
                resolvedRange = safe
                selectionSource = isUnfocusedInWindow ? .preservedAcrossFocusLoss : .live
            } else {
                resolvedRange = nil
                selectionSource = .none
            }
        } else if isFirstResponderInWindow {
            preservedSelection = nil
            resolvedRange = nil
            selectionSource = .none
        } else if let preserved = preservedSelection, preserved.generation == expectedGeneration {
            let safe = UTF16TextUtilities.safeRange(preserved.range, in: nsVisible)
            if safe.length > 0 {
                resolvedRange = safe
                selectionSource = .preservedAcrossFocusLoss
            } else {
                resolvedRange = nil
                selectionSource = .none
            }
        } else {
            resolvedRange = nil
            selectionSource = .none
        }

        let selectedText = resolvedRange.map { nsVisible.substring(with: $0) }
        return .success(
            PassageDocumentSnapshot(
                surface: surfaceKind,
                documentGeneration: expectedGeneration,
                documentURL: currentDocumentIdentity?.documentURL,
                contentRevision: currentDocumentIdentity?.contentRevision,
                visibleText: visibleText,
                selectionRange: resolvedRange,
                selectedText: selectedText,
                selectionSource: selectionSource
            )
        )
    }

    func captureVisibleDocumentText(
        expectedGeneration: UInt64
    ) async -> Result<PassageVisibleTextSnapshot, PassageBridgeFailure> {
        let storage: NSTextStorage
        switch validatedStorage(expectedGeneration: expectedGeneration) {
        case .success(let validated):
            storage = validated
        case .failure(let failure):
            return .failure(failure)
        }

        return .success(
            PassageVisibleTextSnapshot(
                surface: surfaceKind,
                documentGeneration: expectedGeneration,
                documentURL: currentDocumentIdentity?.documentURL,
                contentRevision: currentDocumentIdentity?.contentRevision,
                visibleText: storage.string
            )
        )
    }

    func applyHighlights(
        _ highlights: [PassageHighlight],
        expectedGeneration: UInt64
    ) async -> Result<PassageHighlightResult, PassageBridgeFailure> {
        let storage: NSTextStorage
        switch validatedStorage(expectedGeneration: expectedGeneration) {
        case .success(let validated):
            storage = validated
        case .failure(let failure):
            return .failure(failure)
        }

        let totalLength = storage.length
        var validHighlights: [PassageHighlight] = []
        var skippedCount = 0

        for item in highlights {
            guard item.utf16Range.location != NSNotFound,
                  item.utf16Range.location >= 0,
                  item.utf16Range.length > 0,
                  item.utf16Range.location < totalLength else {
                skippedCount += 1
                continue
            }
            let safe = UTF16TextUtilities.safeRange(item.utf16Range, in: storage.mutableString)
            guard safe.length > 0 else {
                skippedCount += 1
                continue
            }
            validHighlights.append(
                PassageHighlight(
                    id: item.id,
                    utf16Range: safe,
                    role: item.role,
                    isEmphasized: item.isEmphasized
                )
            )
        }

        currentPassageHighlights = validHighlights
        reapplyTemporaryHighlights()

        return .success(
            PassageHighlightResult(
                documentGeneration: expectedGeneration,
                appliedCount: validHighlights.count,
                skippedOutOfBoundsCount: skippedCount,
                mode: .textLayoutAttributes
            )
        )
    }

    func jump(
        to range: NSRange,
        expectedGeneration: UInt64
    ) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
        let storage: NSTextStorage
        switch validatedStorage(expectedGeneration: expectedGeneration) {
        case .success(let validated):
            storage = validated
        case .failure(let failure):
            return .failure(failure)
        }

        let totalLength = storage.length
        guard totalLength > 0 else {
            return .failure(.emptyDocument)
        }
        guard range.location != NSNotFound,
              range.location >= 0,
              range.length >= 0,
              range.location <= totalLength,
              range.length == 0 || range.location < totalLength else {
            return .failure(.rangeOutOfBounds(requested: range, documentUTF16Length: totalLength))
        }

        let resolvedRange = UTF16TextUtilities.safeRange(range, in: storage.mutableString)
        let didScroll = scrollToCharacterRange(resolvedRange)

        return .success(
            PassageNavigationResult(
                documentGeneration: expectedGeneration,
                surface: surfaceKind,
                resolvedRange: resolvedRange,
                didScroll: didScroll
            )
        )
    }

    func jumpToRenderedParagraph(
        _ target: PassageParagraphJumpTarget,
        expectedGeneration: UInt64
    ) async -> Result<PassageNavigationResult, PassageBridgeFailure> {
        let storage: NSTextStorage
        switch validatedStorage(expectedGeneration: expectedGeneration) {
        case .success(let validated):
            storage = validated
        case .failure(let failure):
            return .failure(failure)
        }

        guard storage.length > 0 else {
            return .failure(.emptyDocument)
        }

        let resolution: PassageParagraphResolution?
        if !parent.isSourceMode, let rendered = parent.effectiveRenderedDocument {
            resolution = PassageParagraphResolver.resolve(target: target, in: rendered)
        } else {
            resolution = PassageParagraphResolver.resolve(
                target: target,
                inSourceText: storage.string,
                format: parent.documentFormat
            )
        }

        guard let resolution else {
            return .failure(
                .paragraphResolutionFailed(
                    reason: "Could not locate a matching paragraph in the active document."
                )
            )
        }

        let safeRange = UTF16TextUtilities.safeRange(resolution.utf16Range, in: storage.mutableString)
        let didScroll = scrollToCharacterRange(safeRange)

        return .success(
            PassageNavigationResult(
                documentGeneration: expectedGeneration,
                surface: surfaceKind,
                resolvedRange: safeRange,
                didScroll: didScroll,
                resolutionStrategy: resolution.strategy
            )
        )
    }

    func clearSelection(expectedGeneration: UInt64) async {
        guard expectedGeneration == activePassageGeneration else { return }
        preservedSelection = nil
        if let textView, textView.selectedRange().length > 0 {
            let wasSuppressing = isApplyingTextStorageUpdate
            isApplyingTextStorageUpdate = true
            textView.setSelectedRange(NSRange(location: 0, length: 0))
            isApplyingTextStorageUpdate = wasSuppressing
        }
    }
}
