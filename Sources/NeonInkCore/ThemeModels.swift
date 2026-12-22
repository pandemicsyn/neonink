import AppKit
import Foundation
import SwiftUI

// MARK: - HexColor

public struct HexColor: Codable, Hashable, Equatable, Sendable {
    public let hex: String
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double

    public init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else {
            return nil
        }

        let digits = String(trimmed.dropFirst())
        guard digits.count == 3 || digits.count == 6 || digits.count == 8 else {
            return nil
        }

        for scalar in digits.unicodeScalars {
            let value = scalar.value
            let isDigit = value >= 48 && value <= 57      // 0-9
            let isUpper = value >= 65 && value <= 70      // A-F
            let isLower = value >= 97 && value <= 102     // a-f
            guard isDigit || isUpper || isLower else {
                return nil
            }
        }

        let expanded: String
        if digits.count == 3 {
            expanded = digits.map { "\($0)\($0)" }.joined()
        } else {
            expanded = digits
        }

        guard let parsed = UInt64(expanded, radix: 16) else {
            return nil
        }

        let rByte: UInt64
        let gByte: UInt64
        let bByte: UInt64
        let aByte: UInt64

        if expanded.count == 6 {
            rByte = (parsed >> 16) & 0xFF
            gByte = (parsed >> 8) & 0xFF
            bByte = parsed & 0xFF
            aByte = 0xFF
        } else {
            rByte = (parsed >> 24) & 0xFF
            gByte = (parsed >> 16) & 0xFF
            bByte = (parsed >> 8) & 0xFF
            aByte = parsed & 0xFF
        }

        self.red = Double(rByte) / 255.0
        self.green = Double(gByte) / 255.0
        self.blue = Double(bByte) / 255.0
        self.alpha = Double(aByte) / 255.0
        if aByte == 0xFF {
            self.hex = String(format: "#%02X%02X%02X", rByte, gByte, bByte)
        } else {
            self.hex = String(format: "#%02X%02X%02X%02X", rByte, gByte, bByte, aByte)
        }
    }

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        let clampedR = Self.clampUnit(red)
        let clampedG = Self.clampUnit(green)
        let clampedB = Self.clampUnit(blue)
        let clampedA = Self.clampUnit(alpha)

        let rByte = Int((clampedR * 255.0).rounded())
        let gByte = Int((clampedG * 255.0).rounded())
        let bByte = Int((clampedB * 255.0).rounded())
        let aByte = Int((clampedA * 255.0).rounded())

        self.red = clampedR
        self.green = clampedG
        self.blue = clampedB
        self.alpha = clampedA
        if aByte == 255 {
            self.hex = String(format: "#%02X%02X%02X", rByte, gByte, bByte)
        } else {
            self.hex = String(format: "#%02X%02X%02X%02X", rByte, gByte, bByte, aByte)
        }
    }

    public init(nsColor: NSColor) {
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

    public var nsColor: NSColor {
        NSColor(
            srgbRed: CGFloat(red),
            green: CGFloat(green),
            blue: CGFloat(blue),
            alpha: CGFloat(alpha)
        )
    }

    public var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    public var relativeLuminance: Double {
        let r = Self.linearize(red)
        let g = Self.linearize(green)
        let b = Self.linearize(blue)
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
    }

    /// Composite in sRGB before measuring translucent row fills and text.
    fileprivate func rendered(over background: HexColor, opacity: Double = 1) -> HexColor {
        let coverage = alpha * opacity
        return HexColor(
            red: red * coverage + background.red * (1 - coverage),
            green: green * coverage + background.green * (1 - coverage),
            blue: blue * coverage + background.blue * (1 - coverage)
        )
    }

    public func contrastRatio(with other: HexColor) -> Double {
        let l1 = max(relativeLuminance, other.relativeLuminance)
        let l2 = min(relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let parsed = HexColor(raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid hex color string: \(raw)"
            )
        }
        self = parsed
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(hex)
    }

    public static func == (lhs: HexColor, rhs: HexColor) -> Bool {
        lhs.hex == rhs.hex
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(hex)
    }

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return min(max(value, 0.0), 1.0)
    }

    private static func linearize(_ channel: Double) -> Double {
        if channel <= 0.04045 {
            return channel / 12.92
        }
        return pow((channel + 0.055) / 1.055, 2.4)
    }
}

// MARK: - Appearance & Grouping Enums

public enum ThemeAppearance: String, Codable, CaseIterable, Sendable {
    case light
    case dark

    public var displayName: String {
        switch self {
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
}

public enum AppearanceMode: String, Codable, CaseIterable, Sendable {
    case system
    case light
    case dark

    public var displayName: String {
        switch self {
        case .system: return "System"
        case .light: return "Light"
        case .dark: return "Dark"
        }
    }
}

public enum ThemeGroup: String, Codable, Sendable {
    case defaultTheme = "default"
    case builtIn
    case custom
}

// MARK: - ThemeColorRole

public enum ThemeColorRole: String, Codable, CaseIterable, Identifiable, CodingKeyRepresentable, Sendable {
    // Standard roles (18)
    case windowBackground
    case sidebarBackground
    case listBackground
    case readerBackground
    case text
    case mutedText
    case border
    case selection
    case accent
    case link
    case codeBackground
    case codeText
    case inlineCodeBackground
    case inlineCodeText
    case tableHeaderBackground
    case tableBorder
    case blockquoteBar
    case blockquoteText

    // Extended roles (12)
    case heading1
    case heading2
    case heading3
    case listMarker
    case syntaxKeyword
    case syntaxString
    case syntaxType
    case syntaxCall
    case syntaxNumber
    case syntaxComment
    case syntaxProperty
    case syntaxPreprocessing

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .windowBackground: return "Window Background"
        case .sidebarBackground: return "Sidebar Background"
        case .listBackground: return "Document List Background"
        case .readerBackground: return "Reader Background"
        case .text: return "Body Text"
        case .mutedText: return "Muted Text"
        case .border: return "Border"
        case .selection: return "Selection"
        case .accent: return "Accent"
        case .link: return "Link"
        case .codeBackground: return "Code Background"
        case .codeText: return "Code Text"
        case .inlineCodeBackground: return "Inline Code Background"
        case .inlineCodeText: return "Inline Code Text"
        case .tableHeaderBackground: return "Table Header Background"
        case .tableBorder: return "Table Border"
        case .blockquoteBar: return "Blockquote Bar"
        case .blockquoteText: return "Blockquote Text"
        case .heading1: return "Heading 1"
        case .heading2: return "Heading 2"
        case .heading3: return "Heading 3"
        case .listMarker: return "List Marker"
        case .syntaxKeyword: return "Syntax Keyword"
        case .syntaxString: return "Syntax String"
        case .syntaxType: return "Syntax Type"
        case .syntaxCall: return "Syntax Function Call"
        case .syntaxNumber: return "Syntax Number"
        case .syntaxComment: return "Syntax Comment"
        case .syntaxProperty: return "Syntax Property"
        case .syntaxPreprocessing: return "Syntax Preprocessor"
        }
    }

    public var isExtended: Bool {
        switch self {
        case .windowBackground,
             .sidebarBackground,
             .listBackground,
             .readerBackground,
             .text,
             .mutedText,
             .border,
             .selection,
             .accent,
             .link,
             .codeBackground,
             .codeText,
             .inlineCodeBackground,
             .inlineCodeText,
             .tableHeaderBackground,
             .tableBorder,
             .blockquoteBar,
             .blockquoteText:
            return false
        case .heading1,
             .heading2,
             .heading3,
             .listMarker,
             .syntaxKeyword,
             .syntaxString,
             .syntaxType,
             .syntaxCall,
             .syntaxNumber,
             .syntaxComment,
             .syntaxProperty,
             .syntaxPreprocessing:
            return true
        }
    }

    public static var standardRoles: [ThemeColorRole] {
        allCases.filter { !$0.isExtended }
    }

    public static var extendedRoles: [ThemeColorRole] {
        allCases.filter { $0.isExtended }
    }
}

// MARK: - Contrast Reporting

public struct ContrastIssue: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let ratio: Double
    public let minimumRecommended: Double

    public init(id: String, label: String, ratio: Double, minimumRecommended: Double) {
        self.id = id
        self.label = label
        self.ratio = ratio
        self.minimumRecommended = minimumRecommended
    }
}

public struct ThemeContrastReport: Equatable, Sendable {
    public let textContrast: Double
    public let linkContrast: Double
    public let codeContrast: Double
    public let mutedContrast: Double
    public let listContrast: Double
    public let hoverContrast: Double
    public let selectionContrast: Double
    public let issues: [ContrastIssue]

    public var hasWarnings: Bool { !issues.isEmpty }

    public init(
        textContrast: Double,
        linkContrast: Double,
        codeContrast: Double,
        mutedContrast: Double,
        listContrast: Double,
        hoverContrast: Double,
        selectionContrast: Double,
        issues: [ContrastIssue]
    ) {
        self.textContrast = textContrast
        self.linkContrast = linkContrast
        self.codeContrast = codeContrast
        self.mutedContrast = mutedContrast
        self.listContrast = listContrast
        self.hoverContrast = hoverContrast
        self.selectionContrast = selectionContrast
        self.issues = issues
    }
}

// MARK: - ThemePaletteColors

public struct ThemePaletteColors: Codable, Equatable, Hashable, Sendable {
    public var windowBackground: HexColor
    public var sidebarBackground: HexColor
    public var listBackground: HexColor
    public var readerBackground: HexColor
    public var text: HexColor
    public var mutedText: HexColor
    public var border: HexColor
    public var selection: HexColor
    public var accent: HexColor
    public var link: HexColor
    public var codeBackground: HexColor
    public var codeText: HexColor
    public var inlineCodeBackground: HexColor
    public var inlineCodeText: HexColor
    public var tableHeaderBackground: HexColor
    public var tableBorder: HexColor
    public var blockquoteBar: HexColor
    public var blockquoteText: HexColor
    public var heading1: HexColor
    public var heading2: HexColor
    public var heading3: HexColor
    public var listMarker: HexColor
    public var syntaxKeyword: HexColor
    public var syntaxString: HexColor
    public var syntaxType: HexColor
    public var syntaxCall: HexColor
    public var syntaxNumber: HexColor
    public var syntaxComment: HexColor
    public var syntaxProperty: HexColor
    public var syntaxPreprocessing: HexColor

    public init(
        windowBackground: HexColor,
        sidebarBackground: HexColor,
        listBackground: HexColor,
        readerBackground: HexColor,
        text: HexColor,
        mutedText: HexColor,
        border: HexColor,
        selection: HexColor,
        accent: HexColor,
        link: HexColor,
        codeBackground: HexColor,
        codeText: HexColor,
        inlineCodeBackground: HexColor,
        inlineCodeText: HexColor,
        tableHeaderBackground: HexColor,
        tableBorder: HexColor,
        blockquoteBar: HexColor,
        blockquoteText: HexColor,
        heading1: HexColor,
        heading2: HexColor,
        heading3: HexColor,
        listMarker: HexColor,
        syntaxKeyword: HexColor,
        syntaxString: HexColor,
        syntaxType: HexColor,
        syntaxCall: HexColor,
        syntaxNumber: HexColor,
        syntaxComment: HexColor,
        syntaxProperty: HexColor,
        syntaxPreprocessing: HexColor
    ) {
        self.windowBackground = windowBackground
        self.sidebarBackground = sidebarBackground
        self.listBackground = listBackground
        self.readerBackground = readerBackground
        self.text = text
        self.mutedText = mutedText
        self.border = border
        self.selection = selection
        self.accent = accent
        self.link = link
        self.codeBackground = codeBackground
        self.codeText = codeText
        self.inlineCodeBackground = inlineCodeBackground
        self.inlineCodeText = inlineCodeText
        self.tableHeaderBackground = tableHeaderBackground
        self.tableBorder = tableBorder
        self.blockquoteBar = blockquoteBar
        self.blockquoteText = blockquoteText
        self.heading1 = heading1
        self.heading2 = heading2
        self.heading3 = heading3
        self.listMarker = listMarker
        self.syntaxKeyword = syntaxKeyword
        self.syntaxString = syntaxString
        self.syntaxType = syntaxType
        self.syntaxCall = syntaxCall
        self.syntaxNumber = syntaxNumber
        self.syntaxComment = syntaxComment
        self.syntaxProperty = syntaxProperty
        self.syntaxPreprocessing = syntaxPreprocessing
    }

    public subscript(role: ThemeColorRole) -> HexColor {
        get {
            switch role {
            case .windowBackground: return windowBackground
            case .sidebarBackground: return sidebarBackground
            case .listBackground: return listBackground
            case .readerBackground: return readerBackground
            case .text: return text
            case .mutedText: return mutedText
            case .border: return border
            case .selection: return selection
            case .accent: return accent
            case .link: return link
            case .codeBackground: return codeBackground
            case .codeText: return codeText
            case .inlineCodeBackground: return inlineCodeBackground
            case .inlineCodeText: return inlineCodeText
            case .tableHeaderBackground: return tableHeaderBackground
            case .tableBorder: return tableBorder
            case .blockquoteBar: return blockquoteBar
            case .blockquoteText: return blockquoteText
            case .heading1: return heading1
            case .heading2: return heading2
            case .heading3: return heading3
            case .listMarker: return listMarker
            case .syntaxKeyword: return syntaxKeyword
            case .syntaxString: return syntaxString
            case .syntaxType: return syntaxType
            case .syntaxCall: return syntaxCall
            case .syntaxNumber: return syntaxNumber
            case .syntaxComment: return syntaxComment
            case .syntaxProperty: return syntaxProperty
            case .syntaxPreprocessing: return syntaxPreprocessing
            }
        }
        set {
            switch role {
            case .windowBackground: windowBackground = newValue
            case .sidebarBackground: sidebarBackground = newValue
            case .listBackground: listBackground = newValue
            case .readerBackground: readerBackground = newValue
            case .text: text = newValue
            case .mutedText: mutedText = newValue
            case .border: border = newValue
            case .selection: selection = newValue
            case .accent: accent = newValue
            case .link: link = newValue
            case .codeBackground: codeBackground = newValue
            case .codeText: codeText = newValue
            case .inlineCodeBackground: inlineCodeBackground = newValue
            case .inlineCodeText: inlineCodeText = newValue
            case .tableHeaderBackground: tableHeaderBackground = newValue
            case .tableBorder: tableBorder = newValue
            case .blockquoteBar: blockquoteBar = newValue
            case .blockquoteText: blockquoteText = newValue
            case .heading1: heading1 = newValue
            case .heading2: heading2 = newValue
            case .heading3: heading3 = newValue
            case .listMarker: listMarker = newValue
            case .syntaxKeyword: syntaxKeyword = newValue
            case .syntaxString: syntaxString = newValue
            case .syntaxType: syntaxType = newValue
            case .syntaxCall: syntaxCall = newValue
            case .syntaxNumber: syntaxNumber = newValue
            case .syntaxComment: syntaxComment = newValue
            case .syntaxProperty: syntaxProperty = newValue
            case .syntaxPreprocessing: syntaxPreprocessing = newValue
            }
        }
    }

    public func applying(_ overrides: [ThemeColorRole: HexColor]) -> ThemePaletteColors {
        var copy = self
        for (role, color) in overrides {
            copy[role] = color
        }
        return copy
    }

    private static let rowHoverOpacity = 0.25

    public func rowBackground(selected: Bool, hovered: Bool) -> Color {
        selection.swiftUIColor.opacity(selected ? 1 : (hovered ? Self.rowHoverOpacity : 0))
    }

    public func contrastReport() -> ThemeContrastReport {
        let textContrast = text.contrastRatio(with: readerBackground)
        let linkContrast = link.contrastRatio(with: readerBackground)
        let codeContrast = codeText.contrastRatio(with: codeBackground)
        let mutedContrast = mutedText.contrastRatio(with: readerBackground)

        // Quick Open uses the window surface. The document list, Inbox and
        // search use the list surface. Selected details use primary text.
        let list = listBackground.rendered(over: windowBackground)
        func rowContrast(on surface: HexColor, selected: Bool = false) -> Double {
            let primary = text.rendered(over: surface).contrastRatio(with: surface)
            guard !selected else { return primary }
            return min(primary, mutedText.rendered(over: surface).contrastRatio(with: surface))
        }
        let listContrast = min(rowContrast(on: list), rowContrast(on: windowBackground))
        let hoverContrast = rowContrast(on: selection.rendered(over: list, opacity: Self.rowHoverOpacity))
        let selectionContrast = min(rowContrast(on: selection.rendered(over: list), selected: true),
                                    rowContrast(on: selection.rendered(over: windowBackground), selected: true))

        var issues: [ContrastIssue] = []

        if textContrast < 4.5 {
            issues.append(
                ContrastIssue(
                    id: "text",
                    label: "Body text on reader background",
                    ratio: textContrast,
                    minimumRecommended: 4.5
                )
            )
        }
        if linkContrast < 4.5 {
            issues.append(
                ContrastIssue(
                    id: "link",
                    label: "Link text on reader background",
                    ratio: linkContrast,
                    minimumRecommended: 4.5
                )
            )
        }
        if codeContrast < 4.5 {
            issues.append(
                ContrastIssue(
                    id: "code",
                    label: "Code text on code background",
                    ratio: codeContrast,
                    minimumRecommended: 4.5
                )
            )
        }
        if mutedContrast < 3.0 {
            issues.append(
                ContrastIssue(
                    id: "muted",
                    label: "Muted text on reader background",
                    ratio: mutedContrast,
                    minimumRecommended: 3.0
                )
            )
        }

        for (id, label, ratio) in [
            ("list", "List text", listContrast),
            ("hover", "Hovered row", hoverContrast),
            ("selection", "Selected row", selectionContrast)
        ] where ratio < 4.5 {
            issues.append(ContrastIssue(id: id, label: label, ratio: ratio, minimumRecommended: 4.5))
        }

        return ThemeContrastReport(
            textContrast: textContrast,
            linkContrast: linkContrast,
            codeContrast: codeContrast,
            mutedContrast: mutedContrast,
            listContrast: listContrast,
            hoverContrast: hoverContrast,
            selectionContrast: selectionContrast,
            issues: issues
        )
    }
}

// MARK: - ThemeDefinition

public struct LandscapePalette: Codable, Equatable, Hashable, Sendable {
    public var primary: HexColor
    public var secondary: HexColor
    public var peak: HexColor
    public var forest: HexColor

    public init(primary: HexColor, secondary: HexColor, peak: HexColor, forest: HexColor) {
        self.primary = primary
        self.secondary = secondary
        self.peak = peak
        self.forest = forest
    }

    public static func automatic(for colors: ThemePaletteColors) -> Self {
        let sky = colors.readerBackground
        let light = sky.relativeLuminance > 0.35
        let violet = HexColor(red: 0.51, green: 0.36, blue: 0.95)
        let teal = HexColor(red: 0.12, green: 0.88, blue: 0.78)
        let accent = colors.accent.rendered(over: violet, opacity: 0.75)
        let ink = HexColor(red: 0.04, green: 0.04, blue: 0.1)
        return Self(
            primary: accent,
            secondary: teal.rendered(over: accent, opacity: 0.8),
            peak: light ? ink.rendered(over: sky, opacity: 0.22) : accent.rendered(over: sky, opacity: 0.16),
            forest: ink.rendered(over: sky, opacity: light ? 0.53 : 0.75)
        )
    }
}

public struct ThemeDefinition: Codable, Identifiable, Equatable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var appearance: ThemeAppearance
    public var group: ThemeGroup
    public var basePaletteID: String
    public var overrides: [ThemeColorRole: HexColor]
    public var landscape: LandscapePalette?

    public var isBuiltIn: Bool { group != .custom }
    public var customColorCount: Int { overrides.count + (landscape == nil ? 0 : 4) }

    public init(
        id: String,
        name: String,
        appearance: ThemeAppearance,
        group: ThemeGroup,
        basePaletteID: String,
        overrides: [ThemeColorRole: HexColor] = [:],
        landscape: LandscapePalette? = nil
    ) {
        self.id = id
        self.name = name
        self.appearance = appearance
        self.group = group
        self.basePaletteID = basePaletteID
        self.overrides = overrides
        self.landscape = landscape
    }
}

// MARK: - Reading Typography

public enum ReadingTypeface: String, Codable, CaseIterable, Identifiable, Sendable {
    case systemSans
    case newYorkSerif
    case classicSerif
    case monospaced

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .systemSans: return "System Sans"
        case .newYorkSerif: return "New York Serif"
        case .classicSerif: return "Classic Serif"
        case .monospaced: return "Monospaced"
        }
    }

    public func nsFont(size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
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

public enum ReadingMeasure: String, Codable, Equatable, Hashable, Sendable {
    case comfortable
    case custom
}

public struct ReadingTypographySettings: Codable, Equatable, Hashable, Sendable {
    public var typeface: ReadingTypeface
    public var fontSize: Double
    public var lineSpacingMultiple: Double
    /// Remember the point setting even while Comfortable is selected.
    public var columnWidth: Double
    public var measure: ReadingMeasure

    public init(
        typeface: ReadingTypeface = .systemSans,
        fontSize: Double = 16,
        lineSpacingMultiple: Double = 1.5,
        columnWidth: Double? = nil,
        measure: ReadingMeasure? = nil
    ) {
        self.typeface = typeface
        self.fontSize = fontSize
        self.lineSpacingMultiple = lineSpacingMultiple
        self.columnWidth = columnWidth ?? 720
        self.measure = measure ?? (columnWidth == nil ? .comfortable : .custom)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        typeface = try container.decode(ReadingTypeface.self, forKey: .typeface)
        fontSize = try container.decode(Double.self, forKey: .fontSize)
        lineSpacingMultiple = try container.decode(Double.self, forKey: .lineSpacingMultiple)
        columnWidth = try container.decode(Double.self, forKey: .columnWidth)
        // Older installations only stored a point width. Leave their exact measure intact.
        measure = try container.decodeIfPresent(ReadingMeasure.self, forKey: .measure) ?? .custom
    }

    public var proseWidth: CGFloat {
        guard measure == .comfortable else { return CGFloat(columnWidth) }
        // Measure running text with the actual font, rather than assuming one em per character.
        let sample = "The last light left the valley as we packed the camera and walked home."
        let font = typeface.nsFont(size: CGFloat(fontSize))
        return ceil((sample as NSString).size(withAttributes: [.font: font]).width * 70 / CGFloat(sample.count))
    }

    public var layoutWidth: CGFloat {
        measure == .custom ? CGFloat(columnWidth) : ceil(proseWidth * 1.16)
    }

    public static let `default` = ReadingTypographySettings()
}

// MARK: - AppearancePreferences & ResolvedThemeSnapshot

public struct AppearancePreferences: Codable, Equatable, Sendable {
    public var mode: AppearanceMode
    public var selectedLightThemeID: String
    public var selectedDarkThemeID: String
    public var useExtendedLightPalette: Bool
    public var useExtendedDarkPalette: Bool
    public var customThemes: [ThemeDefinition]
    public var typography: ReadingTypographySettings

    public init(
        mode: AppearanceMode = .system,
        selectedLightThemeID: String = "paper",
        selectedDarkThemeID: String = "midnight",
        useExtendedLightPalette: Bool = true,
        useExtendedDarkPalette: Bool = true,
        customThemes: [ThemeDefinition] = [],
        typography: ReadingTypographySettings = .default
    ) {
        self.mode = mode
        self.selectedLightThemeID = selectedLightThemeID
        self.selectedDarkThemeID = selectedDarkThemeID
        self.useExtendedLightPalette = useExtendedLightPalette
        self.useExtendedDarkPalette = useExtendedDarkPalette
        self.customThemes = customThemes
        self.typography = typography
    }

    public static let `default` = AppearancePreferences()

    public func resolvedTheme(for appearance: ThemeAppearance) -> ThemeDefinition {
        let selectedID = appearance == .light ? selectedLightThemeID : selectedDarkThemeID
        let available = ThemeCatalog.themes(for: appearance, customThemes: customThemes)
        if let matched = available.first(where: { $0.id == selectedID }) {
            return matched
        }
        let defaultID = ThemeCatalog.defaultThemeID(for: appearance)
        return ThemeCatalog.builtInTheme(id: defaultID) ?? available[0]
    }

    public func resolvedColors(for appearance: ThemeAppearance) -> ThemePaletteColors {
        ThemeCatalog.resolveColors(for: resolvedTheme(for: appearance))
    }

    public func isExtendedPaletteEnabled(for appearance: ThemeAppearance) -> Bool {
        switch appearance {
        case .light: return useExtendedLightPalette
        case .dark: return useExtendedDarkPalette
        }
    }

    public func snapshot(for appearance: ThemeAppearance) -> ResolvedThemeSnapshot {
        let theme = resolvedTheme(for: appearance)
        let colors = ThemeCatalog.resolveColors(for: theme)
        return ResolvedThemeSnapshot(
            theme: theme,
            colors: colors,
            useExtendedPalette: isExtendedPaletteEnabled(for: appearance),
            typography: typography
        )
    }

    public mutating func resetToDefaultPair() {
        mode = .system
        selectedLightThemeID = ThemeCatalog.defaultThemeID(for: .light)
        selectedDarkThemeID = ThemeCatalog.defaultThemeID(for: .dark)
        useExtendedLightPalette = Self.default.useExtendedLightPalette
        useExtendedDarkPalette = Self.default.useExtendedDarkPalette
    }
}

public struct ResolvedThemeSnapshot: Equatable, Sendable {
    public let theme: ThemeDefinition
    public let colors: ThemePaletteColors
    public let useExtendedPalette: Bool
    public let typography: ReadingTypographySettings

    public init(
        theme: ThemeDefinition,
        colors: ThemePaletteColors,
        useExtendedPalette: Bool,
        typography: ReadingTypographySettings
    ) {
        self.theme = theme
        self.colors = colors
        self.useExtendedPalette = useExtendedPalette
        self.typography = typography
    }
}
