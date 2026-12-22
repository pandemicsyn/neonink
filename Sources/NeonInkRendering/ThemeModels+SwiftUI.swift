#if canImport(SwiftUI)
    import NeonInkCore
    import SwiftUI

    public extension HexColor {
        var swiftUIColor: Color {
            Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
        }
    }

    public extension ThemePaletteColors {
        func rowBackground(selected: Bool, hovered: Bool) -> Color {
            selection.swiftUIColor.opacity(selected ? 1 : (hovered ? Self.rowHoverOpacity : 0))
        }
    }
#endif
