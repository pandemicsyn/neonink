import Foundation
import NeonInkCore
import XCTest

final class ThemeAndCodecTests: XCTestCase {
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
        // Verify reference contrast ratios first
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

        // Missing selected ID falls back cleanly to default for each appearance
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

        // Fresh import with no existing custom themes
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

        // Duplicate name detection against existing custom theme
        let previewDuplicate = try ThemeJSONCodec.validateAndPreview(
            data: exportedData,
            existingCustomThemes: [customTheme]
        ).get()
        XCTAssertTrue(previewDuplicate.hasDuplicateName)
        XCTAssertEqual(previewDuplicate.suggestedName, "Coral Reef 2")

        // When "Coral Reef 2" also exists, suggests "Coral Reef 3"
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
        let schemaV2 = """
        {
          "schemaVersion": 2,
          "name": "Future Theme",
          "appearance": "dark",
          "basePalette": "midnight",
          "colors": {}
        }
        """
        XCTAssertEqual(
            ThemeJSONCodec.validateAndPreview(data: Data(schemaV2.utf8), existingCustomThemes: []),
            .failure(.unsupportedSchemaVersion(2))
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
