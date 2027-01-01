import AppKit
import NeonInkRendering

extension NeonInkTextView {
    func removeVideos() {
        for view in videoViews.values {
            view.player?.pause()
            view.removeFromSuperview()
        }
        videoViews.removeAll()
    }

    func updateVideos() {
        guard hasVideoCandidates, let layoutManager, let textContainer, let textStorage, !visibleRect.isEmpty else {
            removeVideos()
            return
        }
        let origin = textContainerOrigin
        let viewport = visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphs = layoutManager.glyphRange(forBoundingRect: viewport, in: textContainer)
        let range = layoutManager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        var visible = Set<UUID>()
        textStorage.enumerateAttribute(.attachment, in: range) { value, span, _ in
            guard let attachment = value as? ReaderWikiAttachment, let video = attachment.video else { return }
            let glyph = layoutManager.glyphIndexForCharacter(at: span.location)
            let line = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let point = layoutManager.location(forGlyphAt: glyph)
            let size = layoutManager.attachmentSize(forGlyphAt: glyph)
            let rect = NSRect(x: origin.x + line.minX + point.x, y: origin.y + line.minY + point.y - size.height, width: size.width, height: size.height)
            guard rect.intersects(self.visibleRect) else { return }
            let key = video.id
            visible.insert(key)
            if let view = self.videoViews[key] {
                view.frame = rect
            } else {
                let view = ReaderVideoView(video: video, frame: rect)
                self.videoViews[key] = view
                self.addSubview(view)
            }
        }
        for (key, view) in videoViews where !visible.contains(key) {
            view.player?.pause()
            view.removeFromSuperview()
            videoViews[key] = nil
        }
    }
}

extension MarkdownSourceTextView {
    /// Live uses TextKit 2 paragraph replacements. Only the inactive line has
    /// an attachment, so moving the caret into it restores the editable source.
    func updateVideos() {
        var previous = videoViews
        videoViews.removeAll(keepingCapacity: true)
        defer {
            for view in previous.values {
                view.player?.pause()
                view.removeFromSuperview()
            }
        }
        guard window != nil, livePreview?.hasVideos == true, let layout = textLayoutManager, let content = textContentStorage else { return }
        let origin = textContainerOrigin
        let viewport = visibleRect.offsetBy(dx: -origin.x, dy: -origin.y)
        let start = layout.textLayoutFragment(for: NSPoint(x: 0, y: max(0, viewport.minY)))?.rangeInElement.location
        layout.enumerateTextLayoutFragments(from: start, options: .ensuresLayout) { fragment in
            let frame = fragment.layoutFragmentFrame
            guard frame.minY < viewport.maxY else { return false }
            guard frame.maxY > viewport.minY, let paragraph = fragment.textElement as? NSTextParagraph,
                  paragraph.attributedString.length > 0,
                  let attachment = paragraph.attributedString.attribute(.attachment, at: 0, effectiveRange: nil) as? MediaAttachment,
                  let video = attachment.video else { return true }
            let offset = content.offset(from: content.documentRange.location, to: fragment.rangeInElement.location)
            let rect = attachment.fittedBounds(frame).offsetBy(dx: origin.x + frame.minX, dy: origin.y + frame.minY)
            if let view = previous[offset], view.videoID == video.id {
                self.videoViews[offset] = previous.removeValue(forKey: offset)
                if view.frame != rect { view.frame = rect }
            } else {
                let view = ReaderVideoView(video: video, frame: rect)
                self.videoViews[offset] = view
                self.addSubview(view)
            }
            return true
        }
    }
}
