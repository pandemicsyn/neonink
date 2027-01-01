import AppKit
import CoreServices
import ImageIO
import MarkdownKit
import NeonInkCore
import UniformTypeIdentifiers

/// Only a control drawn by the renderer can initiate a download. A link typed
/// into a document can still show the attachment sheet, never start a transfer.
package enum AttachmentAction {
    private static let prefix = "?neonink-download-\(UUID().uuidString)="

    private static func key(_ source: DocumentID) -> String {
        prefix + source.libraryID.uuidString + "/" + Data(source.relativePath.utf8).base64EncodedString() + ":"
    }

    static func download(_ path: String, from source: DocumentID, inlineImage: Bool = false) -> String {
        key(source) + (inlineImage ? "image:" : "file:") + MarkdownAttachment.href(for: path)
    }

    package static func target(_ href: String, from source: DocumentID, imageOnly: Bool = false) -> String? {
        let start = key(source)
        guard href.hasPrefix(start) else { return nil }
        let action = href.dropFirst(start.count)
        let kind = action.hasPrefix("image:") ? "image:" : "file:"
        guard action.hasPrefix(kind), !imageOnly || kind == "image:" else { return nil }
        return MarkdownAttachment.path(String(action.dropFirst(kind.count)), from: source.relativePath)
    }
}

struct AttachmentDisplay: Sendable {
    let title: String
    let href: String
    var videoPath: String?
    var videoStamp: LocalAsset.PhotoStamp?
    var image: CGImage?
    var status: String?

    var label: String { status.map { "\(title)  ·  \($0)" } ?? title }
}

/// One lazy inventory per open preview, independent of the number of embeds.
public actor WikiImages {
    package nonisolated let context: WikiLibrary
    private var watcher: FSEventsWatcher?
    private let watch: Bool
    private var index: WikiIndex?
    private let drive: ICloudDrive

    private enum Target: Equatable {
        case missing, unavailable, unique(String), ambiguous

        init(_ paths: [String], complete: Bool) {
            switch paths.count {
            case 0: self = complete ? .missing : .unavailable
            case 1: self = .unique(paths[0])
            default: self = .ambiguous
            }
        }
    }

    private struct References {
        var names = Set<String>()
        var parents = Set<String>()
        var wiki: [String: (WikiLink, Target)] = [:]

        func changed(in index: WikiIndex, from source: String) -> Bool {
            wiki.values.contains { link, previous in
                Target(index.targets(link, from: source), complete: index.isComplete) != previous
            }
        }

        mutating func insert(_ path: String) {
            names.insert((path as NSString).lastPathComponent.lowercased())
            var parent = (path as NSString).deletingLastPathComponent.lowercased()
            while !parent.isEmpty, parents.insert(parent).inserted {
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
    }

    private var displayed = References()
    private var rendering: (id: UUID, references: References)?
    private lazy var root = FSEventsEventClassifier.normalizeComparisonPath(
        LibraryFileSystem.canonicalDirectoryURL(for: context.library.rootURL).path
    )
    private let onChange: (@MainActor @Sendable (WikiImages) -> Void)?

    package init(_ context: WikiLibrary, watch: Bool = false, drive: ICloudDrive = .current,
                 onChange: (@MainActor @Sendable (WikiImages) -> Void)? = nil) {
        self.drive = drive
        self.onChange = onChange
        self.context = context
        self.watch = watch
    }

    /// The prior document stays visible while its replacement is being laid out.
    func beginRender() -> UUID? {
        guard onChange != nil, !Task.isCancelled else { return nil }
        let id = UUID()
        rendering = (id, References())
        return id
    }

    func finishRender(_ id: UUID) {
        guard let current = rendering, current.id == id else { return }
        if !Task.isCancelled { displayed = current.references }
        rendering = nil
    }

    private func relativeFolder(_ path: String) -> String? {
        let prefix = root == "/" ? root : root + "/"
        if let suffix = LibraryFileSystem.pathSuffix(path, afterFolderPrefix: prefix) { return String(suffix) }
        // A case-insensitive volume can report a different spelling of the root.
        // Count separators instead of bytes because case conversion can change length.
        guard LibraryFileSystem.pathSuffix(path.lowercased(), afterFolderPrefix: prefix.lowercased()) != nil else { return nil }
        let depth = LibraryFileSystem.pathComponents(prefix).count - 1
        return LibraryFileSystem.pathComponents(path).dropFirst(depth).joined(separator: "/")
    }

    func changed(_ events: [RawFileSystemEvent]) async {
        index = nil
        guard !displayed.names.isEmpty || rendering?.references.names.isEmpty == false else { return }
        var checkWiki = false
        let hasWiki = !displayed.wiki.isEmpty || rendering?.references.wiki.isEmpty == false
        let matches = events.contains { event in
            if event.flags == UInt32(kFSEventStreamEventFlagHistoryDone) { return false }
            if event.requiresRescan { return true }
            if !event.isFileOnly {
                let path = FSEventsEventClassifier.normalizeComparisonPath(event.path)
                if path.lowercased() == root.lowercased() { return true }
                if let relative = relativeFolder(path) {
                    // Match known assets first. Only speculative wiki lookups
                    // should be filtered by the library's original-case rules.
                    let parent = relative.lowercased()
                    if displayed.parents.contains(parent) || rendering?.references.parents.contains(parent) == true { return true }
                    let structural = UInt32(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemRemoved)
                    if hasWiki, !checkWiki, event.flags & structural != 0,
                       !LibraryFileSystem.isPathExcluded(relativePath: relative, exclusions: context.library.exclusions, isDirectory: true) {
                        checkWiki = true
                    }
                }
                if event.flags & UInt32(kFSEventStreamEventFlagItemIsFile) == 0,
                   event.flags & UInt32(kFSEventStreamEventFlagItemIsDir) != 0 { return false }
            }
            let name = (event.path as NSString).lastPathComponent
            let logical = (ICloudDrive.logicalName(forPlaceholder: name) ?? name).lowercased()
            return displayed.names.contains(logical) || rendering?.references.names.contains(logical) == true
        }
        if matches {
            await onChange?(self)
        } else if checkWiki {
            // A moved subtree can introduce a new short-name match. Reuse one
            // inventory for the batch and only redraw if the resolution changed.
            let scanned = ICloudDrive.$current.withValue(drive) { context.attachmentIndex() }
            if !watch || watcher != nil { index = scanned }
            let source = context.source.relativePath
            if displayed.changed(in: scanned, from: source) || rendering?.references.changed(in: scanned, from: source) == true {
                await onChange?(self)
            }
        }
    }

    private func observe(_ path: String) {
        if rendering != nil { rendering?.references.insert(path) }
        else if onChange != nil { displayed.insert(path) }
        guard watch, watcher == nil else { return }
        watcher = FSEventsWatcher(rootPath: context.library.rootPath, libraryID: context.library.id) { [weak self] events in
            Task { await self?.changed(events) }
        }
    }

    func display(_ href: String) -> AttachmentDisplay? {
        ICloudDrive.$current.withValue(drive) { resolve(href) }
    }

    private static let imageTypes = [UTType.image]
        + (CGImageSourceCopyTypeIdentifiers() as? [String] ?? []).compactMap { UTType($0) }

    /// Markdown image syntax accepts any file. Rule out known models, PDFs, videos
    /// and archives by name so a render never reads them. Unknown types may be images.
    static func mayBeImage(_ path: String) -> Bool {
        guard let type = UTType(filenameExtension: (path as NSString).pathExtension), !type.isDynamic else { return true }
        return imageTypes.contains { type.conforms(to: $0) }
    }

    private func resolve(_ href: String) -> AttachmentDisplay? {
        guard !Task.isCancelled else { return nil }
        let path: String
        let preview: Bool
        let title: String
        let wiki = WikiLink.decode(href)
        if let link = wiki {
            guard link.isAttachmentEmbed else { return nil }
            observe(link.path)
            if index == nil {
                let scanned = context.attachmentIndex()
                guard !Task.isCancelled else { return nil }
                index = scanned
            }
            defer { if watch, watcher == nil { index = nil } }
            let paths = index?.targets(link, from: context.source.relativePath) ?? []
            let target = Target(paths, complete: index?.isComplete == true)
            if onChange != nil {
                let entry = (link, target)
                if rendering != nil { rendering?.references.wiki[link.path] = entry }
                else { displayed.wiki[link.path] = entry }
            }
            switch target {
            case .unavailable: return AttachmentDisplay(title: link.label, href: href, status: "File unavailable")
            case .missing:
                guard link.isImage || link.path.lowercased().hasSuffix(".mp4") else { return nil }
                return AttachmentDisplay(title: link.label, href: href, status: "File not found")
            case .ambiguous: return AttachmentDisplay(title: link.label, href: href, status: "Choose a file")
            case .unique(let resolved): path = resolved
            }
            preview = link.isImage
            title = link.label
        } else {
            guard let exact = MarkdownAttachment.path(href, from: context.source.relativePath, image: true) else { return nil }
            path = context.canonicalPath(exact) ?? exact
            preview = Self.mayBeImage(path)
            title = (path as NSString).lastPathComponent
        }
        var result = AttachmentDisplay(title: title, href: wiki == nil ? MarkdownAttachment.href(for: path) : href)
        observe(path)
        let availability = context.availability(path)
        switch availability {
        case .cloudOnly:
            let action = AttachmentAction.download(path, from: context.source, inlineImage: preview)
            return AttachmentDisplay(title: (path as NSString).lastPathComponent, href: action, status: "Download")
        case .downloading: result.status = "Downloading…"
        case .missing: result.status = "File not found"
        case .inaccessible:
            if context.isDirectory(path) {
                result.status = "File unavailable"
            } else {
                result.status = preview ? "Can’t open image" : "Can’t open file"
            }
        case .unavailable: result.status = "File unavailable"
        case .local:
            if path.lowercased().hasSuffix(".mp4") {
                result.videoPath = path
                result.videoStamp = context.openLocalAsset(path)?.photoStamp
            } else if preview, let data = context.file(path, readLimit: LivePreviewMedia.maxImageFileBytes)?.data,
                      let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) {
                result.image = LivePreviewMedia.thumbnail(source)
            }
        }
        return result
    }
}

enum WikiImageLayout {
    static func fit(_ size: CGSize, width: CGFloat) -> CGRect {
        // Keep pathological aspect ratios from creating million-point line fragments.
        let scale = min(1, max(1, width) / size.width, 4096 / size.height)
        return CGRect(x: 0, y: 0, width: size.width * scale, height: size.height * scale)
    }

    static func configure(_ style: NSMutableParagraphStyle) {
        style.alignment = .left
        // Multiplying the whole image height by the prose leading leaves a large gap.
        style.lineHeightMultiple = 1
        style.paragraphSpacingBefore = 0
        style.paragraphSpacing = 10
    }
}

package final class ReaderWikiAttachment: NSTextAttachment {
    package struct Video: Sendable {
        let id = UUID()
        let stamp: LocalAsset.PhotoStamp?
        package let library: WikiLibrary
        package let path: String
        package let title: String

        func placeholder(_ link: WikiLink?, width: CGFloat = 800) -> NSImage {
            let natural = CGSize(width: width, height: width * 9 / 16)
            let size = link?.displaySize(natural) ?? natural
            let name = (path as NSString).lastPathComponent
            let image = NSImage(size: size, flipped: false) { rect in
                NSColor.controlBackgroundColor.setFill()
                rect.fill()
                let style = NSMutableParagraphStyle()
                style.alignment = .center
                style.lineBreakMode = .byTruncatingMiddle
                let label = NSAttributedString(string: name, attributes: [.font: NSFont.systemFont(ofSize: 16), .foregroundColor: NSColor.linkColor, .paragraphStyle: style])
                label.draw(in: CGRect(x: 0, y: rect.midY - 12, width: rect.width, height: 24))
                return true
            }
            image.accessibilityDescription = title
            return image
        }
    }

    package fileprivate(set) var video: Video?

    /// TextKit can resize between debounced document renders.
    override package func attachmentBounds(
        for _: NSTextContainer?, proposedLineFragment line: CGRect, glyphPosition _: CGPoint, characterIndex _: Int
    ) -> CGRect {
        guard line.width > 0, line.width < bounds.width else { return bounds }
        return WikiImageLayout.fit(bounds.size, width: line.width)
    }
}

extension MarkdownDocumentRenderer {
    struct LocalImage {
        let href: String
        let destination: URL?
    }

    static func prepareAttachments(_ document: DocumentNode, context: WikiLibrary?, markers: inout [String: LocalImage]) -> DocumentNode {
        func needsPreparation(_ node: MarkdownNode) -> Bool {
            node is ImageNode || (node is HeaderNode && node.children.isEmpty) || node.children.contains(where: needsPreparation)
        }
        guard needsPreparation(document) else { return document }
        // A unique temporary destination keeps adjacent copies separate. Preserve
        // enclosing links so a local [![map](map.png)](Trip.md) still opens Trip.
        var destinations = [UUID: URL]()
        func remember(_ node: MarkdownNode, destination: URL) {
            if node is ImageNode { destinations[node.id] = destination }
            for child in node.children { remember(child, destination: destination) }
        }
        let children = AST.transform(document.children) { node in
            // A childless heading would disappear in layout, losing its fold
            // boundary. Give it the same label as the document outline.
            if let header = node as? HeaderNode, header.children.isEmpty {
                return .skipChildren(HeaderNode(range: header.range, level: header.level,
                                                children: [TextNode(range: nil, text: "Untitled Heading")]))
            }
            if let link = node as? LinkNode, let raw = link.destination, let destination = URL(string: raw) {
                remember(link, destination: destination)
            }
            guard let image = node as? ImageNode, let source = image.source,
                  let url = URL(string: source), url.isFileURL else { return .unchanged }
            let alt = image.altText.flatMap { $0.isEmpty ? nil : $0 } ?? url.lastPathComponent
            guard let context else {
                return ICloudDrive.current.metadata(at: url).isLocal ? .unchanged : .skipChildren(TextNode(range: image.range, text: alt))
            }
            guard let path = LibraryFileSystem.relativePath(from: context.library.rootURL, to: url) else {
                return .skipChildren(TextNode(range: image.range, text: alt))
            }
            let marker = "?neonink-image=\(image.id.uuidString)"
            markers[marker] = LocalImage(href: MarkdownAttachment.href(for: path), destination: destinations[image.id])
            return .skipChildren(LinkNode(range: image.range, destination: marker, title: image.title,
                                          children: [TextNode(range: nil, text: alt)]))
        }
        return DocumentNode(range: document.range, children: children)
    }

    /// Returns whether the text refers to files whose contents or availability shaped the result.
    static func embedImages(in text: NSMutableAttributedString, using images: WikiImages, markers: [String: LocalImage], width: CGFloat, offsets: inout [Int]) async -> Bool {
        var links: [(NSRange, String)] = []
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let url = value as? URL else { return }
            guard let link = WikiLink.decode(url.absoluteString) else {
                if markers[url.absoluteString] != nil { links.append((range, url.absoluteString)) }
                return
            }
            guard link.isAttachmentEmbed else { return }
            let length = link.label.utf16.count
            guard length > 0, range.length % length == 0 else { return }
            for location in stride(from: range.location, to: NSMaxRange(range), by: length) {
                links.append((NSRange(location: location, length: length), link.href))
            }
        }
        for (range, marker) in links.reversed() {
            let before = text.length
            defer {
                if text.length != before {
                    for index in offsets.indices.reversed() {
                        if offsets[index] < NSMaxRange(range) { break }
                        offsets[index] += text.length - before
                    }
                }
            }
            let original = markers[marker]
            let href = original?.href ?? marker
            guard !Task.isCancelled else { return true }
            guard let display = await images.display(href) else { continue }
            var attrs = text.attributes(at: range.location, effectiveRange: nil)
            attrs[.link] = URL(string: display.href)
            if display.status != nil {
                attrs[.toolTip] = display.label
                text.replaceCharacters(in: range, with: NSAttributedString(string: display.label, attributes: attrs))
                continue
            }
            if let destination = original?.destination { attrs[.link] = destination }
            let link = WikiLink.decode(href)
            let label = text.attributedSubstring(from: range).string
            let attachment = ReaderWikiAttachment()
            if let path = display.videoPath, original?.destination == nil {
                let title = link?.caption ?? label
                let video = ReaderWikiAttachment.Video(stamp: display.videoStamp, library: images.context, path: path, title: title)
                let image = video.placeholder(link)
                attachment.video = video
                attachment.image = image
                attachment.bounds = WikiImageLayout.fit(image.size, width: width)
                attrs[.toolTip] = title
            } else if let cg = display.image {
                let description = link?.imageDescription ?? label
                let natural = CGSize(width: cg.width, height: cg.height)
                let size = link?.displaySize(natural) ?? natural
                attachment.image = NSImage(cgImage: cg, size: size)
                attachment.image?.accessibilityDescription = description
                attachment.bounds = WikiImageLayout.fit(size, width: width)
                attrs[.toolTip] = original?.destination?.absoluteString ?? "Show attachment options for \(description)"
            } else {
                if let url = attrs[.link] as? URL { text.addAttribute(.link, value: url, range: range) }
                continue
            }
            let string = text.mutableString
            let end = NSMaxRange(range)
            if range.location == 0 || string.character(at: range.location - 1) == 10,
               end == string.length || string.character(at: end) == 10,
               let style = (attrs[.paragraphStyle] as? NSParagraphStyle ?? .default).mutableCopy() as? NSMutableParagraphStyle,
               style.textBlocks.isEmpty {
                WikiImageLayout.configure(style)
                text.addAttribute(.paragraphStyle, value: style, range: string.paragraphRange(for: range))
                attrs[.paragraphStyle] = style
            }
            attrs[.attachment] = attachment
            text.replaceCharacters(in: range, with: NSAttributedString(string: "\u{fffc}", attributes: attrs))
        }
        return !links.isEmpty
    }
}
