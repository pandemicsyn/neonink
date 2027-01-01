import AVKit
import NeonInkCore
import UniformTypeIdentifiers

/// Serve only this attachment, pinned to the descriptor validated by the library.
/// AVFoundation requests ranges on a private serial queue, including after seeks.
private final class VideoLoader: NSObject, AVAssetResourceLoaderDelegate {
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
        do {
            if let data = request.dataRequest {
                var offset = Int(data.currentOffset)
                let start = Int(data.requestedOffset)
                guard start >= 0, offset >= start, offset <= file.length, data.requestedLength >= 0 else { return false }
                let end = data.requestsAllDataToEndOfResource ? file.length : start + min(file.length - start, data.requestedLength)
                while offset < end {
                    if request.isCancelled { return true }
                    let next = offset + min(end - offset, 256 * 1024)
                    data.respond(with: try file.read(offset..<next))
                    offset = next
                }
            }
            request.finishLoading()
        } catch {
            request.finishLoading(with: error)
        }
        return true
    }
}

package final class ReaderVideoView: AVPlayerView {
    package var videoID: UUID { loader.video.id }
    private let loader: VideoLoader
    private var observation: NSKeyValueObservation?

    package init(video: ReaderWikiAttachment.Video, frame: NSRect) {
        loader = VideoLoader(video)
        super.init(frame: frame)
        setAccessibilityLabel(video.title)
        controlsStyle = .inline
        let asset = AVURLAsset(url: loader.url, options: [AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue])
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "app.neonink.video", qos: .userInitiated))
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
