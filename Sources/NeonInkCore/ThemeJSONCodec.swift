import CoreFoundation
import Foundation

// MARK: - ThemeExportPayload

public struct ThemeExportPayload: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var name: String
    public var appearance: ThemeAppearance
    public var basePalette: String
    public var colors: [String: String]
    public var landscape: LandscapePalette?

    public init(
        schemaVersion: Int? = nil,
        name: String,
        appearance: ThemeAppearance,
        basePalette: String,
        colors: [String: String],
        landscape: LandscapePalette? = nil
    ) {
        self.schemaVersion = schemaVersion ?? (landscape == nil ? 1 : ThemeJSONCodec.currentSchemaVersion)
        self.name = name
        self.appearance = appearance
        self.basePalette = basePalette
        self.colors = colors
        self.landscape = landscape
    }
}

// MARK: - ThemeImportError

public enum ThemeImportError: Error, LocalizedError, Equatable, Sendable {
    case invalidJSON(String)
    case unsupportedSchemaVersion(Int)
    case missingField(String)
    case invalidName(String)
    case invalidAppearance(String)
    case unknownBasePalette(String)
    case invalidColorValue(role: String, value: String)
    case unknownColorRole(String)
    case unsafeContentDetected(String)
    case payloadTooLarge

    public var errorDescription: String? {
        switch self {
        case .invalidJSON(let detail):
            return "Invalid theme JSON: \(detail)"
        case .unsupportedSchemaVersion(let version):
            return "Unsupported theme file version \(version). This version of Neon Ink supports theme files in versions 1 and 2."
        case .missingField(let field):
            return "Theme file is missing required field '\(field)'."
        case .invalidName(let detail):
            return "Invalid theme name: \(detail)"
        case .invalidAppearance(let value):
            return "Invalid appearance '\(value)'. Expected \"light\" or \"dark\"."
        case .unknownBasePalette(let palette):
            return "Unknown base palette '\(palette)'."
        case .invalidColorValue(let role, let value):
            return "Invalid hex color '\(value)' for role '\(role)'. Expected #RGB, #RRGGBB, or #RRGGBBAA."
        case .unknownColorRole(let role):
            return "Unknown color role '\(role)'."
        case .unsafeContentDetected(let detail):
            return "Theme file rejected for security: \(detail)"
        case .payloadTooLarge:
            return "Theme file exceeds the maximum allowed size of 64 KiB."
        }
    }
}

// MARK: - ThemeImportPreview

public struct ThemeImportPreview: Equatable, Sendable {
    public let theme: ThemeDefinition
    public let resolvedColors: ThemePaletteColors
    public let contrastReport: ThemeContrastReport
    public let hasDuplicateName: Bool
    public let suggestedName: String

    public init(
        theme: ThemeDefinition,
        resolvedColors: ThemePaletteColors,
        contrastReport: ThemeContrastReport,
        hasDuplicateName: Bool,
        suggestedName: String
    ) {
        self.theme = theme
        self.resolvedColors = resolvedColors
        self.contrastReport = contrastReport
        self.hasDuplicateName = hasDuplicateName
        self.suggestedName = suggestedName
    }
}

// MARK: - ThemeJSONCodec

public enum ThemeJSONCodec {
    public static let currentSchemaVersion = 2
    public static let maxPayloadBytes = 64 * 1024

    private static let allowedTopLevelKeys: Set<String> = [
        "schemaVersion",
        "name",
        "appearance",
        "basePalette",
        "colors"
    ]

    private static let unsafeSubstrings: [String] = [
        "<script",
        "</script",
        "javascript:",
        "vbscript:",
        "http://",
        "https://",
        "file://",
        "data:",
        "../",
        "..\\",
        "/users/",
        "~/"
    ]

    static let maximumNameLength = 80

    package static func nameProblem(_ name: String) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Enter a theme name." }
        if trimmed.count > maximumNameLength { return "Use \(maximumNameLength) characters or fewer for the theme name." }
        if trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            return "Remove control characters from the theme name."
        }
        if let pattern = unsafePattern(in: trimmed) {
            return "Remove “\(pattern)” from the theme name."
        }
        return nil
    }

    public static func exportJSON(theme: ThemeDefinition) throws -> Data {
        if let problem = nameProblem(theme.name) { throw ThemeImportError.invalidName(problem) }
        let basePaletteID = ThemeCatalog.builtInTheme(id: theme.basePaletteID)?.id
            ?? ThemeCatalog.defaultThemeID(for: theme.appearance)

        var encodedColors: [String: String] = [:]
        for (role, color) in theme.overrides {
            encodedColors[role.rawValue] = color.hex
        }

        let payload = ThemeExportPayload(
            name: theme.name.trimmingCharacters(in: .whitespacesAndNewlines),
            appearance: theme.appearance,
            basePalette: basePaletteID,
            colors: encodedColors,
            landscape: theme.landscape
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        guard data.count <= maxPayloadBytes else { throw ThemeImportError.payloadTooLarge }
        return data
    }

    public static func validateAndPreview(
        data: Data,
        existingCustomThemes: [ThemeDefinition]
    ) -> Result<ThemeImportPreview, ThemeImportError> {
        guard data.count <= maxPayloadBytes else {
            return .failure(.payloadTooLarge)
        }
        guard !data.isEmpty else {
            return .failure(.invalidJSON("The theme file is empty."))
        }

        let parsedObject: Any
        do {
            parsedObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            return .failure(.invalidJSON(error.localizedDescription))
        }

        guard let root = parsedObject as? [String: Any] else {
            return .failure(.invalidJSON("Theme JSON must be an object at the top level."))
        }

        // Scan the entire parsed tree for unsafe string patterns before trusting any field.
        if let unsafeDetail = findUnsafeContent(in: root) {
            return .failure(.unsafeContentDetected(unsafeDetail))
        }

        // Validate schemaVersion first so future schema versions report unsupportedSchemaVersion clearly.
        guard let rawSchemaVersion = root["schemaVersion"] else {
            return .failure(.missingField("schemaVersion"))
        }
        guard let schemaVersion = exactInteger(from: rawSchemaVersion) else {
            return .failure(.invalidJSON("'schemaVersion' must be an integer."))
        }
        guard schemaVersion == 1 || schemaVersion == currentSchemaVersion else {
            return .failure(.unsupportedSchemaVersion(schemaVersion))
        }

        let allowedKeys = schemaVersion == 1 ? allowedTopLevelKeys : allowedTopLevelKeys.union(["landscape"])
        for key in root.keys.sorted() where !allowedKeys.contains(key) {
            return .failure(
                .unsafeContentDetected("Unexpected or disallowed top-level key '\(key)'.")
            )
        }

        var landscape: LandscapePalette?
        if schemaVersion == 2 {
            guard let raw = root["landscape"] else { return .failure(.missingField("landscape")) }
            guard let values = raw as? [String: Any] else {
                return .failure(.invalidJSON("Landscape colors must be an object."))
            }
            let roles = ["primary", "secondary", "peak", "forest"]
            for key in values.keys.sorted() where !roles.contains(key) {
                return .failure(.unknownColorRole("landscape.\(key)"))
            }
            func color(_ role: String) throws(ThemeImportError) -> HexColor {
                guard let value = values[role] else { throw .missingField("landscape.\(role)") }
                guard let string = value as? String, let color = HexColor(string) else {
                    throw .invalidColorValue(role: "landscape.\(role)", value: String(describing: value))
                }
                guard color.alpha == 1 else {
                    throw .invalidJSON("Landscape colors must be opaque. Remove transparency from ‘\(role)’.")
                }
                return color
            }
            do {
                landscape = try LandscapePalette(
                    primary: color("primary"), secondary: color("secondary"),
                    peak: color("peak"), forest: color("forest")
                )
            } catch {
                return .failure(error)
            }
        }

        guard let rawName = root["name"] else {
            return .failure(.missingField("name"))
        }
        guard let nameString = rawName as? String else {
            return .failure(.invalidName("Theme name must be a string."))
        }
        let trimmedName = nameString.trimmingCharacters(in: .whitespacesAndNewlines)
        if let problem = nameProblem(trimmedName) { return .failure(.invalidName(problem)) }

        guard let rawAppearance = root["appearance"] else {
            return .failure(.missingField("appearance"))
        }
        guard let appearanceString = rawAppearance as? String else {
            return .failure(.invalidAppearance("\(rawAppearance)"))
        }
        guard let appearance = ThemeAppearance(rawValue: appearanceString) else {
            return .failure(.invalidAppearance(appearanceString))
        }

        guard let rawBasePalette = root["basePalette"] else {
            return .failure(.missingField("basePalette"))
        }
        guard let basePaletteID = rawBasePalette as? String else {
            return .failure(.unknownBasePalette("\(rawBasePalette)"))
        }
        guard ThemeCatalog.builtInTheme(id: basePaletteID) != nil else {
            return .failure(.unknownBasePalette(basePaletteID))
        }

        guard let rawColors = root["colors"] else {
            return .failure(.missingField("colors"))
        }
        guard let colorsDict = rawColors as? [String: Any] else {
            return .failure(.invalidJSON("'colors' must be an object mapping color roles to hex color strings."))
        }

        var overrides: [ThemeColorRole: HexColor] = [:]
        for key in colorsDict.keys.sorted() {
            guard let role = ThemeColorRole(rawValue: key) else {
                return .failure(.unknownColorRole(key))
            }
            guard let valueString = colorsDict[key] as? String else {
                return .failure(.invalidColorValue(role: key, value: "\(colorsDict[key] ?? "null")"))
            }
            guard let hexColor = HexColor(valueString) else {
                return .failure(.invalidColorValue(role: key, value: valueString))
            }
            overrides[role] = hexColor
        }

        let existingNames = ThemeCatalog.builtInThemes.map(\.name) + existingCustomThemes.map(\.name)
        let normalizedExisting = Set(
            existingNames.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
        let hasDuplicateName = normalizedExisting.contains(trimmedName.lowercased())
        let suggestedName = hasDuplicateName
            ? ThemeCatalog.uniqueCustomName(basedOn: trimmedName, existingNames: existingNames)
            : trimmedName

        let importedTheme = ThemeDefinition(
            id: "custom-\(UUID().uuidString.lowercased())",
            name: trimmedName,
            appearance: appearance,
            group: .custom,
            basePaletteID: basePaletteID,
            overrides: overrides,
            landscape: landscape
        )

        let resolvedColors = ThemeCatalog.resolveColors(for: importedTheme)
        let contrastReport = resolvedColors.contrastReport()

        return .success(
            ThemeImportPreview(
                theme: importedTheme,
                resolvedColors: resolvedColors,
                contrastReport: contrastReport,
                hasDuplicateName: hasDuplicateName,
                suggestedName: suggestedName
            )
        )
    }

    // MARK: - Security & Type Helpers

    private static func exactInteger(from value: Any) -> Int? {
        guard let number = value as? NSNumber else {
            return nil
        }
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite, floor(doubleValue) == doubleValue else {
            return nil
        }
        guard doubleValue >= Double(Int.min), doubleValue <= Double(Int.max) else {
            return nil
        }
        return number.intValue
    }

    private static func findUnsafeContent(in value: Any) -> String? {
        if let string = value as? String {
            return unsafePatternMatch(in: string)
        }
        if let dict = value as? [String: Any] {
            for key in dict.keys.sorted() {
                if let keyMatch = unsafePatternMatch(in: key) {
                    return keyMatch
                }
                if let valueMatch = findUnsafeContent(in: dict[key] as Any) {
                    return valueMatch
                }
            }
            return nil
        }
        if let array = value as? [Any] {
            for element in array {
                if let match = findUnsafeContent(in: element) {
                    return match
                }
            }
            return nil
        }
        return nil
    }

    private static func unsafePattern(in string: String) -> String? {
        let lowered = string.lowercased()
        return unsafeSubstrings.first { lowered.contains($0) }
    }

    private static func unsafePatternMatch(in string: String) -> String? {
        unsafePattern(in: string).map { "Disallowed pattern '\($0)' found in theme data." }
    }
}
