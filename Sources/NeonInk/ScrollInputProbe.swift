#if DEBUG
    import AppKit
    import QuartzCore

    final class DiagnosticScrollView: NSScrollView {
        private let probe = ScrollInputProbe()

        override func scrollWheel(with event: NSEvent) {
            probe.record(event, in: self)
            super.scrollWheel(with: event)
        }
    }

    /// Opt-in diagnostic for the separately packaged demo. Records no document
    /// content, paths, absolute pointer positions or other applications' events.
    @MainActor
    final class ScrollInputProbe: NSObject {
        private weak var clip: NSClipView?
        private var link: CADisplayLink?
        private var precise = false
        private var linePoints: CGFloat = 0
        private var finish: Task<Void, Never>?
        private var mode = ""
        private var hz = 0
        private var lastY: CGFloat = 0
        private var lastEvent = 0.0
        private var lastFrame = 0.0
        private var start = 0.0
        private var momentum = false
        private var pending: Double?
        private var samples: [[Double]] = []

        func record(_ event: NSEvent, in scroll: NSScrollView) {
            guard let window = scroll.window, let text = scroll.documentView as? NSTextView else { return }
            let name: String
            if let editor = text as? MarkdownSourceTextView {
                name = editor.livePreview == nil ? "source" : "live"
            } else if text is NeonInkTextView {
                name = "read"
            } else { return }
            let now = ProcessInfo.processInfo.systemUptime
            if clip !== scroll.contentView || mode != name || precise != event.hasPreciseScrollingDeltas || event.phase.contains(.began) && lastEvent > 0 && now - lastEvent > 0.1 {
                flush()
            }
            if link == nil {
                mode = name
                precise = event.hasPreciseScrollingDeltas
                linePoints = scroll.verticalLineScroll
                clip = scroll.contentView
                lastY = scroll.contentView.bounds.minY
                start = now
                hz = window.screen?.maximumFramesPerSecond ?? 0
                NotificationCenter.default.addObserver(self, selector: #selector(moved), name: NSView.boundsDidChangeNotification, object: clip)
                link = scroll.displayLink(target: self, selector: #selector(frame))
                link?.add(to: .main, forMode: .common)
            }
            lastEvent = now
            momentum = !event.momentumPhase.isEmpty
            if pending == nil, event.scrollingDeltaY != 0 { pending = event.timestamp }
            // elapsed ms, phase, sample kind (input, movement, frame), input units or points, ms
            samples.append([(now - start) * 1000, momentum ? 1 : 0, 0, -event.scrollingDeltaY, (now - event.timestamp) * 1000])
            if finish == nil {
                finish = Task { [weak self] in
                    while let self {
                        do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                        if ProcessInfo.processInfo.systemUptime - lastEvent > 0.3 || samples.count > 12000 {
                            flush()
                            return
                        }
                    }
                }
            }
        }

        @objc private func moved() {
            guard let y = clip?.bounds.minY, y != lastY else { return }
            let now = ProcessInfo.processInfo.systemUptime
            samples.append([(now - start) * 1000, momentum ? 1 : 0, 1, y - lastY, pending.map { (now - $0) * 1000 } ?? -1])
            lastY = y
            pending = nil
        }

        @objc private func frame() {
            let now = ProcessInfo.processInfo.systemUptime
            if lastFrame > 0, now - lastEvent < 0.04 {
                samples.append([(now - start) * 1000, momentum ? 1 : 0, 2, 0, (now - lastFrame) * 1000])
            }
            lastFrame = now
        }

        private func flush() {
            guard let link else { return }
            link.invalidate()
            self.link = nil
            NotificationCenter.default.removeObserver(self, name: NSView.boundsDidChangeNotification, object: clip)
            finish?.cancel()
            finish = nil
            let report: [String: Any] = ["mode": mode, "hz": hz, "precise": precise, "linePoints": linePoints, "samples": samples]
            if let data = try? JSONSerialization.data(withJSONObject: report, options: .sortedKeys) {
                FileHandle.standardOutput.write(Data("[ScrollInput] ".utf8) + data + Data([10]))
            }
            samples.removeAll(keepingCapacity: true)
            pending = nil
            lastFrame = 0
            lastEvent = 0
            clip = nil
        }
    }
#endif

@MainActor
func makeNoteScrollView() -> NSScrollView {
    #if DEBUG
        if AgentHelper.isDemo, ProcessInfo.processInfo.arguments.contains("--scroll-probe") {
            return DiagnosticScrollView()
        }
    #endif
    return NSScrollView()
}
