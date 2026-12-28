import Foundation

public enum ThemeCatalog {
    // MARK: - Built-in Theme Definitions

    public static let builtInThemes: [ThemeDefinition] = [
        // Light palettes
        ThemeDefinition(
            id: "paper",
            name: "Paper",
            appearance: .light,
            group: .defaultTheme,
            basePaletteID: "paper"
        ),
        ThemeDefinition(
            id: "parchment",
            name: "Parchment",
            appearance: .light,
            group: .builtIn,
            basePaletteID: "parchment"
        ),
        ThemeDefinition(
            id: "sea-glass",
            name: "Sea Glass",
            appearance: .light,
            group: .builtIn,
            basePaletteID: "sea-glass"
        ),
        ThemeDefinition(
            id: "daybreak",
            name: "Daybreak",
            appearance: .light,
            group: .builtIn,
            basePaletteID: "daybreak"
        ),
        ThemeDefinition(
            id: "porcelain",
            name: "Porcelain",
            appearance: .light,
            group: .builtIn,
            basePaletteID: "porcelain"
        ),

        // Dark palettes
        ThemeDefinition(
            id: "midnight",
            name: "Midnight",
            appearance: .dark,
            group: .defaultTheme,
            basePaletteID: "midnight"
        ),
        ThemeDefinition(
            id: "ember",
            name: "Ember",
            appearance: .dark,
            group: .builtIn,
            basePaletteID: "ember"
        ),
        ThemeDefinition(
            id: "deep-water",
            name: "Deep Water",
            appearance: .dark,
            group: .builtIn,
            basePaletteID: "deep-water"
        ),
        ThemeDefinition(
            id: "neon",
            name: "Neon",
            appearance: .dark,
            group: .builtIn,
            basePaletteID: "neon"
        ),
        ThemeDefinition(
            id: "aurora",
            name: "Aurora",
            appearance: .dark,
            group: .builtIn,
            basePaletteID: "aurora"
        ),
        ThemeDefinition(
            id: "silver",
            name: "Silver",
            appearance: .dark,
            group: .builtIn,
            basePaletteID: "silver"
        )
    ]

    // MARK: - Lookup & Resolution

    public static func builtInTheme(id: String) -> ThemeDefinition? {
        builtInThemes.first { $0.id == id }
    }

    public static func defaultThemeID(for appearance: ThemeAppearance) -> String {
        switch appearance {
        case .light: return "paper"
        case .dark: return "midnight"
        }
    }

    public static func baseColors(
        for paletteID: String,
        fallbackAppearance: ThemeAppearance
    ) -> ThemePaletteColors {
        if let palette = builtInPalettes[paletteID] {
            return palette
        }
        let fallbackID = defaultThemeID(for: fallbackAppearance)
        return builtInPalettes[fallbackID] ?? paperColors
    }

    public static func resolveColors(for theme: ThemeDefinition) -> ThemePaletteColors {
        let base = baseColors(for: theme.basePaletteID, fallbackAppearance: theme.appearance)
        return base.applying(theme.overrides)
    }

    public static func themes(
        for appearance: ThemeAppearance,
        customThemes: [ThemeDefinition]
    ) -> [ThemeDefinition] {
        let builtIns = builtInThemes.filter { $0.appearance == appearance }
        let customs = customThemes.filter { $0.appearance == appearance }
        return builtIns + customs
    }

    public static func uniqueCustomName(
        basedOn baseName: String,
        existingNames: [String]
    ) -> String {
        let trimmedBase = baseName.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = String(trimmedBase.prefix(ThemeJSONCodec.maximumNameLength)).trimmingCharacters(in: .whitespacesAndNewlines)
        let rootName = ThemeJSONCodec.nameProblem(base) == nil ? base : "Custom Theme"
        let normalizedExisting = Set(
            existingNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )

        if !normalizedExisting.contains(rootName.lowercased()) {
            return rootName
        }

        var suffix = 2
        while true {
            let ending = " \(suffix)"
            let candidate = String(rootName.prefix(ThemeJSONCodec.maximumNameLength - ending.count)) + ending
            if !normalizedExisting.contains(candidate.lowercased()) {
                return candidate
            }
            suffix += 1
        }
    }

    // MARK: - Built-in Palettes

    private static let builtInPalettes: [String: ThemePaletteColors] = [
        "paper": paperColors,
        "parchment": parchmentColors,
        "sea-glass": seaGlassColors,
        "daybreak": daybreakColors,
        "porcelain": porcelainColors,
        "midnight": midnightColors,
        "ember": emberColors,
        "deep-water": deepWaterColors,
        "neon": neonColors,
        "aurora": auroraColors,
        "silver": silverColors
    ]

    private static func hex(_ value: String) -> HexColor {
        guard let color = HexColor(value) else {
            preconditionFailure("Invalid built-in hex color literal: \(value)")
        }
        return color
    }

    /// Paper — Neutral light default with crisp contrast and blue accent.
    private static let paperColors = ThemePaletteColors(
        windowBackground: hex("#F5F5F7"),
        sidebarBackground: hex("#EFEFF2"),
        listBackground: hex("#F8F8FA"),
        readerBackground: hex("#FFFFFF"),
        text: hex("#1C1C1E"),
        mutedText: hex("#595962"),
        border: hex("#D8D8DF"),
        selection: hex("#CFE4FF"),
        accent: hex("#0058CC"),
        link: hex("#0055C4"),
        codeBackground: hex("#F4F5F8"),
        codeText: hex("#1F2328"),
        inlineCodeBackground: hex("#EFF1F5"),
        inlineCodeText: hex("#1D2430"),
        tableHeaderBackground: hex("#F2F4F8"),
        tableBorder: hex("#D4D8E0"),
        blockquoteBar: hex("#0058CC"),
        blockquoteText: hex("#454A54"),
        heading1: hex("#0F172A"),
        heading2: hex("#1E3A5F"),
        heading3: hex("#2B4C7E"),
        listMarker: hex("#0058CC"),
        syntaxKeyword: hex("#9B1D64"),
        syntaxString: hex("#116329"),
        syntaxType: hex("#0550AE"),
        syntaxCall: hex("#6639BA"),
        syntaxNumber: hex("#953800"),
        syntaxComment: hex("#57606A"),
        syntaxProperty: hex("#0E606E"),
        syntaxPreprocessing: hex("#8F4700")
    )

    /// Parchment — Warm sepia and amber for long reading sessions.
    private static let parchmentColors = ThemePaletteColors(
        windowBackground: hex("#F1E8D8"),
        sidebarBackground: hex("#EAE0CE"),
        listBackground: hex("#F5EEE0"),
        readerBackground: hex("#FAF5EA"),
        text: hex("#2D241B"),
        mutedText: hex("#675746"),
        border: hex("#DDD0BA"),
        selection: hex("#F2D7A8"),
        accent: hex("#9C5200"),
        link: hex("#8C4800"),
        codeBackground: hex("#F1E9DA"),
        codeText: hex("#2E241A"),
        inlineCodeBackground: hex("#ECE2CE"),
        inlineCodeText: hex("#3B2B1A"),
        tableHeaderBackground: hex("#EFE6D5"),
        tableBorder: hex("#D8C8AE"),
        blockquoteBar: hex("#A65A0A"),
        blockquoteText: hex("#564636"),
        heading1: hex("#3A2310"),
        heading2: hex("#6B380B"),
        heading3: hex("#7D4914"),
        listMarker: hex("#9C5200"),
        syntaxKeyword: hex("#8E2942"),
        syntaxString: hex("#2D612E"),
        syntaxType: hex("#23577A"),
        syntaxCall: hex("#6C3B7E"),
        syntaxNumber: hex("#8F4200"),
        syntaxComment: hex("#695A49"),
        syntaxProperty: hex("#1D615B"),
        syntaxPreprocessing: hex("#854410")
    )

    /// Sea Glass — Cool sea-mist backgrounds with teal links.
    private static let seaGlassColors = ThemePaletteColors(
        windowBackground: hex("#E8F1F2"),
        sidebarBackground: hex("#DFEBEC"),
        listBackground: hex("#EDF5F5"),
        readerBackground: hex("#F4FAFA"),
        text: hex("#172A2E"),
        mutedText: hex("#476268"),
        border: hex("#C5D9DC"),
        selection: hex("#C2E6E8"),
        accent: hex("#0B6E75"),
        link: hex("#08666D"),
        codeBackground: hex("#E7F1F2"),
        codeText: hex("#162B30"),
        inlineCodeBackground: hex("#E1ECEE"),
        inlineCodeText: hex("#153036"),
        tableHeaderBackground: hex("#E6F0F1"),
        tableBorder: hex("#C1D6D9"),
        blockquoteBar: hex("#0E777E"),
        blockquoteText: hex("#3B565C"),
        heading1: hex("#0D2F36"),
        heading2: hex("#0E525C"),
        heading3: hex("#1A646E"),
        listMarker: hex("#0B6E75"),
        syntaxKeyword: hex("#7E2B68"),
        syntaxString: hex("#1C6640"),
        syntaxType: hex("#0E5A78"),
        syntaxCall: hex("#4E4191"),
        syntaxNumber: hex("#8C4710"),
        syntaxComment: hex("#4A6469"),
        syntaxProperty: hex("#0D6363"),
        syntaxPreprocessing: hex("#804917")
    )

    /// Daybreak — Bright morning accents on a clean warm-ivory page.
    private static let daybreakColors = ThemePaletteColors(
        windowBackground: hex("#FBF4EE"),
        sidebarBackground: hex("#F7ECE3"),
        listBackground: hex("#FDF7F2"),
        readerBackground: hex("#FFFCF8"),
        text: hex("#231B26"),
        mutedText: hex("#615466"),
        border: hex("#E6D5CC"),
        selection: hex("#FFD8C7"),
        accent: hex("#C43B1D"),
        link: hex("#B83418"),
        codeBackground: hex("#F7EFEA"),
        codeText: hex("#261D29"),
        inlineCodeBackground: hex("#F3E8E2"),
        inlineCodeText: hex("#322036"),
        tableHeaderBackground: hex("#F7ECE6"),
        tableBorder: hex("#E1CDC2"),
        blockquoteBar: hex("#C94A1F"),
        blockquoteText: hex("#55455A"),
        heading1: hex("#4A154B"),
        heading2: hex("#A32E19"),
        heading3: hex("#9A4A06"),
        listMarker: hex("#C43B1D"),
        syntaxKeyword: hex("#A81C5A"),
        syntaxString: hex("#1F6836"),
        syntaxType: hex("#1B5696"),
        syntaxCall: hex("#6E3299"),
        syntaxNumber: hex("#9E4000"),
        syntaxComment: hex("#645668"),
        syntaxProperty: hex("#0E646E"),
        syntaxPreprocessing: hex("#944606")
    )

    /// Porcelain — Cobalt ink and violet details on cool white.
    private static let porcelainColors = ThemePaletteColors(
        windowBackground: hex("#EFF2FC"),
        sidebarBackground: hex("#E7EBF8"),
        listBackground: hex("#F4F6FE"),
        readerBackground: hex("#FBFCFF"),
        text: hex("#181C3C"),
        mutedText: hex("#515976"),
        border: hex("#CFD6ED"),
        selection: hex("#CCDFFF"),
        accent: hex("#174FC2"),
        link: hex("#144CBD"),
        codeBackground: hex("#EEF2FC"),
        codeText: hex("#171E42"),
        inlineCodeBackground: hex("#E7EDFB"),
        inlineCodeText: hex("#29285C"),
        tableHeaderBackground: hex("#EAEFFD"),
        tableBorder: hex("#C7D1EA"),
        blockquoteBar: hex("#5355BC"),
        blockquoteText: hex("#464F73"),
        heading1: hex("#151367"),
        heading2: hex("#234596"),
        heading3: hex("#4A45A4"),
        listMarker: hex("#174FC2"),
        syntaxKeyword: hex("#872574"),
        syntaxString: hex("#086452"),
        syntaxType: hex("#1253AD"),
        syntaxCall: hex("#5936AB"),
        syntaxNumber: hex("#9C410D"),
        syntaxComment: hex("#545F7F"),
        syntaxProperty: hex("#076073"),
        syntaxPreprocessing: hex("#884114")
    )

    /// Midnight — Neutral dark default with a crisp blue accent.
    private static let midnightColors = ThemePaletteColors(
        windowBackground: hex("#14161B"),
        sidebarBackground: hex("#181B21"),
        listBackground: hex("#16191F"),
        readerBackground: hex("#111318"),
        text: hex("#E8ECF2"),
        mutedText: hex("#99A3B3"),
        border: hex("#2B303B"),
        selection: hex("#24426B"),
        accent: hex("#5CA4FF"),
        link: hex("#6EB0FF"),
        codeBackground: hex("#1A1E26"),
        codeText: hex("#E4EAF3"),
        inlineCodeBackground: hex("#202632"),
        inlineCodeText: hex("#DDE6F4"),
        tableHeaderBackground: hex("#1A1F28"),
        tableBorder: hex("#2E3542"),
        blockquoteBar: hex("#5CA4FF"),
        blockquoteText: hex("#B4BFCE"),
        heading1: hex("#F4F7FC"),
        heading2: hex("#8CC0FF"),
        heading3: hex("#9DD1FF"),
        listMarker: hex("#5CA4FF"),
        syntaxKeyword: hex("#F28BBE"),
        syntaxString: hex("#7CE09B"),
        syntaxType: hex("#7DC4FF"),
        syntaxCall: hex("#C4A1FF"),
        syntaxNumber: hex("#FFB870"),
        syntaxComment: hex("#939FB2"),
        syntaxProperty: hex("#6CE0D8"),
        syntaxPreprocessing: hex("#F5A97F")
    )

    /// Ember — Warm dark espresso and amber for comfortable late-night reading.
    private static let emberColors = ThemePaletteColors(
        windowBackground: hex("#1A1512"),
        sidebarBackground: hex("#201A16"),
        listBackground: hex("#1D1714"),
        readerBackground: hex("#16120F"),
        text: hex("#F0E6DA"),
        mutedText: hex("#B3A18E"),
        border: hex("#362C24"),
        selection: hex("#4D361F"),
        accent: hex("#F0A446"),
        link: hex("#F5B056"),
        codeBackground: hex("#211B16"),
        codeText: hex("#EFE4D6"),
        inlineCodeBackground: hex("#29211B"),
        inlineCodeText: hex("#F3E2CC"),
        tableHeaderBackground: hex("#231C17"),
        tableBorder: hex("#3B3027"),
        blockquoteBar: hex("#E89B3C"),
        blockquoteText: hex("#CBB9A5"),
        heading1: hex("#FAF0E4"),
        heading2: hex("#F6BC73"),
        heading3: hex("#E5A566"),
        listMarker: hex("#F0A446"),
        syntaxKeyword: hex("#F28D9D"),
        syntaxString: hex("#9BD68B"),
        syntaxType: hex("#85C7E8"),
        syntaxCall: hex("#D6A3F0"),
        syntaxNumber: hex("#FFB86C"),
        syntaxComment: hex("#AE9B88"),
        syntaxProperty: hex("#7BD6C6"),
        syntaxPreprocessing: hex("#F2A56B")
    )

    /// Deep Water — Cool ocean slate with bright teal links.
    private static let deepWaterColors = ThemePaletteColors(
        windowBackground: hex("#0F191E"),
        sidebarBackground: hex("#132026"),
        listBackground: hex("#111D22"),
        readerBackground: hex("#0C151A"),
        text: hex("#E3F0F2"),
        mutedText: hex("#91AEB5"),
        border: hex("#22363F"),
        selection: hex("#1B4652"),
        accent: hex("#4AD0D4"),
        link: hex("#55D9DD"),
        codeBackground: hex("#132128"),
        codeText: hex("#E0EFF2"),
        inlineCodeBackground: hex("#192A33"),
        inlineCodeText: hex("#D7EFF2"),
        tableHeaderBackground: hex("#14232B"),
        tableBorder: hex("#263D47"),
        blockquoteBar: hex("#4AD0D4"),
        blockquoteText: hex("#AEC8CE"),
        heading1: hex("#F0FAFC"),
        heading2: hex("#6CE0E3"),
        heading3: hex("#89D6F2"),
        listMarker: hex("#4AD0D4"),
        syntaxKeyword: hex("#EE8EC2"),
        syntaxString: hex("#7CE0AA"),
        syntaxType: hex("#75CCF5"),
        syntaxCall: hex("#BCA3FF"),
        syntaxNumber: hex("#FFC078"),
        syntaxComment: hex("#8EABB3"),
        syntaxProperty: hex("#62E0D6"),
        syntaxPreprocessing: hex("#F5AF7A")
    )

    /// Neon — Electric pink and magenta accents on a near-black page.
    private static let neonColors = ThemePaletteColors(
        windowBackground: hex("#0B0A10"),
        sidebarBackground: hex("#100E17"),
        listBackground: hex("#0E0C14"),
        readerBackground: hex("#08070C"),
        text: hex("#F2EFFA"),
        mutedText: hex("#A39BB8"),
        border: hex("#2A243A"),
        selection: hex("#4A1845"),
        accent: hex("#FF4DB8"),
        link: hex("#FF66C4"),
        codeBackground: hex("#12101B"),
        codeText: hex("#EFEBF8"),
        inlineCodeBackground: hex("#1A1626"),
        inlineCodeText: hex("#F7DCF0"),
        tableHeaderBackground: hex("#14111E"),
        tableBorder: hex("#2E2740"),
        blockquoteBar: hex("#FF4DB8"),
        blockquoteText: hex("#C7BEDB"),
        heading1: hex("#FFFFFF"),
        heading2: hex("#FF7AD0"),
        heading3: hex("#7AE6FF"),
        listMarker: hex("#FF4DB8"),
        syntaxKeyword: hex("#FF6EC7"),
        syntaxString: hex("#6FF2B3"),
        syntaxType: hex("#6ED8FF"),
        syntaxCall: hex("#C79BFF"),
        syntaxNumber: hex("#FFC266"),
        syntaxComment: hex("#9C94B5"),
        syntaxProperty: hex("#5CEAD8"),
        syntaxPreprocessing: hex("#FF9678")
    )

    /// Aurora — Mint light and orchid on a blue night sky.
    private static let auroraColors = ThemePaletteColors(
        windowBackground: hex("#0D132D"),
        sidebarBackground: hex("#121B38"),
        listBackground: hex("#101733"),
        readerBackground: hex("#090E25"),
        text: hex("#E8F4FF"),
        mutedText: hex("#A3B3D7"),
        border: hex("#253358"),
        selection: hex("#16485F"),
        accent: hex("#4AEAC0"),
        link: hex("#71F5D4"),
        codeBackground: hex("#101B38"),
        codeText: hex("#E1F4FF"),
        inlineCodeBackground: hex("#192444"),
        inlineCodeText: hex("#B5FFFA"),
        tableHeaderBackground: hex("#14203F"),
        tableBorder: hex("#2D3D63"),
        blockquoteBar: hex("#54E7CB"),
        blockquoteText: hex("#BDCDEB"),
        heading1: hex("#E7FFFC"),
        heading2: hex("#86F8DC"),
        heading3: hex("#E6A1FF"),
        listMarker: hex("#4AEAC0"),
        syntaxKeyword: hex("#F692FF"),
        syntaxString: hex("#75F2BB"),
        syntaxType: hex("#7FC6FF"),
        syntaxCall: hex("#C3A7FF"),
        syntaxNumber: hex("#FFD489"),
        syntaxComment: hex("#99ABCE"),
        syntaxProperty: hex("#77ECFA"),
        syntaxPreprocessing: hex("#FFA7AD")
    )

    /// Silver — Moonlit graphite with restrained steel highlights.
    private static let silverColors = ThemePaletteColors(
        windowBackground: hex("#17181E"),
        sidebarBackground: hex("#1D1F26"),
        listBackground: hex("#1A1C22"),
        readerBackground: hex("#121318"),
        text: hex("#ECEEF3"),
        mutedText: hex("#A9AFBF"),
        border: hex("#343741"),
        selection: hex("#383F53"),
        accent: hex("#C2CCDE"),
        link: hex("#C6D9F6"),
        codeBackground: hex("#1D1F27"),
        codeText: hex("#E7EBF3"),
        inlineCodeBackground: hex("#252833"),
        inlineCodeText: hex("#E1E8F8"),
        tableHeaderBackground: hex("#20232C"),
        tableBorder: hex("#3A3E4C"),
        blockquoteBar: hex("#BDC6D6"),
        blockquoteText: hex("#C2C7D3"),
        heading1: hex("#F7FAFF"),
        heading2: hex("#D4DCEB"),
        heading3: hex("#B4C1DB"),
        listMarker: hex("#C2CCDE"),
        syntaxKeyword: hex("#E6AFD0"),
        syntaxString: hex("#B1D8BC"),
        syntaxType: hex("#AACBF0"),
        syntaxCall: hex("#CBBCEB"),
        syntaxNumber: hex("#EBC59F"),
        syntaxComment: hex("#A0A8BA"),
        syntaxProperty: hex("#9CD4D7"),
        syntaxPreprocessing: hex("#E7B5A7")
    )
}
