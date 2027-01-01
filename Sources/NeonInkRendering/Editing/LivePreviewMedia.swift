import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Markdown
import NeonInkCore

/// Indexes fenced code/Mermaid blocks in UTF-16 source coordinates and asynchronously prepares
/// bounded inline previews for TextKit 2 paragraphs without mutating source text.
@MainActor
final class LivePreviewMedia: NSObject, @MainActor NSTextStorageDelegate {
    nonisolated static let maxMermaidSourceBytes = MermaidSnapshotConfiguration.default.maxSourceBytes
    nonisolated static let maxImageFileBytes = 25 * 1024 * 1024
    nonisolated static let maxImagePixelDimension = 12_000
    nonisolated static let maxImagePixels = 64_000_000
    nonisolated static let maxThumbnailPixelSize = 1_440
    nonisolated static let defaultMermaidTargetWidth: CGFloat = 690
    nonisolated static let defaultMermaidScale: CGFloat = 2

    private enum FenceKind {
        case mermaid
        case code
    }

    private struct Fence: Equatable {
        var range: NSRange
        let openingLength: Int
        let closingLength: Int
        let kind: FenceKind
        let language: String?
        /// Shared by all of a diagram's display paragraphs. A body edit
        /// invalidates only its own source. Moving a fence preserves it.
        var diagramSource: String?
        var isContainer = false

        var isClosed: Bool { closingLength > 0 }
    }

    private struct ParsedFenceLine {
        let character: Character
        let count: Int
        let info: String
    }

    private enum RequestPayload {
        case mermaid(diagramSource: String)
        case image(sourcePath: String, lineKey: String, range: NSRange)

        var cacheKey: String {
            switch self {
            case .mermaid(let diagramSource):
                "mermaid\0\(diagramSource)"
            case .image(_, let lineKey, _):
                Self.imageKey(lineKey)
            }
        }

        static let imagePrefix = "image\0"
        static func imageKey(_ line: String) -> String { imagePrefix + line }
    }

    private let drive = ICloudDrive.current
    var wikiImages: WikiImages?
    private let document: URL
    private let libraryRoot: URL
    private let theme: MermaidThemeStyle
    private let injectedRenderer: (any MermaidSnapshotRendering)?
    private lazy var defaultRenderer = MermaidWebViewSnapshotRenderer()
    private var renderer: any MermaidSnapshotRendering { injectedRenderer ?? defaultRenderer }

    private var fences: [Fence] = []
    private var listDependencies: [NSRange] = []
    private var pendingFenceRefresh: NSRange?
    private var loading: [String: Task<Void, Never>] = [:]
    private var failed: Set<String> = []
    private var pendingImageRanges: [String: [NSRange]] = [:]
    private(set) var imageMonitor: LivePreviewImageMonitor?
    private var observedLines: [String] = []
    private weak var trackedStorage: NSTextStorage?
    private var storageGeneration: UInt64 = 0
    private(set) var hasVideos = false
    private var actions: [String: (href: String, video: ReaderWikiAttachment.Video?)] = [:]
    private let images = NSCache<NSString, NSImage>()

    private(set) var indexCount = 0
    var onReady: ((NSRange) -> Void)?
    var isLoading: Bool { !loading.isEmpty }
    var isLoadingImages: Bool { loading.keys.contains { $0.hasPrefix(RequestPayload.imagePrefix) } }
    var renderCount = 0

    init(
        document: URL,
        libraryRoot: URL,
        theme: MermaidThemeStyle,
        renderer: (any MermaidSnapshotRendering)? = nil
    ) {
        self.document = document
        self.libraryRoot = libraryRoot
        self.theme = theme
        self.injectedRenderer = renderer
        super.init()
        images.countLimit = 16
        images.totalCostLimit = 64 * 1024 * 1024
    }

    isolated deinit {
        for task in loading.values { task.cancel() }
    }

    /// Diagrams are keyed by their full source. Local files can change during
    /// a visit to Source, so discard their thumbnails when observation stops.
    func detach() {
        for task in loading.values { task.cancel() }
        loading.removeAll()
        imageMonitor = nil
        resetWikiImages()
        for line in observedLines { images.removeObject(forKey: RequestPayload.imageKey(line) as NSString) }
        actions.removeAll()
        hasVideos = false
        observedLines.removeAll()
        failed.removeAll()
        pendingImageRanges.removeAll()
        pendingFenceRefresh = nil
        trackedStorage = nil
        storageGeneration &+= 1
    }

    func textStorage(
        _ storage: NSTextStorage,
        willProcessEditing mask: NSTextStorageEditActions,
        range: NSRange,
        changeInLength delta: Int
    ) {
        guard mask.contains(.editedCharacters) else { return }
        trackStorage(storage)

        let text = storage.mutableString
        let textLength = text.length
        guard range.location != NSNotFound,
              range.location >= 0,
              range.length >= 0,
              NSMaxRange(range) <= textLength else {
            pendingImageRanges.removeAll(keepingCapacity: true)
            index(text)
            return
        }

        let oldStart = range.location
        let oldEnd = NSMaxRange(range) - delta
        guard oldEnd >= oldStart else {
            pendingImageRanges.removeAll(keepingCapacity: true)
            index(text)
            return
        }

        let lines = text.paragraphRange(for: range)
        shiftPendingImageRanges(range: range, delta: delta, lines: lines, textLength: textLength)

        if let pending = pendingFenceRefresh {
            // Several edits can arrive before TextKit finishes a transaction.
            let start = min(pending.location, lines.location)
            pendingFenceRefresh = NSRange(location: start, length: textLength - start)
        }

        // Include the line immediately after an inserted newline in case a fence moved to column 0.
        var checkRange = lines
        let linesEnd = NSMaxRange(lines)
        if NSMaxRange(range) == linesEnd, linesEnd < textLength {
            let following = text.paragraphRange(for: NSRange(location: linesEnd, length: 0))
            checkRange = NSUnionRange(lines, following)
        }

        // A list marker or dedent above an indented fence can change its scope.
        if Self.containsFenceMarker(in: text, range: checkRange) || listDependencies.contains(where: {
            oldEnd >= $0.location && oldStart <= NSMaxRange($0)
        }) {
            reindexAfterEdit(storage, range: range, delta: delta)
            return
        }

        for i in listDependencies.indices where oldEnd < listDependencies[i].location {
            listDependencies[i].location += delta
        }

        for i in fences.indices {
            let fence = fences[i]
            let fenceStart = fence.range.location
            let fenceEnd = NSMaxRange(fence.range)

            if oldEnd < fenceStart {
                fences[i].range.location += delta
                continue
            }

            if fence.isContainer {
                if oldStart > fenceEnd { continue }
                // Editing indentation can move the end of a nested fence.
                reindexAfterEdit(storage, range: range, delta: delta)
                return
            }
            if fence.isClosed, oldStart >= fenceEnd {
                // Appending to a closing fence with no trailing newline still modifies that fence line.
                guard lines.location >= fenceEnd else {
                    reindexAfterEdit(storage, range: range, delta: delta)
                    return
                }
                continue
            }

            let bodyStart = fenceStart + fence.openingLength
            if fence.isClosed {
                let oldBodyEnd = fenceEnd - fence.closingLength
                let newBodyEnd = oldBodyEnd + delta
                guard oldStart >= bodyStart,
                      oldEnd <= oldBodyEnd,
                      lines.location >= bodyStart,
                      NSMaxRange(lines) <= newBodyEnd else {
                    reindexAfterEdit(storage, range: range, delta: delta)
                    return
                }
                fences[i].range.length += delta
                fences[i].diagramSource = nil
            } else {
                guard oldStart >= bodyStart, lines.location >= bodyStart else {
                    reindexAfterEdit(storage, range: range, delta: delta)
                    return
                }
                fences[i].range.length += delta
            }
        }
    }

    func block(at offset: Int) -> NSRange? {
        guard let index = fenceIndex(at: offset), fences[index].kind == .mermaid else { return nil }
        return fences[index].range
    }

    func isCode(at offset: Int) -> Bool {
        guard let index = fenceIndex(at: offset) else { return false }
        return fences[index].kind == .code
    }

    func codeLanguage(at offset: Int) -> String? {
        guard let index = fenceIndex(at: offset) else { return nil }
        let fence = fences[index]
        guard fence.kind == .code, offset >= fence.range.location + fence.openingLength,
              offset < NSMaxRange(fence.range) - fence.closingLength else { return nil }
        return fence.language
    }

    /// TextKit asks for a paragraph synchronously. Leave source readable until the asset arrives.
    func paragraph(_ line: String, range: NSRange, storage: NSTextStorage, active: Int) -> NSTextParagraph? {
        guard range.location != NSNotFound,
              range.location >= 0,
              range.length > 0,
              NSMaxRange(range) <= storage.length else { return nil }

        trackStorage(storage)

        let payload: RequestPayload
        let continued: Bool

        if let index = fenceIndex(at: range.location) {
            let block = fences[index].range
            guard fences[index].kind == .mermaid, NSMaxRange(block) <= storage.length,
                  block.length <= Self.maxMermaidSourceBytes, !NSLocationInRange(active, block) else { return nil }
            let text = storage.mutableString
            if active == NSMaxRange(block), NSMaxRange(block) == text.length,
               !text.substring(from: text.length - 1).hasSuffix("\n") { return nil }
            if fences[index].diagramSource == nil {
                fences[index].diagramSource = Self.extractMermaidSource(from: text.substring(with: block)) ?? ""
            }
            guard let diagramSource = fences[index].diagramSource, !diagramSource.isEmpty else { return nil }
            payload = .mermaid(diagramSource: diagramSource)
            continued = range.location > block.location
        } else {
            guard let sourcePath = Self.extractImageSource(from: line) else { return nil }

            let endsWithNewline = line.last?.isNewline == true
            guard !Self.isActive(active, in: range, endsWithNewline: endsWithNewline) else { return nil }

            let lineKey = line.trimmingCharacters(in: .whitespacesAndNewlines)
            payload = .image(sourcePath: sourcePath, lineKey: lineKey, range: range)
            continued = false
        }

        let cacheKey = payload.cacheKey
        guard let image = images.object(forKey: cacheKey as NSString) else {
            request(payload)
            return nil
        }

        if continued { return Self.attachmentParagraph(line, range: range, attachment: nil) }
        let attachment = MediaAttachment()
        attachment.image = image
        attachment.action = actions[cacheKey]?.href
        attachment.video = actions[cacheKey]?.video
        if case .image(let path, _, _) = payload, let link = WikiLink.decode(path) {
            attachment.wiki = link
            if image.accessibilityDescription == nil { image.accessibilityDescription = link.imageDescription }
        }
        return Self.attachmentParagraph(line, range: range, attachment: attachment)
    }

    /// A diagram or table section can span several paragraphs. Keep every
    /// Markdown line addressable for keyboard navigation, search and copy.
    static func attachmentParagraph(_ line: String, range: NSRange, attachment: NSTextAttachment?,
                                    container: NSTextContainer? = nil) -> NSTextParagraph? {
        let ends = Self.trailingNewline(in: line)
        let bodyLength = range.length - ends.utf16.count
        guard bodyLength >= 0 else { return nil }
        if attachment != nil, bodyLength < 1 { return nil }

        let style = NSMutableParagraphStyle()
        let result = NSMutableAttributedString(string: String(repeating: "\u{2060}", count: bodyLength) + ends)
        if let attachment {
            result.replaceCharacters(in: NSRange(location: 0, length: 1), with: NSAttributedString(attachment: attachment))
            if let section = attachment as? LivePreviewTableSection {
                return LivePreviewTableParagraph(result, section: section, container: container)
            }
            if let action = (attachment as? MediaAttachment)?.action {
                WikiImageLayout.configure(style)
                let label = attachment.image?.accessibilityDescription ?? action
                result.addAttribute(.toolTip, value: label, range: NSRange(location: 0, length: 1))
            } else if let link = (attachment as? MediaAttachment)?.wiki {
                WikiImageLayout.configure(style)
                result.addAttribute(.toolTip, value: "Command-click to show attachment options for \(link.imageDescription)", range: NSRange(location: 0, length: 1))
            } else {
                style.alignment = .center
            }
        } else {
            // Preserve each source newline, collapsing the rest of a rendered block to hairlines.
            style.maximumLineHeight = 0.1
            result.addAttribute(.font, value: NSFont.systemFont(ofSize: 0.1), range: NSRange(location: 0, length: range.length))
        }
        result.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: range.length))
        return NSTextParagraph(attributedString: result)
    }

    // MARK: - Async loading & targeted refresh

    private func trackStorage(_ storage: NSTextStorage) {
        if trackedStorage !== storage {
            trackedStorage = storage
            storageGeneration &+= 1
            pendingImageRanges.removeAll(keepingCapacity: true)
        }
    }

    private func resetWikiImages() {
        if let wikiImages { self.wikiImages = WikiImages(wikiImages.context, drive: drive) }
    }

    private func observeImage(path: String, line: String) async {
        if imageMonitor == nil {
            imageMonitor = LivePreviewImageMonitor(document: document, root: libraryRoot, wiki: wikiImages?.context) { [weak self] monitor, lines in
                guard let self, self.imageMonitor === monitor else { return }
                self.resetWikiImages()
                for line in lines { self.invalidateImage(line) }
            }
        }
        observedLines.removeAll { $0 == line }
        observedLines.append(line)
        await imageMonitor?.observe(path, line: line)
    }

    /// Limit completed observations independently of the thumbnail cache.
    /// In-flight decodes keep their registrations until they finish or cancel.
    private func trimObservations() async {
        guard observedLines.count > 96 else { return }
        let completed = observedLines.filter { loading[RequestPayload.imageKey($0)] == nil }
        guard completed.count > 96, let old = completed.first else { return }
        observedLines.removeAll { $0 == old }
        let key = RequestPayload.imageKey(old)
        images.removeObject(forKey: key as NSString)
        actions[key] = nil
        failed.remove(key)
        await imageMonitor?.forget(old)
    }

    func refreshAttachments() {
        imageMonitor = nil
        resetWikiImages()
        for line in observedLines { invalidateImage(line) }
    }

    private func invalidateImage(_ line: String) {
        let key = RequestPayload.imageKey(line)
        actions[key] = nil
        loading.removeValue(forKey: key)?.cancel()
        failed.remove(key)
        images.removeObject(forKey: key as NSString)
        pendingImageRanges.removeValue(forKey: line)
        observedLines.removeAll { $0 == line }
        guard let text = trackedStorage?.mutableString, !line.isEmpty else { return }
        // Look up current ranges only on a confirmed file change. No need to
        // shift the positions of every loaded image on every keystroke.
        var cursor = 0
        while cursor < text.length {
            let match = text.range(of: line, options: .literal, range: NSRange(location: cursor, length: text.length - cursor))
            guard match.location != NSNotFound else { break }
            let row = text.paragraphRange(for: match)
            cursor = NSMaxRange(row)
            guard !isCode(at: row.location), block(at: row.location) == nil,
                  text.substring(with: row).trimmingCharacters(in: .whitespacesAndNewlines) == line else { continue }
            onReady?(row)
        }
    }

    private func request(_ payload: RequestPayload) {
        let cacheKey = payload.cacheKey
        guard !failed.contains(cacheKey) else { return }

        if case .image(_, let lineKey, let range) = payload {
            var ranges = pendingImageRanges[lineKey] ?? []
            if !ranges.contains(range) {
                ranges.append(range)
                pendingImageRanges[lineKey] = ranges
            }
        }

        guard loading[cacheKey] == nil else { return }
        let generation = storageGeneration

        loading[cacheKey] = Task { [weak self, theme, document, libraryRoot] in
            guard !Task.isCancelled else { return }
            let image: NSImage?
            switch payload {
            case .mermaid(let diagramSource):
                guard let renderer = self?.renderer else { return }
                self?.renderCount += 1
                let rendered = await renderer.render(
                    source: diagramSource,
                    theme: theme,
                    targetWidth: Self.defaultMermaidTargetWidth,
                    scale: Self.defaultMermaidScale
                )
                if case .success(let snapshot) = rendered {
                    image = snapshot.makeNSImage()
                } else {
                    image = nil
                }
            case .image(let sourcePath, let lineKey, _):
                if let resolver = self?.wikiImages {
                    await self?.observeImage(path: sourcePath, line: lineKey)
                    guard !Task.isCancelled else { return }
                    let resolved = await resolver.display(sourcePath)
                    guard !Task.isCancelled else { return }
                    guard let display = resolved else {
                        image = nil
                        break
                    }
                    var video: ReaderWikiAttachment.Video?
                    if let path = display.videoPath {
                        let link = WikiLink.decode(sourcePath)
                        let alt = link == nil ? (Markdown.Document(parsing: lineKey).child(at: 0)?.child(at: 0) as? Markdown.Image)?.plainText : nil
                        let title = link?.caption ?? alt.flatMap { $0.isEmpty ? nil : $0 } ?? display.title
                        self?.hasVideos = true
                        video = .init(stamp: display.videoStamp, library: resolver.context, path: path, title: title)
                        image = video?.placeholder(link, width: 480)
                    } else if let cg = display.image {
                        let size = CGSize(width: cg.width, height: cg.height)
                        image = NSImage(cgImage: cg, size: WikiLink.decode(sourcePath)?.displaySize(size) ?? size)
                        image?.accessibilityDescription = WikiLink.decode(sourcePath)?.imageDescription ?? display.title
                    } else {
                        image = Self.actionImage(display.label)
                    }
                    self?.actions[cacheKey] = (display.href, video)
                    break
                }
                await self?.observeImage(path: sourcePath, line: lineKey)
                guard !Task.isCancelled else { return }
                if let cg = await Self.loadThumbnail(
                    path: sourcePath,
                    document: document,
                    libraryRoot: libraryRoot
                ) {
                    image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                } else {
                    image = nil
                }
            }

            guard !Task.isCancelled, let self else { return }
            self.loading.removeValue(forKey: cacheKey)
            if let image {
                let cost = image.representations.first.map { $0.pixelsWide * $0.pixelsHigh * 4 } ?? 0
                self.images.setObject(image, forKey: cacheKey as NSString, cost: cost)
                if generation == self.storageGeneration { self.notifyReady(for: payload) }
            } else {
                if self.failed.count >= 64 { self.failed.removeAll(keepingCapacity: true) }
                self.failed.insert(cacheKey)
                if case .image(_, let lineKey, _) = payload, generation == self.storageGeneration {
                    self.pendingImageRanges.removeValue(forKey: lineKey)
                }
            }
            if case .image = payload { await self.trimObservations() }
        }
    }

    private static func actionImage(_ label: String) -> NSImage {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingMiddle
        let text = NSAttributedString(string: label, attributes: [.font: NSFont.systemFont(ofSize: 14, weight: .medium),
                                                                  .foregroundColor: NSColor.linkColor, .paragraphStyle: style])
        let size = CGSize(width: min(470, ceil(text.size().width) + 2), height: 24)
        let image = NSImage(size: size, flipped: false) { rect in
            text.draw(in: rect.insetBy(dx: 0, dy: 2))
            return true
        }
        image.accessibilityDescription = label
        return image
    }

    private func notifyReady(for payload: RequestPayload) {
        guard let storage = trackedStorage, let onReady else {
            if case .image(_, let lineKey, _) = payload {
                pendingImageRanges.removeValue(forKey: lineKey)
            }
            return
        }

        let text = storage.mutableString
        let textLength = text.length
        var targets: [NSRange] = []

        switch payload {
        case .mermaid(let diagramSource):
            for fence in fences where fence.kind == .mermaid {
                let block = fence.range
                guard block.location >= 0,
                      block.length > 0,
                      block.length <= Self.maxMermaidSourceBytes,
                      NSMaxRange(block) <= textLength else { continue }
                guard (fence.diagramSource ?? Self.extractMermaidSource(from: text.substring(with: block))) == diagramSource else { continue }
                targets.append(block)
            }

        case .image(_, let lineKey, _):
            let candidates = pendingImageRanges.removeValue(forKey: lineKey) ?? []
            for candidate in candidates {
                guard candidate.location >= 0, candidate.location < textLength else { continue }
                let currentRange = text.paragraphRange(for: NSRange(location: candidate.location, length: 0))
                guard currentRange.length > 0,
                      NSMaxRange(currentRange) <= textLength,
                      !isCode(at: currentRange.location),
                      block(at: currentRange.location) == nil else { continue }
                let currentLine = text.substring(with: currentRange).trimmingCharacters(in: .whitespacesAndNewlines)
                guard currentLine == lineKey else { continue }
                if !targets.contains(currentRange) {
                    targets.append(currentRange)
                }
            }
        }

        for target in targets {
            guard target.location >= 0,
                  target.length > 0,
                  NSMaxRange(target) <= storage.length else { continue }
            onReady(target)
        }
    }

    // MARK: - Fence indexing & incremental updates

    /// A changed delimiter can turn earlier or later paragraphs into code, or
    /// back into prose. TextKit otherwise reuses those cached paragraphs until
    /// they leave the viewport. Leave the character edit and caret alone, then
    /// refresh only up to the next unchanged fence after the edited region.
    private func reindexAfterEdit(_ storage: NSTextStorage, range: NSRange, delta: Int) {
        let before = fences
        let oldStart = fenceIndex(at: range.location).map { fences[$0].range.location } ?? range.location
        let text = storage.mutableString
        index(text)
        guard range.length < text.length, !before.isEmpty || !fences.isEmpty, pendingFenceRefresh == nil else { return }
        let lineStart = text.paragraphRange(for: range).location
        let start = min(oldStart, lineStart, fenceIndex(at: lineStart).map { fences[$0].range.location } ?? lineStart)
        var end = text.length
        for (previous, current) in zip(before.reversed(), fences.reversed()) {
            guard current.range.location > NSMaxRange(range),
                  previous.range.location + delta == current.range.location,
                  previous.range.length == current.range.length, previous.kind == current.kind else { break }
            end = current.range.location
        }
        guard end > start else { return }
        pendingFenceRefresh = NSRange(location: start, length: end - start)
        Task { [weak self, weak storage] in
            guard let self, let range = self.pendingFenceRefresh else { return }
            self.pendingFenceRefresh = nil
            guard let storage, storage === self.trackedStorage else { return }
            self.onReady?(range)
        }
    }

    private func fenceIndex(at offset: Int) -> Int? {
        guard offset >= 0, offset != NSNotFound, !fences.isEmpty else { return nil }
        var low = 0
        var high = fences.count - 1
        while low <= high {
            let mid = low + (high - low) / 2
            let candidate = fences[mid]
            if offset < candidate.range.location {
                high = mid - 1
            } else if offset >= NSMaxRange(candidate.range) {
                low = mid + 1
            } else {
                return mid
            }
        }
        return nil
    }

    func index(_ text: NSString) {
        indexCount += 1
        listDependencies.removeAll(keepingCapacity: true)
        fences.removeAll(keepingCapacity: true)
        let totalLength = text.length
        guard totalLength >= 3 else { return }

        struct OpenFence {
            let start: Int
            let openingLength: Int
            let character: Character
            let count: Int
            let language: String?
        }

        var lists = MarkdownContainerFence.ListContext()
        var listCursor = 0, contextStart = 0
        func containerFence(_ line: NSRange, _ source: String) -> MarkdownContainerFence? {
            // Only inspect intervening prose for indented candidates. A flush
            // left opener resets list context. Never parse a fence body as a list.
            if source.first == " " || source.first == "\t" {
                // An unindented nonblank line resets the stack. Edits above
                // that line only shift the fence, as for top-level blocks.
                while listCursor < line.location {
                    let row = text.paragraphRange(for: NSRange(location: listCursor, length: 0))
                    if lists.consume(text.substring(with: row))?.column == 0 { contextStart = row.location }
                    listCursor = NSMaxRange(row)
                }
                let dependency = NSRange(location: contextStart, length: line.location - contextStart)
                if listDependencies.last?.location == contextStart {
                    listDependencies.removeLast()
                }
                listDependencies.append(dependency)
            } else {
                contextStart = line.location
            }
            listCursor = NSMaxRange(line)
            guard let context = lists.consume(source), context.indent > 0, context.column - context.indent <= 3 else { return MarkdownContainerFence(source) }
            return MarkdownContainerFence(source, continuationIndent: context.indent)
        }

        var opening: OpenFence?
        var cursor = 0
        // Cache the next hit of each kind. Alternating distant marker types
        // must not rescan the rest of a large document for each opening fence.
        var tick = -1
        var tilde = -1
        while cursor < totalLength {
            let search = NSRange(location: cursor, length: totalLength - cursor)
            if tick < cursor { tick = text.range(of: "```", options: .literal, range: search).location }
            if tilde < cursor { tilde = text.range(of: "~~~", options: .literal, range: search).location }
            let offset = min(tick, tilde)
            guard offset != NSNotFound else { break }
            let nextRange = NSRange(location: offset, length: 3)
            let line = text.paragraphRange(for: nextRange)
            let nextCursor = NSMaxRange(line)
            guard nextCursor > cursor else { break }
            cursor = nextCursor

            let prefixLength = nextRange.location - line.location
            let lineText = text.substring(with: line)
            if opening == nil, let container = containerFence(line, lineText) {
                // Consume the matching closer so it cannot start a new fence.
                var closingLength = 0
                while cursor < totalLength {
                    let row = text.paragraphRange(for: NSRange(location: cursor, length: 0))
                    let kind = container.classify(text.substring(with: row))
                    if kind == .outside { break }
                    cursor = NSMaxRange(row)
                    if kind == .closing {
                        closingLength = row.length
                        break
                    }
                }
                listCursor = cursor
                fences.append(Fence(range: NSRange(location: line.location, length: cursor - line.location),
                                    openingLength: line.length, closingLength: closingLength,
                                    kind: .code, language: container.language, isContainer: true))
                continue
            }
            guard prefixLength <= 3, let parsed = Self.parseFenceLine(lineText) else { continue }

            if let open = opening {
                if parsed.character == open.character,
                   parsed.count >= open.count,
                   parsed.info.isEmpty {
                    let blockRange = NSRange(location: open.start, length: nextCursor - open.start)
                    fences.append(
                        Fence(
                            range: blockRange,
                            openingLength: open.openingLength,
                            closingLength: line.length,
                            kind: open.language == "mermaid" ? .mermaid : .code, language: open.language
                        )
                    )
                    listCursor = cursor
                    opening = nil
                }
            } else {
                if parsed.character == "`", parsed.info.contains("`") {
                    continue
                }
                let language = parsed.info
                    .split(whereSeparator: \.isWhitespace)
                    .first?
                    .lowercased()
                opening = OpenFence(
                    start: line.location,
                    openingLength: line.length,
                    character: parsed.character,
                    count: parsed.count,
                    language: language
                )
            }
        }

        if let open = opening {
            fences.append(
                Fence(
                    range: NSRange(location: open.start, length: totalLength - open.start),
                    openingLength: open.openingLength,
                    closingLength: 0,
                    kind: .code, language: open.language
                )
            )
        }
    }

    private func shiftPendingImageRanges(range: NSRange, delta: Int, lines: NSRange, textLength: Int) {
        guard !pendingImageRanges.isEmpty else { return }
        let oldStart = range.location
        let oldEnd = NSMaxRange(range) - delta
        for (key, ranges) in pendingImageRanges {
            var updated: [NSRange] = []
            updated.reserveCapacity(ranges.count)
            for pending in ranges {
                let shifted: NSRange
                if pending.location >= oldEnd {
                    shifted = NSRange(location: pending.location + delta, length: pending.length)
                } else if NSMaxRange(pending) <= oldStart {
                    shifted = pending
                } else {
                    shifted = lines
                }
                guard shifted.location >= 0, shifted.length > 0, NSMaxRange(shifted) <= textLength else {
                    continue
                }
                if !updated.contains(shifted) {
                    updated.append(shifted)
                }
            }
            if updated.isEmpty {
                pendingImageRanges.removeValue(forKey: key)
            } else {
                pendingImageRanges[key] = updated
            }
        }
    }

    // MARK: - Pure parsing & validation helpers

    private static func containsFenceMarker(in text: NSString, range: NSRange) -> Bool {
        guard range.length >= 3 else { return false }
        return text.range(of: "```", options: .literal, range: range).location != NSNotFound
            || text.range(of: "~~~", options: .literal, range: range).location != NSNotFound
    }

    private static func parseFenceLine(_ line: String) -> ParsedFenceLine? {
        var idx = line.startIndex
        let end = line.endIndex

        while idx < end, line[idx] == " " {
            idx = line.index(after: idx)
        }
        guard idx < end else { return nil }

        let fenceChar = line[idx]
        guard fenceChar == "`" || fenceChar == "~" else { return nil }

        var count = 0
        while idx < end, line[idx] == fenceChar {
            count += 1
            idx = line.index(after: idx)
        }
        guard count >= 3 else { return nil }

        let info = line[idx...].trimmingCharacters(in: .whitespacesAndNewlines)
        return ParsedFenceLine(character: fenceChar, count: count, info: info)
    }

    static func extractMermaidSource(from fencedBlock: String, maxBytes: Int = maxMermaidSourceBytes) -> String? {
        guard !fencedBlock.isEmpty, fencedBlock.utf8.count <= maxBytes else { return nil }
        let lines = fencedBlock.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let trailingDrop = lines.last?.isEmpty == true ? 2 : 1
        guard lines.count > 1 + trailingDrop else { return nil }
        let code = lines.dropFirst().dropLast(trailingDrop).joined(separator: "\n")
        guard !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              code.utf8.count <= maxBytes else { return nil }
        return code
    }

    /// Only parse a candidate image line, using the same CommonMark parser as
    /// other document features. Mixed content remains editable in place.
    static func imagePrefix(in line: String) -> Int? {
        let indent = line.prefix(4).prefix(while: { $0 == " " }).count
        guard indent <= 3, line.dropFirst(indent).hasPrefix("![") else { return nil }
        return indent
    }

    static func extractImageSource(from line: String) -> String? {
        guard imagePrefix(in: line) != nil else { return nil }
        if let wiki = WikiLink.matches(line).first, wiki.isAttachmentEmbed, wiki.raw == line.trimmingCharacters(in: .whitespacesAndNewlines) { return wiki.href }
        let document = Markdown.Document(parsing: line, options: [.disableSmartOpts])
        guard document.childCount == 1, let paragraph = document.child(at: 0) as? Markdown.Paragraph,
              paragraph.childCount == 1, let image = paragraph.child(at: 0) as? Markdown.Image,
              let path = image.source, !path.isEmpty else { return nil }
        return path
    }

    private static func isActive(_ active: Int, in target: NSRange, endsWithNewline: Bool) -> Bool {
        guard active != NSNotFound, active >= 0 else { return false }
        if NSLocationInRange(active, target) { return true }
        return active == NSMaxRange(target) && !endsWithNewline
    }

    private static func trailingNewline(in line: String) -> String {
        if let last = line.last, last.isNewline {
            return String(last)
        }
        return ""
    }

    @concurrent
    static func loadThumbnail(
        path: String,
        document: URL,
        libraryRoot: URL,
        maxFileBytes: Int = maxImageFileBytes,
        maxPixelDimension: Int = maxImagePixelDimension,
        maxPixels: Int = maxImagePixels,
        maxThumbnailPixelSize: Int = maxThumbnailPixelSize
    ) async -> CGImage? {
        guard maxFileBytes > 0,
              maxPixelDimension > 0,
              maxPixels > 0,
              maxThumbnailPixelSize > 0 else { return nil }

        guard let url = LibraryFileSystem.resolveLocalAssetURL(
            source: path,
            relativeTo: document,
            in: libraryRoot
        ) else { return nil }

        return try? ICloudDrive.withoutMaterializing {
            guard ICloudDrive.current.metadata(at: url).isLocal, let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let fileSize = values.fileSize,
                  fileSize > 0,
                  fileSize <= maxFileBytes else { return nil }

            guard let source = CGImageSourceCreateWithURL(
                url as CFURL,
                [kCGImageSourceShouldCache: false] as CFDictionary
            ) else { return nil }
            return thumbnail(source, maxPixelDimension: maxPixelDimension, maxPixels: maxPixels, maxThumbnailPixelSize: maxThumbnailPixelSize)
        }
    }

    nonisolated static func thumbnail(_ source: CGImageSource, maxPixelDimension: Int = maxImagePixelDimension, maxPixels: Int = maxImagePixels, maxThumbnailPixelSize: Int = maxThumbnailPixelSize) -> CGImage? {
        guard CGImageSourceGetCount(source) > 0 else { return nil }

        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let pixelHeight = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              pixelWidth > 0,
              pixelHeight > 0,
              pixelWidth <= maxPixelDimension,
              pixelHeight <= maxPixelDimension,
              Int64(pixelWidth) * Int64(pixelHeight) <= Int64(maxPixels) else { return nil }

        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxThumbnailPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary),
            thumbnail.width > 0,
            thumbnail.height > 0,
            thumbnail.width <= maxThumbnailPixelSize,
            thumbnail.height <= maxThumbnailPixelSize else { return nil }

        return thumbnail
    }
}

package final class MediaAttachment: NSTextAttachment {
    var action: String?
    var wiki: WikiLink?
    package var video: ReaderWikiAttachment.Video?

    private static let maxHeight: CGFloat = 360
    private static let fallbackWidth: CGFloat = 680

    override package func attachmentBounds(
        for attributes: [NSAttributedString.Key: Any],
        location: any NSTextLocation,
        textContainer: NSTextContainer?,
        proposedLineFragment line: CGRect,
        position: CGPoint
    ) -> CGRect {
        fittedBounds(line)
    }

    package func fittedBounds(_ line: CGRect) -> CGRect {
        guard let size = image?.size,
              size.width.isFinite,
              size.height.isFinite,
              size.width > 0,
              size.height > 0 else { return .zero }

        if wiki != nil || video != nil, line.width.isFinite, line.width > 0 {
            return WikiImageLayout.fit(size, width: line.width)
        }

        let availableWidth: CGFloat
        if line.width.isFinite, line.width > 12 {
            availableWidth = line.width - 12
        } else {
            availableWidth = max(1, min(size.width, Self.fallbackWidth))
        }

        let scale = min(1, availableWidth / size.width, Self.maxHeight / size.height)
        guard scale.isFinite, scale > 0 else { return .zero }
        return CGRect(
            x: 0,
            y: 0,
            width: max(1, floor(size.width * scale)),
            height: max(1, floor(size.height * scale))
        )
    }
}
