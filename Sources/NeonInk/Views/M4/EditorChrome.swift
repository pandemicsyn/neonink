import Foundation
import NeonInkCore
import SwiftUI

// MARK: - Theme Surface Helper

extension ResolvedThemeSnapshot {
    /// True when the active editor surface is visually dark (either by theme appearance
    /// or low reader-background relative luminance).
    var isDarkSurface: Bool {
        theme.appearance == .dark || colors.readerBackground.relativeLuminance < 0.35
    }
}

// MARK: - Fast Exact UTF-8 String Comparison

enum EditorTextComparison {
    /// O(1) fast check returning `true` when both strings share the same contiguous UTF-8 buffer
    /// (or are byte-identical inline small strings). A `false` result does not prove inequality.
    static func isFastSameString(_ lhs: String, _ rhs: String) -> Bool {
        let sameContiguous = lhs.utf8.withContiguousStorageIfAvailable { lhsBuf in
            rhs.utf8.withContiguousStorageIfAvailable { rhsBuf in
                lhsBuf.baseAddress == rhsBuf.baseAddress && lhsBuf.count == rhsBuf.count
            }
        }
        if sameContiguous == true {
            return true
        }
        let lhsCount = lhs.utf8.count
        if lhsCount <= 15 && lhsCount == rhs.utf8.count {
            return SourceTextCodec.utf8BytesEqual(lhs, rhs)
        }
        return false
    }

    /// Exact UTF-8 byte equality with O(1) buffer-identity and byte-length fast paths.
    /// Preserves canonical-equivalent NFC/NFD distinctions.
    static func isExactUTF8Equal(_ lhs: String, _ rhs: String) -> Bool {
        if isFastSameString(lhs, rhs) {
            return true
        }
        guard lhs.utf8.count == rhs.utf8.count else {
            return false
        }
        return SourceTextCodec.utf8BytesEqual(lhs, rhs)
    }
}

// MARK: - Shared Editor Button & Surface Chrome

/// Shared compact rounded-rect button chrome used across `EditorPane` and `EditorConflictView`.
struct EditorChromeButtonStyle: ButtonStyle {
    enum Variant {
        case neutral(colors: ThemePaletteColors, fillOpacity: Double)
        case tinted(tint: Color, fillOpacity: Double)
    }

    let variant: Variant
    let cornerRadius: CGFloat

    @Environment(\.isEnabled) private var isEnabled

    static func neutral(
        colors: ThemePaletteColors,
        fillOpacity: Double = 1.0,
        cornerRadius: CGFloat = 5
    ) -> EditorChromeButtonStyle {
        EditorChromeButtonStyle(
            variant: .neutral(colors: colors, fillOpacity: fillOpacity),
            cornerRadius: cornerRadius
        )
    }

    static func tinted(
        tint: Color,
        fillOpacity: Double = 0.14,
        cornerRadius: CGFloat = 5
    ) -> EditorChromeButtonStyle {
        EditorChromeButtonStyle(
            variant: .tinted(tint: tint, fillOpacity: fillOpacity),
            cornerRadius: cornerRadius
        )
    }

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let pressOpacity = configuration.isPressed ? 0.78 : 1.0

        switch variant {
        case .neutral(let colors, let fillOpacity):
            configuration.label
                .foregroundStyle(
                    isEnabled
                        ? colors.text.swiftUIColor
                        : colors.mutedText.swiftUIColor.opacity(0.45)
                )
                .background {
                    shape.fill(colors.readerBackground.swiftUIColor.opacity(fillOpacity))
                }
                .overlay {
                    shape.stroke(colors.border.swiftUIColor, lineWidth: 1)
                }
                .contentShape(shape)
                .opacity(pressOpacity)

        case .tinted(let tint, let fillOpacity):
            configuration.label
                .foregroundStyle(tint.opacity(isEnabled ? 1.0 : 0.45))
                .background {
                    shape.fill(tint.opacity(isEnabled ? fillOpacity : fillOpacity * 0.6))
                }
                .contentShape(shape)
                .opacity(pressOpacity)
        }
    }
}

extension View {
    /// Applies consistent rounded-rect background fill and optional 1pt border stroke
    /// for editor menu labels, key hints, and status badges.
    func editorChromeSurface(
        fill: Color,
        border: Color? = nil,
        cornerRadius: CGFloat = 5
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        return background {
            shape.fill(fill)
        }
        .overlay {
            if let border {
                shape.stroke(border, lineWidth: 1)
            }
        }
    }
}
