import Foundation
import NeonInkCore
import XCTest

final class ThemeAndCodecTests: XCTestCase {
    func testImportContrastFollowsReaderLayersAndExtendedLinkChoice() throws {
        var theme = try XCTUnwrap(ThemeCatalog.builtInTheme(id: "paper"))
        let white = try XCTUnwrap(HexColor("#FFFFFF"))
        let black = try XCTUnwrap(HexColor("#000000"))
        let clear = try XCTUnwrap(HexColor("#00000000"))
        theme.overrides = [.windowBackground: white, .readerBackground: clear, .text: clear, .mutedText: clear,
                           .accent: white, .link: clear, .codeBackground: clear, .codeText: black]
        let data = try ThemeJSONCodec.exportJSON(theme: theme)
        let preview = try ThemeJSONCodec.validateAndPreview(data: data, existingCustomThemes: []).get()
        let report = preview.contrastReport
        XCTAssertEqual(report.textContrast, 1)
        XCTAssertEqual(report.linkContrast, 1)
        XCTAssertEqual(report.mutedContrast, 1)
        XCTAssertEqual(report.codeContrast, 21, accuracy: 0.001)
        XCTAssertTrue(report.issues.contains { $0.id == "link" })

        var colors = preview.resolvedColors
        colors.codeText = clear
        colors.link = black
        XCTAssertEqual(colors.contrastReport().codeContrast, 1)
        XCTAssertEqual(colors.contrastReport(useExtendedPalette: false).linkContrast, 1)
        XCTAssertEqual(colors.contrastReport(useExtendedPalette: true).linkContrast, 21, accuracy: 0.001)
        XCTAssertEqual(colors.link, black)

        colors.readerBackground = try XCTUnwrap(HexColor("#00000080"))
        colors.codeBackground = try XCTUnwrap(HexColor("#FFFFFF80"))
        colors.codeText = try XCTUnwrap(HexColor("#00000080"))
        let gray = 127.0 / 255
        let surface = 1 - (1 - gray) * gray
        let ink = surface * gray
        let expected = HexColor(red: ink, green: ink, blue: ink)
            .contrastRatio(with: HexColor(red: surface, green: surface, blue: surface))
        XCTAssertEqual(colors.contrastReport().codeContrast, expected, accuracy: 0.001)
    }

    func testBlankThemeNameGivesTheSameGuidanceOnImportAndExport() throws {
        let json = #"{"schemaVersion":1,"name":" ","appearance":"light","basePalette":"paper","colors":{}}"#
        let expected = ThemeImportError.invalidName("Enter a theme name.")
        XCTAssertEqual(ThemeJSONCodec.validateAndPreview(data: Data(json.utf8), existingCustomThemes: []), .failure(expected))
        var theme = try XCTUnwrap(ThemeCatalog.builtInTheme(id: "paper"))
        theme.name = " "
        XCTAssertThrowsError(try ThemeJSONCodec.exportJSON(theme: theme)) { error in
            XCTAssertEqual(error as? ThemeImportError, expected)
        }
    }

    func testDuplicateNamesFitImportLimitsAndInvalidNamesCannotExport() throws {
        var theme = try XCTUnwrap(ThemeCatalog.builtInTheme(id: "paper"))
        theme.name = String(repeating: "é", count: 80)
        let data = try ThemeJSONCodec.exportJSON(theme: theme)
        let preview = try ThemeJSONCodec.validateAndPreview(data: data, existingCustomThemes: [theme]).get()
        XCTAssertEqual(preview.suggestedName, String(theme.name.prefix(78)) + " 2")
        let existing = [theme.name] + (2...9).map { String(theme.name.prefix(78)) + " \($0)" }
        theme.name = ThemeCatalog.uniqueCustomName(basedOn: theme.name, existingNames: existing)
        XCTAssertEqual(theme.name.count, 80)
        XCTAssertTrue(theme.name.hasSuffix(" 10"))
        let copy = try ThemeJSONCodec.exportJSON(theme: theme)
        XCTAssertEqual(try ThemeJSONCodec.validateAndPreview(data: copy, existingCustomThemes: []).get().theme.name, theme.name)

        for invalid in [" ", "DaTa:blue", "Line\nBreak", theme.name + "x"] {
            theme.name = invalid
            XCTAssertNotNil(ThemeJSONCodec.nameProblem(invalid))
            XCTAssertThrowsError(try ThemeJSONCodec.exportJSON(theme: theme))
            XCTAssertNil(ThemeJSONCodec.nameProblem(ThemeCatalog.uniqueCustomName(basedOn: invalid, existingNames: [])))
        }
    }

    func testMalformedTypographyRestoresOnlyInvalidFields() throws {
        let valid = ReadingTypographySettings(typeface: .classicSerif, fontSize: 19, lineSpacingMultiple: 1.7, columnWidth: 625.5)
        let fields: [WritableKeyPath<ReadingTypographySettings, Double>] = [\.fontSize, \.columnWidth, \.lineSpacingMultiple]
        for key in fields {
            var settings = valid
            settings[keyPath: key] = 1e20
            let data = try JSONEncoder().encode(settings)
            settings[keyPath: key] = ReadingTypographySettings.default[keyPath: key]
            XCTAssertEqual(try JSONDecoder().decode(ReadingTypographySettings.self, from: data), settings)
        }
    }

    func testAutomaticAndHandpickedLandscapeRoundTrips() throws {
        var theme = try XCTUnwrap(ThemeCatalog.builtInTheme(id: "midnight"))
        let automatic = try ThemeJSONCodec.exportJSON(theme: theme)
        XCTAssertEqual(try JSONDecoder().decode(ThemeExportPayload.self, from: automatic).schemaVersion, 1)
        let imported = try ThemeJSONCodec.validateAndPreview(data: automatic, existingCustomThemes: []).get()
        XCTAssertNil(imported.theme.landscape)
        XCTAssertEqual(try ThemeJSONCodec.exportJSON(theme: imported.theme), automatic)
        let original = try JSONEncoder().encode(theme)
        XCTAssertNil(try JSONDecoder().decode(ThemeDefinition.self, from: original).landscape)
        let palette = LandscapePalette.automatic(for: ThemeCatalog.resolveColors(for: theme))
        theme.landscape = palette
        XCTAssertEqual(theme.customColorCount, theme.overrides.count + 4)
        let data = try ThemeJSONCodec.exportJSON(theme: theme)
        XCTAssertEqual(try JSONDecoder().decode(ThemeExportPayload.self, from: data).schemaVersion, 2)
        let preview = try ThemeJSONCodec.validateAndPreview(data: data, existingCustomThemes: []).get()
        XCTAssertEqual(preview.theme.landscape, palette)
        let saved = try JSONEncoder().encode(preview.theme)
        XCTAssertEqual(try JSONDecoder().decode(ThemeDefinition.self, from: saved), preview.theme)
        XCTAssertEqual(try ThemeJSONCodec.exportJSON(theme: preview.theme), data)
    }

    func testAutomaticLandscapeProducesOpaqueHandpickedDefaults() throws {
        var colors = ThemeCatalog.resolveColors(for: try XCTUnwrap(ThemeCatalog.builtInTheme(id: "ember")))
        colors.accent = try XCTUnwrap(HexColor("#12345644"))
        colors.readerBackground = try XCTUnwrap(HexColor("#12345611"))
        let palette = LandscapePalette.automatic(for: colors)
        for color in [palette.primary, palette.secondary, palette.peak, palette.forest] {
            XCTAssertEqual(color.alpha, 1)
        }
    }

    func testLandscapeImportRejectsMissingInvalidAndExtraColorsAndPreferences() throws {
        let valid = ["primary": "#FFF", "secondary": "#abc123", "peak": "#123456", "forest": "#342"]
        func result(_ palette: [String: String]?, version: Int = 2) throws -> Result<ThemeImportPreview, ThemeImportError> {
            var root: [String: Any] = [
                "schemaVersion": version, "name": "Dawn", "appearance": "light",
                "basePalette": "paper", "colors": [String: String]()
            ]
            root["landscape"] = palette
            let data = try JSONSerialization.data(withJSONObject: root)
            return ThemeJSONCodec.validateAndPreview(data: data, existingCustomThemes: [])
        }
        XCTAssertEqual(try result(nil), .failure(.missingField("landscape")))
        XCTAssertThrowsError(try result(valid, version: 1).get())
        for key in valid.keys {
            var changed = valid
            changed[key] = nil
            XCTAssertEqual(try result(changed), .failure(.missingField("landscape.\(key)")))
            changed[key] = "#11223344"
            XCTAssertThrowsError(try result(changed).get())
            changed[key] = "#112233FF"
            XCTAssertNoThrow(try result(changed).get())
            changed[key] = "red"
            XCTAssertEqual(try result(changed), .failure(.invalidColorValue(role: "landscape.\(key)", value: "red")))
        }
        for key in ["sky", "speed", "audio", "motion"] {
            var changed = valid
            changed[key] = "#fff"
            XCTAssertEqual(try result(changed), .failure(.unknownColorRole("landscape.\(key)")))
        }
    }

    // MARK: - Built-in Palettes & WCAG AA Contrast

    func testAllBuiltInPalettesExistWithCorrectAppearanceAndWCAGContrast() {
        let expected: [(id: String, appearance: ThemeAppearance, group: ThemeGroup)] = [
            ("paper", .light, .defaultTheme),
            ("parchment", .light, .builtIn),
            ("sea-glass", .light, .builtIn),
            ("daybreak", .light, .builtIn),
            ("porcelain", .light, .builtIn),
            ("midnight", .dark, .defaultTheme),
            ("ember", .dark, .builtIn),
            ("deep-water", .dark, .builtIn),
            ("neon", .dark, .builtIn),
            ("aurora", .dark, .builtIn),
            ("silver", .dark, .builtIn)
        ]

        XCTAssertEqual(ThemeCatalog.builtInThemes.count, expected.count)
        XCTAssertEqual(ThemeColorRole.standardRoles.count, 18)
        XCTAssertEqual(ThemeColorRole.extendedRoles.count, 12)
        XCTAssertEqual(ThemeColorRole.allCases.count, 30)

        for spec in expected {
            guard let theme = ThemeCatalog.builtInTheme(id: spec.id) else {
                XCTFail("Missing built-in palette '\(spec.id)'.")
                continue
            }
            XCTAssertEqual(theme.appearance, spec.appearance, "Appearance mismatch for '\(spec.id)'.")
            XCTAssertEqual(theme.group, spec.group, "Group mismatch for '\(spec.id)'.")
            XCTAssertEqual(theme.basePaletteID, spec.id)
            XCTAssertTrue(theme.isBuiltIn)

            let colors = ThemeCatalog.resolveColors(for: theme)
            let report = colors.contrastReport()
            XCTAssertFalse(
                report.hasWarnings,
                "Built-in palette '\(spec.id)' failed contrast check: \(report.issues)"
            )
            XCTAssertGreaterThanOrEqual(report.textContrast, 4.5, "Body text contrast < 4.5 for '\(spec.id)'.")
            XCTAssertGreaterThanOrEqual(report.linkContrast, 4.5, "Link contrast < 4.5 for '\(spec.id)'.")
            XCTAssertGreaterThanOrEqual(report.codeContrast, 4.5, "Code contrast < 4.5 for '\(spec.id)'.")
            XCTAssertGreaterThanOrEqual(report.listContrast, 4.5, "List and Quick Open · \(spec.id)")
            XCTAssertGreaterThanOrEqual(report.hoverContrast, 4.5, "Hovered list rows · \(spec.id)")
            XCTAssertGreaterThanOrEqual(report.selectionContrast, 4.5, "Selected Inbox timestamp · \(spec.id)")
            XCTAssertGreaterThanOrEqual(report.mutedContrast, 3.0, "Muted text contrast < 3.0 for '\(spec.id)'.")
        }
    }

    func testSelectionContrastAccountsForOpacityAndUsesPrimaryText() throws {
        let paper = try XCTUnwrap(ThemeCatalog.builtInTheme(id: "paper"))
        var colors = ThemeCatalog.resolveColors(for: paper)
        colors.text = try XCTUnwrap(HexColor("#000000"))
        colors.selection = try XCTUnwrap(HexColor("#000000"))
        XCTAssertEqual(colors.contrastReport().selectionContrast, 1, accuracy: 0.001)
        XCTAssertTrue(colors.contrastReport().issues.contains { $0.id == "selection" })
        colors.selection = try XCTUnwrap(HexColor("#00000000"))
        let report = colors.contrastReport()
        XCTAssertGreaterThan(report.selectionContrast, 15)
        XCTAssertEqual(report.hoverContrast, colors.mutedText.contrastRatio(with: colors.listBackground), accuracy: 0.001)
    }

    // MARK: - Low-Contrast Custom Overrides

    func testLowContrastCustomOverridesTriggerWarningsWithAccurateRatios() throws {
        let black = try XCTUnwrap(HexColor("#000000"))
        let white = try XCTUnwrap(HexColor("#FFFFFF"))
        XCTAssertEqual(black.contrastRatio(with: white), 21.0, accuracy: 0.001)
        XCTAssertEqual(white.contrastRatio(with: white), 1.0, accuracy: 0.001)

        let lowContrastTheme = ThemeDefinition(
            id: "custom-low-contrast",
            name: "Low Contrast Test",
            appearance: .light,
            group: .custom,
            basePaletteID: "paper",
            overrides: [
                .readerBackground: try XCTUnwrap(HexColor("#FFFFFF")),
                .text: try XCTUnwrap(HexColor("#CCCCCC")),
                .link: try XCTUnwrap(HexColor("#DDDDDD")),
                .mutedText: try XCTUnwrap(HexColor("#EEEEEE")),
                .codeBackground: try XCTUnwrap(HexColor("#202020")),
                .codeText: try XCTUnwrap(HexColor("#333333"))
            ]
        )

        let resolved = ThemeCatalog.resolveColors(for: lowContrastTheme)
        let report = resolved.contrastReport()

        XCTAssertTrue(report.hasWarnings)
        XCTAssertEqual(Set(report.issues.map(\.id)), ["text", "link", "code", "muted", "list", "hover", "selection"])

        // Verify computed ratios match exact WCAG luminance formula
        XCTAssertEqual(report.textContrast, resolved.text.contrastRatio(with: resolved.readerBackground), accuracy: 0.0001)
        XCTAssertEqual(report.linkContrast, resolved.link.contrastRatio(with: resolved.readerBackground), accuracy: 0.0001)
        XCTAssertEqual(report.codeContrast, resolved.codeText.contrastRatio(with: resolved.codeBackground), accuracy: 0.0001)
        XCTAssertEqual(report.mutedContrast, resolved.mutedText.contrastRatio(with: resolved.readerBackground), accuracy: 0.0001)

        // #CCCCCC on #FFFFFF has WCAG contrast ~1.61
        XCTAssertEqual(report.textContrast, 1.605, accuracy: 0.02)
        XCTAssertLessThan(report.textContrast, 4.5)
        XCTAssertLessThan(report.linkContrast, 4.5)
        XCTAssertLessThan(report.codeContrast, 4.5)
        XCTAssertLessThan(report.mutedContrast, 3.0)
    }

    // MARK: - AppearancePreferences Independence & Reset

    func testAppearancePreferencesLightDarkAndTypographyIndependence() {
        let customTypography = ReadingTypographySettings(
            typeface: .newYorkSerif,
            fontSize: 19,
            lineSpacingMultiple: 1.7,
            columnWidth: 640
        )

        var prefs = AppearancePreferences(
            mode: .system,
            selectedLightThemeID: "parchment",
            selectedDarkThemeID: "ember",
            useExtendedLightPalette: true,
            useExtendedDarkPalette: false,
            customThemes: [],
            typography: customTypography
        )

        XCTAssertEqual(prefs.resolvedTheme(for: .light).id, "parchment")
        XCTAssertEqual(prefs.resolvedTheme(for: .dark).id, "ember")
        XCTAssertTrue(prefs.isExtendedPaletteEnabled(for: .light))
        XCTAssertFalse(prefs.isExtendedPaletteEnabled(for: .dark))

        let lightSnap1 = prefs.snapshot(for: .light)
        let darkSnap1 = prefs.snapshot(for: .dark)
        XCTAssertEqual(lightSnap1.typography, customTypography)
        XCTAssertEqual(darkSnap1.typography, customTypography)
        XCTAssertTrue(lightSnap1.useExtendedPalette)
        XCTAssertFalse(darkSnap1.useExtendedPalette)

        // Switching light and dark palettes and extended toggles leaves typography untouched
        prefs.selectedLightThemeID = "sea-glass"
        prefs.selectedDarkThemeID = "neon"
        prefs.useExtendedLightPalette = false
        prefs.useExtendedDarkPalette = true

        XCTAssertEqual(prefs.resolvedTheme(for: .light).id, "sea-glass")
        XCTAssertEqual(prefs.resolvedTheme(for: .dark).id, "neon")
        XCTAssertFalse(prefs.isExtendedPaletteEnabled(for: .light))
        XCTAssertTrue(prefs.isExtendedPaletteEnabled(for: .dark))
        XCTAssertEqual(prefs.typography, customTypography)
        XCTAssertEqual(prefs.snapshot(for: .light).typography, customTypography)
        XCTAssertEqual(prefs.snapshot(for: .dark).typography, customTypography)

        prefs.selectedLightThemeID = "deleted-custom-light"
        prefs.selectedDarkThemeID = "deleted-custom-dark"
        XCTAssertEqual(prefs.resolvedTheme(for: .light).id, "paper")
        XCTAssertEqual(prefs.resolvedTheme(for: .dark).id, "midnight")
    }

    func testResetToDefaultPairPreservesCustomThemesAndTypography() throws {
        let customTheme = ThemeDefinition(
            id: "custom-oceanic",
            name: "Oceanic Dusk",
            appearance: .dark,
            group: .custom,
            basePaletteID: "deep-water",
            overrides: [.accent: try XCTUnwrap(HexColor("#50E6DC"))]
        )
        let customTypography = ReadingTypographySettings(
            typeface: .classicSerif,
            fontSize: 20,
            lineSpacingMultiple: 1.65,
            columnWidth: 580
        )

        var prefs = AppearancePreferences(
            mode: .dark,
            selectedLightThemeID: "daybreak",
            selectedDarkThemeID: customTheme.id,
            useExtendedLightPalette: false,
            useExtendedDarkPalette: false,
            customThemes: [customTheme],
            typography: customTypography
        )

        prefs.resetToDefaultPair()

        XCTAssertEqual(prefs.mode, .system)
        XCTAssertEqual(prefs.selectedLightThemeID, "paper")
        XCTAssertEqual(prefs.selectedDarkThemeID, "midnight")
        XCTAssertTrue(prefs.useExtendedLightPalette)
        XCTAssertTrue(prefs.useExtendedDarkPalette)
        XCTAssertEqual(prefs.customThemes, [customTheme], "resetToDefaultPair must not delete custom themes.")
        XCTAssertEqual(prefs.typography, customTypography, "resetToDefaultPair must not alter typography settings.")
    }

    // MARK: - ThemeJSONCodec Export & Import Round-Trip

    func testThemeJSONCodecRoundTripResolvesMissingColorsAndDetectsDuplicates() throws {
        let overrideAccent = try XCTUnwrap(HexColor("#38E5D4"))
        let overrideLink = try XCTUnwrap(HexColor("#68F2E4"))
        let overrideHeading1 = try XCTUnwrap(HexColor("#F4FFFF"))

        let customTheme = ThemeDefinition(
            id: "custom-coral-reef",
            name: "Coral Reef",
            appearance: .dark,
            group: .custom,
            basePaletteID: "deep-water",
            overrides: [
                .accent: overrideAccent,
                .link: overrideLink,
                .heading1: overrideHeading1
            ]
        )

        let exportedData = try ThemeJSONCodec.exportJSON(theme: customTheme)

        let preview1 = try ThemeJSONCodec.validateAndPreview(
            data: exportedData,
            existingCustomThemes: []
        ).get()

        XCTAssertEqual(preview1.theme.name, "Coral Reef")
        XCTAssertEqual(preview1.theme.appearance, .dark)
        XCTAssertEqual(preview1.theme.group, .custom)
        XCTAssertEqual(preview1.theme.basePaletteID, "deep-water")
        XCTAssertEqual(preview1.theme.overrides, customTheme.overrides)
        XCTAssertFalse(preview1.hasDuplicateName)
        XCTAssertEqual(preview1.suggestedName, "Coral Reef")
        XCTAssertFalse(preview1.contrastReport.hasWarnings)

        // Overridden roles reflect JSON values; omitted roles resolve from basePalette ("deep-water")
        let deepWaterBase = ThemeCatalog.baseColors(for: "deep-water", fallbackAppearance: .dark)
        XCTAssertEqual(preview1.resolvedColors.accent, overrideAccent)
        XCTAssertEqual(preview1.resolvedColors.link, overrideLink)
        XCTAssertEqual(preview1.resolvedColors.heading1, overrideHeading1)
        XCTAssertEqual(preview1.resolvedColors.readerBackground, deepWaterBase.readerBackground)
        XCTAssertEqual(preview1.resolvedColors.text, deepWaterBase.text)
        XCTAssertEqual(preview1.resolvedColors.codeBackground, deepWaterBase.codeBackground)

        let previewDuplicate = try ThemeJSONCodec.validateAndPreview(
            data: exportedData,
            existingCustomThemes: [customTheme]
        ).get()
        XCTAssertTrue(previewDuplicate.hasDuplicateName)
        XCTAssertEqual(previewDuplicate.suggestedName, "Coral Reef 2")

        let secondExisting = ThemeDefinition(
            id: "custom-coral-reef-2",
            name: "Coral Reef 2",
            appearance: .dark,
            group: .custom,
            basePaletteID: "deep-water"
        )
        let previewDuplicate3 = try ThemeJSONCodec.validateAndPreview(
            data: exportedData,
            existingCustomThemes: [customTheme, secondExisting]
        ).get()
        XCTAssertTrue(previewDuplicate3.hasDuplicateName)
        XCTAssertEqual(previewDuplicate3.suggestedName, "Coral Reef 3")

        // Valid #RGB and #RRGGBBAA hex forms are accepted
        let shortAndAlphaJSON = """
        {
          "schemaVersion": 1,
          "name": "Paper",
          "appearance": "light",
          "basePalette": "paper",
          "colors": {
            "accent": "#06C",
            "selection": "#CFE4FFCC"
          }
        }
        """
        let builtInNameCollision = try ThemeJSONCodec.validateAndPreview(
            data: Data(shortAndAlphaJSON.utf8),
            existingCustomThemes: []
        ).get()
        XCTAssertTrue(builtInNameCollision.hasDuplicateName)
        XCTAssertEqual(builtInNameCollision.suggestedName, "Paper 2")
        XCTAssertEqual(builtInNameCollision.resolvedColors.accent.hex, "#0066CC")
        XCTAssertEqual(builtInNameCollision.resolvedColors.selection.hex, "#CFE4FFCC")
    }

    // MARK: - ThemeJSONCodec Validation & Security Rejections

    func testThemeJSONCodecRejectsInvalidSchemaValuesSizesAndUnsafeContent() {
        // 1. Unsupported schemaVersion
        let schemaV3 = """
        {
          "schemaVersion": 3,
          "name": "Future Theme",
          "appearance": "dark",
          "basePalette": "midnight",
          "colors": {}
        }
        """
        XCTAssertEqual(
            ThemeJSONCodec.validateAndPreview(data: Data(schemaV3.utf8), existingCustomThemes: []),
            .failure(.unsupportedSchemaVersion(3))
        )

        // 2. Invalid hex strings
        for badHex in ["blue", "#12345", "#GGGGGG", "112233"] {
            let json = """
            {
              "schemaVersion": 1,
              "name": "Bad Hex",
              "appearance": "light",
              "basePalette": "paper",
              "colors": { "accent": "\(badHex)" }
            }
            """
            XCTAssertEqual(
                ThemeJSONCodec.validateAndPreview(data: Data(json.utf8), existingCustomThemes: []),
                .failure(.invalidColorValue(role: "accent", value: badHex)),
                "Expected invalidColorValue for '\(badHex)'."
            )
        }

        // 3. Unknown color role
        let unknownRoleJSON = """
        {
          "schemaVersion": 1,
          "name": "Unknown Role",
          "appearance": "dark",
          "basePalette": "midnight",
          "colors": { "glowIntensity": "#FFFFFF" }
        }
        """
        XCTAssertEqual(
            ThemeJSONCodec.validateAndPreview(data: Data(unknownRoleJSON.utf8), existingCustomThemes: []),
            .failure(.unknownColorRole("glowIntensity"))
        )

        // 4. Unknown basePalette
        let unknownBaseJSON = """
        {
          "schemaVersion": 1,
          "name": "Unknown Base",
          "appearance": "dark",
          "basePalette": "solarized-dark",
          "colors": {}
        }
        """
        XCTAssertEqual(
            ThemeJSONCodec.validateAndPreview(data: Data(unknownBaseJSON.utf8), existingCustomThemes: []),
            .failure(.unknownBasePalette("solarized-dark"))
        )

        // 5. Oversized payload (> 64 KiB)
        let oversized = Data(repeating: 0x20, count: ThemeJSONCodec.maxPayloadBytes + 1)
        XCTAssertEqual(
            ThemeJSONCodec.validateAndPreview(data: oversized, existingCustomThemes: []),
            .failure(.payloadTooLarge)
        )

        // 6. Unsafe content patterns (<script>, javascript:, https://, file://, ../)
        let unsafePayloads: [String] = [
            """
            { "schemaVersion": 1, "name": "<script>alert(1)</script>", "appearance": "light", "basePalette": "paper", "colors": {} }
            """,
            """
            { "schemaVersion": 1, "name": "javascript:alert(1)", "appearance": "light", "basePalette": "paper", "colors": {} }
            """,
            """
            { "schemaVersion": 1, "name": "Remote https://evil.example/a.css", "appearance": "light", "basePalette": "paper", "colors": {} }
            """,
            """
            { "schemaVersion": 1, "name": "Local file:///etc/passwd", "appearance": "light", "basePalette": "paper", "colors": {} }
            """,
            """
            { "schemaVersion": 1, "name": "../secrets.json", "appearance": "light", "basePalette": "paper", "colors": {} }
            """,
            """
            { "schemaVersion": 1, "name": "Extra Key", "appearance": "light", "basePalette": "paper", "colors": {}, "customCSS": "body { color: red; }" }
            """
        ]

        for payload in unsafePayloads {
            let result = ThemeJSONCodec.validateAndPreview(data: Data(payload.utf8), existingCustomThemes: [])
            if case .failure(.unsafeContentDetected) = result {
                // expected
            } else {
                XCTFail("Expected unsafeContentDetected for payload: \(payload), got \(result)")
            }
        }
    }
}
