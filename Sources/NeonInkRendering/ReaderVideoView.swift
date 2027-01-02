import AVKit
import NeonInkCore
import UniformTypeIdentifiers

/// Serve only this attachment, pinned to the descriptor validated by the library.
/// AVFoundation requests ranges on a private serial queue, including after seeks.
private final class VideoLoader: NSObject, AVAssetResourceLoaderDelegate {
    let queue = DispatchQueue(label: "app.neonink.video", qos: .userInitiated)
    let video: ReaderWikiAttachment.Video
    private lazy var file = video.library.openLocalAsset(video.path)
    let url = URL(string: "neonink-video://local/\(UUID().uuidString).mp4")!

    init(_ video: ReaderWikiAttachment.Video) {
        self.video = video
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard request.request.url == url, let file else { return false }
        if let info = request.contentInformationRequest {
            info.contentType = UTType.mpeg4Movie.identifier
            info.contentLength = Int64(file.length)
            info.isByteRangeAccessSupported = true
        }
        guard let data = request.dataRequest else {
            request.finishLoading()
            return true
        }
        let offset = Int(data.currentOffset)
        let start = Int(data.requestedOffset)
        guard start >= 0, offset >= start, offset <= file.length, data.requestedLength >= 0 else { return false }
        let end = data.requestsAllDataToEndOfResource ? file.length : start + min(file.length - start, data.requestedLength)
        respond(to: request, from: offset, through: end)
        return true
    }

    /// Yield to seeks and cancellations between chunks, even for an open-ended request.
    private func respond(to request: AVAssetResourceLoadingRequest, from offset: Int, through end: Int) {
        guard !request.isCancelled, let file else { return }
        do {
            if offset < end {
                let next = offset + min(end - offset, 256 * 1024)
                request.dataRequest?.respond(with: try file.read(offset..<next))
                if next < end {
                    queue.async(execute: DispatchWorkItem { [weak self] in
                        self?.respond(to: request, from: next, through: end)
                    })
                    return
                }
            }
            request.finishLoading()
        } catch {
            request.finishLoading(with: error)
        }
    }
}

package final class ReaderVideoView: AVPlayerView {
    package func matches(_ video: ReaderWikiAttachment.Video) -> Bool {
        let current = loader.video
        return current.id == video.id || (current.stamp != nil && current.stamp == video.stamp &&
            current.library == video.library && current.path == video.path && current.title == video.title)
    }

    package var showAttachment: (() -> Void)? {
        didSet {
            guard actionPopUpButtonMenu == nil else { return }
            let menu = NSMenu()
            let item = menu.addItem(withTitle: "Show Attachment Options…", action: #selector(openAttachment), keyEquivalent: "")
            item.target = self
            actionPopUpButtonMenu = menu
        }
    }

    @objc private func openAttachment() { showAttachment?() }

    /// NSTextView registers an I-beam over the entire editing surface.
    override package func resetCursorRects() {
        super.resetCursorRects()
        addCursorRect(visibleRect, cursor: .arrow)
    }

    override package func cursorUpdate(with event: NSEvent) {
        NSCursor.arrow.set()
    }

    override package func scrollWheel(with event: NSEvent) {
        if let scroll = enclosingScrollView { scroll.scrollWheel(with: event) }
        else { super.scrollWheel(with: event) }
    }

    private let loader: VideoLoader
    private var observation: NSKeyValueObservation?

    package init(video: ReaderWikiAttachment.Video, frame: NSRect) {
        loader = VideoLoader(video)
        super.init(frame: frame)
        setAccessibilityLabel(video.title)
        controlsStyle = .inline
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect], owner: self))
        let asset = AVURLAsset(url: loader.url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        let item = AVPlayerItem(asset: asset)
        player = AVPlayer(playerItem: item)
        observation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            Task { @MainActor in
                // Reveal the underlying attachment link so the file can still be opened.
                self?.isHidden = true
            }
        }
    }

    override package func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { player?.pause() }
    }

    package required init?(coder: NSCoder) { nil }
}
