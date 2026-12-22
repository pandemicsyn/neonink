#if canImport(AppKit)
    import AppKit
    import NeonInkCore

    public extension HexColor {
        init(nsColor: NSColor) {
            if let srgb = nsColor.usingColorSpace(.sRGB) ?? nsColor.usingColorSpace(.deviceRGB) {
                var r: CGFloat = 0
                var g: CGFloat = 0
                var b: CGFloat = 0
                var a: CGFloat = 1
                srgb.getRed(&r, green: &g, blue: &b, alpha: &a)
                self.init(red: Double(r), green: Double(g), blue: Double(b), alpha: Double(a))
            } else {
                self.init(red: 0, green: 0, blue: 0, alpha: 1)
            }
        }

        var nsColor: NSColor {
            NSColor(
                srgbRed: CGFloat(red),
                green: CGFloat(green),
                blue: CGFloat(blue),
                alpha: CGFloat(alpha)
            )
        }
    }

    public extension ReadingTypeface {
        func nsFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
            switch self {
            case .systemSans:
                return NSFont.systemFont(ofSize: size, weight: weight)

            case .newYorkSerif:
                let base = NSFont.systemFont(ofSize: size, weight: weight)
                if let serifDescriptor = base.fontDescriptor.withDesign(.serif),
                   let font = NSFont(descriptor: serifDescriptor, size: size) {
                    return font
                }
                return NSFont(name: "Georgia", size: size) ?? base

            case .classicSerif:
                let wantsBold = weight.rawValue >= NSFont.Weight.semibold.rawValue
                let candidates = wantsBold
                    ? ["IowanOldStyle-Bold", "Georgia-Bold", "TimesNewRomanPS-BoldMT"]
                    : ["IowanOldStyle-Roman", "Georgia", "TimesNewRomanPSMT"]
                for fontName in candidates {
                    if let font = NSFont(name: fontName, size: size) {
                        return font
                    }
                }
                let fallback = NSFont.systemFont(ofSize: size, weight: weight)
                if let serifDescriptor = fallback.fontDescriptor.withDesign(.serif),
                   let font = NSFont(descriptor: serifDescriptor, size: size) {
                    return font
                }
                return fallback

            case .monospaced:
                return NSFont.monospacedSystemFont(ofSize: size, weight: weight)
            }
        }
    }

    public extension ReadingTypographySettings {
        var proseWidth: CGFloat {
            guard measure == .comfortable else { return CGFloat(columnWidth) }
            // Measure running text with the actual font, rather than assuming one em per character.
            let sample = "The last light left the valley as we packed the camera and walked home."
            let font = typeface.nsFont(size: CGFloat(fontSize))
            return ceil((sample as NSString).size(withAttributes: [.font: font]).width * 70 / CGFloat(sample.count))
        }

        var layoutWidth: CGFloat {
            measure == .custom ? CGFloat(columnWidth) : ceil(proseWidth * 1.16)
        }
    }
#endif
