import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum MermaidRenderPriority: Int, Comparable, Sendable {
    case background = 0, prefetch = 1, visible = 2
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct MermaidThemeStyle: Equatable, Hashable, Sendable {
    public let appearance: ThemeAppearance
    public let colors: ThemePaletteColors
    public static let lightDefault = MermaidThemeStyle(snapshot: AppearancePreferences.default.snapshot(for: .light))
    public static let darkDefault = MermaidThemeStyle(snapshot: AppearancePreferences.default.snapshot(for: .dark))

    public init(appearance: ThemeAppearance, colors: ThemePaletteColors) {
        self.appearance = appearance
        self.colors = colors
    }

    public init(snapshot: ResolvedThemeSnapshot) {
        self.init(appearance: snapshot.theme.appearance, colors: snapshot.colors)
    }

    public var cacheFingerprint: String {
        MermaidCacheKey.sha256Hex(parts: [
            appearance.rawValue, colors.readerBackground.hex, colors.codeBackground.hex,
            colors.text.hex, colors.mutedText.hex, colors.border.hex, colors.accent.hex
        ])
    }

    public var isReadable: Bool {
        let p = resolvedPalette()
        return p.nodeInk.contrastRatio(with: colors.codeBackground) >= 4.5
            && p.bgInk.contrastRatio(with: colors.readerBackground) >= 4.5
            && p.line.contrastRatio(with: colors.readerBackground) >= 3.0
    }

    package func themeVariables() -> [String: String] {
        let p = resolvedPalette()
        func hex(_ color: HexColor) -> String { String(color.hex.prefix(7)) }
        let bg = hex(colors.readerBackground)
        let surf = hex(colors.codeBackground)
        let stroke = hex(colors.border.contrastRatio(with: colors.readerBackground) >= 1.8 ? colors.border : p.line)
        return [
            "background": bg, "primaryColor": surf, "primaryTextColor": hex(p.nodeInk),
            "primaryBorderColor": stroke, "secondaryColor": surf, "lineColor": hex(p.line),
            "textColor": hex(p.bgInk), "edgeLabelBackground": bg,
            "noteBkgColor": surf, "noteBorderColor": hex(colors.accent)
        ]
    }

    private func resolvedPalette() -> (nodeInk: HexColor, bgInk: HexColor, line: HexColor) {
        let dark = HexColor(red: 0.08, green: 0.08, blue: 0.10)
        let light = HexColor(red: 0.96, green: 0.96, blue: 0.98)
        let ink: (HexColor) -> HexColor = { bg in
            if colors.text.contrastRatio(with: bg) >= 4.5 { return colors.text }
            let tinted = dark.contrastRatio(with: bg) >= light.contrastRatio(with: bg) ? dark : light
            if tinted.contrastRatio(with: bg) >= 4.5 { return tinted }
            let black = HexColor(red: 0, green: 0, blue: 0)
            let white = HexColor(red: 1, green: 1, blue: 1)
            return black.contrastRatio(with: bg) >= white.contrastRatio(with: bg) ? black : white
        }
        let bgInk = ink(colors.readerBackground)
        let line = colors.mutedText.contrastRatio(with: colors.readerBackground) >= 3.0 ? colors.mutedText
            : (colors.border.contrastRatio(with: colors.readerBackground) >= 3.0 ? colors.border : bgInk)
        return (ink(colors.codeBackground), bgInk, line)
    }
}

public struct MermaidCacheKey: Codable, Equatable, Hashable, Sendable {
    public let digest: String

    public init(source: String, rendererVersion: String, theme: MermaidThemeStyle, scale: CGFloat, width: CGFloat) {
        let srcHash = DocumentRevisionHasher.sha256Hex(data: Data(source.utf8))
        self.digest = Self.sha256Hex(parts: [
            "mermaid-cache-v1", srcHash, rendererVersion, theme.cacheFingerprint,
            String(Double(scale).bitPattern),
            String(Double(width).bitPattern)
        ])
    }

    static func sha256Hex(parts: [String]) -> String {
        var h = SHA256()
        for p in parts {
            let d = Data(p.utf8)
            var n = UInt64(d.count).bigEndian
            withUnsafeBytes(of: &n) { h.update(bufferPointer: $0) }
            h.update(data: d)
        }
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public struct MermaidSnapshotRequest: Equatable, Sendable {
    public let source: String
    public let theme: MermaidThemeStyle
    public let targetWidth: CGFloat
    public let scale: CGFloat
    public let priority: MermaidRenderPriority
    public let scopeID: UUID?
    public let generation: UInt64

    public init(source: String, theme: MermaidThemeStyle, targetWidth: CGFloat, scale: CGFloat = 2.0, priority: MermaidRenderPriority = .visible, scopeID: UUID? = nil, generation: UInt64 = 0) {
        self.source = source
        self.theme = theme
        self.targetWidth = targetWidth
        self.scale = scale
        self.priority = priority
        self.scopeID = scopeID
        self.generation = generation
    }
}

public struct MermaidSnapshot: Sendable {
    public let cgImage: CGImage
    public let pngData: Data
    public let intrinsicSize: CGSize
    public let scale: CGFloat

    public init?(pngData: Data, intrinsicSize: CGSize, scale: CGFloat) {
        let limit = MermaidSnapshotConfiguration.maxPixelDimension
        guard !pngData.isEmpty, pngData.count <= MermaidSnapshotConfiguration.maxSingleImageBytes,
              Self.isValid(intrinsicSize, scale: scale),
              let src = CGImageSourceCreateWithData(pngData as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(src) as String? == UTType.png.identifier,
              CGImageSourceGetCount(src) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...limit).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...limit).contains(height),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
              cg.width == width, cg.height == height else { return nil }
        self.cgImage = cg; self.pngData = pngData; self.intrinsicSize = intrinsicSize; self.scale = scale
    }

    public init?(cgImage: CGImage, intrinsicSize: CGSize, scale: CGFloat) {
        let out = NSMutableData()
        let limit = MermaidSnapshotConfiguration.maxPixelDimension
        guard Self.isValid(intrinsicSize, scale: scale), (1...limit).contains(cgImage.width), (1...limit).contains(cgImage.height),
              let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, cgImage, nil)
        guard CGImageDestinationFinalize(dst), out.length > 0 else { return nil }
        self.cgImage = cgImage; self.pngData = out as Data; self.intrinsicSize = intrinsicSize; self.scale = scale
    }

    private static func isValid(_ size: CGSize, scale: CGFloat) -> Bool {
        let limit = CGFloat(MermaidSnapshotConfiguration.maxPixelDimension)
        return (1...limit).contains(size.width) && (1...limit).contains(size.height) && (1...3).contains(scale)
    }

    package var memoryBytes: Int { cgImage.bytesPerRow * cgImage.height + pngData.count }
}

public enum MermaidFailureReason: Error, Equatable, Sendable {
    case emptySource, invalidDimensions, resourcesUnavailable, timedOut
    case sourceTooLarge(actualBytes: Int, maxBytes: Int)
    case isolationUnavailable(String)
    case renderFailed(String)
}

public enum MermaidSnapshotOutcome: Sendable {
    case snapshot(MermaidSnapshot, fromCache: Bool)
    case fallbackToSource(source: String, reason: MermaidFailureReason)
    case cancelled, stale
}

public protocol MermaidSnapshotRendering: Sendable {
    var rendererVersion: String { get }
    func render(source: String, theme: MermaidThemeStyle, targetWidth: CGFloat, scale: CGFloat) async -> Result<MermaidSnapshot, MermaidFailureReason>
    func invalidate() async
}

public extension MermaidSnapshotRendering { func invalidate() async {} }

public struct MermaidSnapshotConfiguration: Equatable, Sendable {
    public var maxSourceBytes: Int
    public var maxMemoryEntries: Int
    public var maxDiskEntries: Int
    public var maxDiskBytes: Int
    public var renderTimeout: Duration

    public static let `default` = MermaidSnapshotConfiguration()
    public static let maxPixelDimension = 4_096
    public static let maxMemoryBytes = 48 * 1024 * 1024
    public static let maxSingleImageBytes = 8 * 1024 * 1024

    public init(maxSourceBytes: Int = 128 * 1024, maxMemoryEntries: Int = 64, maxDiskEntries: Int = 256, maxDiskBytes: Int = 64 * 1024 * 1024, renderTimeout: Duration = .seconds(12)) {
        self.maxSourceBytes = max(1, maxSourceBytes)
        self.maxMemoryEntries = max(0, maxMemoryEntries)
        self.maxDiskEntries = max(0, maxDiskEntries)
        self.maxDiskBytes = max(0, maxDiskBytes)
        self.renderTimeout = renderTimeout
    }

    public static func defaultCacheDirectoryURL() -> URL {
        (FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true))
            .appendingPathComponent("NeonInk/Caches/Mermaid", isDirectory: true).standardizedFileURL
    }
}
