import AppKit
import NeonInkCore

@MainActor
public extension MermaidSnapshot {
    func makeNSImage() -> NSImage { NSImage(cgImage: cgImage, size: intrinsicSize) }
}
