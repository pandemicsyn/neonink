import AppKit
import SwiftUI

/// Keeps a picture of the outgoing note on screen while the next one loads,
/// opens in its editor and decodes its first images, then cuts to the result.
/// The new note is live underneath the whole time, so nothing waits for this.
@MainActor
final class ReaderHandoff {
    /// Slower opens fall through to `ReaderAurora`, which appears at the same moment.
    static let limit = ReaderAurora.delay

    weak var stage: ReaderHandoffView?
    private var task: Task<Void, Never>?

    var isHolding: Bool { stage?.isHolding == true }

    /// Call before changing any reader state. A second open during a handoff
    /// keeps the original picture and deadline, so the held note can't linger.
    func begin(until isSettled: @escaping @MainActor () -> Bool) {
        guard !isHolding, let stage, stage.hold() else { return }
        task?.cancel()
        task = Task { [weak self, weak stage] in
            let deadline = ContinuousClock.now + Self.limit
            // Settling can invalidate layout one last time. Let a frame pass
            // and check again before showing the page.
            var settledChecks = 0
            while settledChecks < 2, ContinuousClock.now < deadline, stage?.isHolding == true {
                try? await Task.sleep(for: .milliseconds(8))
                guard !Task.isCancelled else { return }
                guard stage?.isPagePending == false, isSettled() else {
                    settledChecks = 0
                    continue
                }
                // Live requests its images as TextKit lays them out.
                stage?.window?.layoutIfNeeded()
                settledChecks = isSettled() ? settledChecks + 1 : 0
            }
            stage?.release()
            self?.task = nil
        }
    }
}

struct ReaderHandoffStage: NSViewRepresentable {
    let handoff: ReaderHandoff
    let isPagePending: Bool

    func makeNSView(context _: Context) -> ReaderHandoffView {
        let view = ReaderHandoffView()
        view.isPagePending = isPagePending
        handoff.stage = view
        return view
    }

    func updateNSView(_ view: ReaderHandoffView, context _: Context) {
        view.isPagePending = isPagePending
        handoff.stage = view
    }
}

final class ReaderHandoffView: NSView {
    var isPagePending = false
    private(set) var isHolding = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        layer?.contentsGravity = .topLeft
        layer?.masksToBounds = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Pictures everything beneath this view in the window.
    func hold() -> Bool {
        guard let window, window.isVisible, let content = window.contentView else { return false }
        let area = convert(bounds, to: content)
        guard area.width >= 1, area.height >= 1,
              let bitmap = content.bitmapImageRepForCachingDisplay(in: area) else { return false }
        content.cacheDisplay(in: area, to: bitmap)
        guard let image = bitmap.cgImage else { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contentsScale = CGFloat(image.width) / area.width
        layer?.contents = image
        CATransaction.commit()
        isHolding = true
        return true
    }

    func release() {
        guard isHolding else { return }
        isHolding = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.contents = nil
        CATransaction.commit()
    }

    /// A picture at the old size would no longer line up.
    override func setFrameSize(_ size: NSSize) {
        if size != frame.size { release() }
        super.setFrameSize(size)
    }

    /// A click on the picture must not land on something unseen in the next note.
    override func hitTest(_ point: NSPoint) -> NSView? {
        isHolding ? super.hitTest(point) : nil
    }
}
