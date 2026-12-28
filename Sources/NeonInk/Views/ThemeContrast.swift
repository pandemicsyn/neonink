import NeonInkCore

extension ResolvedThemeSnapshot {
    var isDarkSurface: Bool {
        theme.appearance == .dark || colors.readerBackground.relativeLuminance < 0.35
    }
}

extension ThemePaletteColors {
    func readerAccentInk(opacity: Double = 1) -> HexColor {
        accent.rendered(over: readerSurface, opacity: opacity).contrastingText
    }
}

extension HexColor {
    /// Choose the stronger contrast on this fill, including mid-tone custom accents.
    var contrastingText: HexColor {
        let offset = relativeLuminance + 0.05
        let component = offset / 0.05 >= 1.05 / offset ? 0.0 : 1.0
        return HexColor(red: component, green: component, blue: component)
    }

    var warningText: HexColor {
        let tint = relativeLuminance < 0.35
            ? HexColor(red: 0.96, green: 0.72, blue: 0.28)
            : HexColor(red: 0.53, green: 0.25, blue: 0.02)
        return contrastRatio(with: tint) >= 4.5 ? tint : contrastingText
    }
}
