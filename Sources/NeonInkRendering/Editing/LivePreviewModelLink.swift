import AppKit
import NeonInkCore

/// A Markdown link that Neon Ink can open in the 3D viewer.
package struct LivePreviewModelLink: Equatable {
    package let href: String
    package let name: String
    /// The whole Markdown link in the editor's source.
    package let range: NSRange

    /// Resolve only the spelling. Drawing a link must never touch the file,
    /// which could be missing or start an iCloud download.
    static func name(of href: String, from document: String) -> String? {
        guard STLMeshLoader.isLocalSTLReference(href),
              let path = try? STLMeshLoader.resolveRelativePath(reference: href, relativeToDocumentPath: document) else { return nil }
        return LibraryFileSystem.pathComponents(path).last
    }
}

/// Replaces the hidden opening bracket, so every other source offset stays put.
final class ModelLinkIcon: NSTextAttachment {
    static let help = "⌘-click to preview the model"

    init(font: NSFont, color: NSColor) {
        super.init(data: nil, ofType: nil)
        let configuration = NSImage.SymbolConfiguration(pointSize: font.pointSize * 0.82, weight: .regular)
            .applying(.init(paletteColors: [color]))
        guard let cube = NSImage(systemSymbolName: "cube", accessibilityDescription: "3D model")?.withSymbolConfiguration(configuration) else { return }
        let gap = ceil(font.pointSize * 0.28)
        let size = NSSize(width: ceil(cube.size.width) + gap, height: ceil(cube.size.height))
        let padded = NSImage(size: size, flipped: false) { _ in
            cube.draw(in: NSRect(origin: .zero, size: cube.size))
            return true
        }
        padded.accessibilityDescription = "3D model"
        image = padded
        // Center on the capitals and stay inside the line's normal height.
        bounds = NSRect(x: 0, y: ((font.capHeight - size.height) / 2).rounded(), width: size.width, height: size.height)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
}
