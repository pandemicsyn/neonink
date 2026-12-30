import Foundation
import NeonInkCore
import NeonInkRendering
import Observation
import SwiftUI

@MainActor @Observable final class AppearanceStore {
    @ObservationIgnored var saveImmediately: () -> Void = {}
    @ObservationIgnored var reRenderPreservingAnchor: () -> Void = {}
    let banners: BannerStore

    init(appearance: AppearancePreferences = .default, banners: BannerStore = BannerStore()) {
        self.appearance = appearance
        self.banners = banners
    }

    var appearance: AppearancePreferences
    var systemColorScheme: ThemeAppearance = .light
    var livePreviewOverride: ResolvedThemeSnapshot?
    /// Kept apart from `appearance`, so ending it reveals the usual view again.
    var readingSession: QuickOpenReadingSession?

    // MARK: - Active Theme Resolution

    var effectiveAppearance: ThemeAppearance {
        if let livePreviewOverride {
            return livePreviewOverride.theme.appearance
        }
        return readingTheme?.appearance ?? usualAppearance
    }

    private var usualAppearance: ThemeAppearance {
        switch appearance.mode {
        case .system: return systemColorScheme
        case .light: return .light
        case .dark: return .dark
        }
    }

    var activeThemeSnapshot: ResolvedThemeSnapshot {
        if let livePreviewOverride {
            return livePreviewOverride
        }
        guard readingSession != nil else { return usualThemeSnapshot }
        let theme = readingTheme ?? appearance.resolvedTheme(for: usualAppearance)
        return ResolvedThemeSnapshot(
            theme: theme,
            colors: ThemeCatalog.resolveColors(for: theme),
            useExtendedPalette: appearance.isExtendedPaletteEnabled(for: theme.appearance),
            typography: currentTypography
        )
    }

    /// Settings and separate Markdown windows keep the usual view during a reading session.
    var usualThemeSnapshot: ResolvedThemeSnapshot {
        if readingSession == nil, let livePreviewOverride { return livePreviewOverride }
        return appearance.snapshot(for: usualAppearance)
    }

    var usualColorScheme: ColorScheme {
        usualThemeSnapshot.theme.appearance == .dark ? .dark : .light
    }

    private var readingTheme: ThemeDefinition? {
        readingSession?.theme(customThemes: appearance.customThemes)
    }

    /// The saved type settings with any temporary reading choices applied.
    var currentTypography: ReadingTypographySettings {
        readingSession?.typography(over: appearance.typography) ?? appearance.typography
    }

    var activeColors: ThemePaletteColors {
        activeThemeSnapshot.colors
    }

    /// Keep native controls and rendered content on the same resolved appearance.
    var preferredSwiftUIColorScheme: ColorScheme {
        effectiveAppearance == .dark ? .dark : .light
    }

    // MARK: - Appearance & Theme Actions

    func updateSystemColorScheme(_ scheme: ThemeAppearance) {
        guard systemColorScheme != scheme else { return }
        systemColorScheme = scheme
        if appearance.mode == .system && livePreviewOverride == nil && readingTheme == nil {
            reRenderPreservingAnchor()
        }
    }

    func setAppearanceMode(_ mode: AppearanceMode) {
        guard appearance.mode != mode || livePreviewOverride != nil || readingTheme != nil else { return }
        livePreviewOverride = nil
        readingSession?.themeID = nil
        appearance.mode = mode
        saveImmediately()
        reRenderPreservingAnchor()
    }

    func selectTheme(id: String, for targetAppearance: ThemeAppearance) {
        guard let theme = ThemeCatalog.themes(for: targetAppearance, customThemes: appearance.customThemes)
            .first(where: { $0.id == id }) else { return }
        activateTheme(theme)
        saveImmediately()
        reRenderPreservingAnchor()
    }

    /// A direct choice should appear immediately, even when macOS is on the
    /// opposite side of the pair. Keep the other side for the next mode change.
    private func activateTheme(_ theme: ThemeDefinition) {
        livePreviewOverride = nil
        readingSession?.themeID = nil
        switch theme.appearance {
        case .light:
            appearance.selectedLightThemeID = theme.id
            appearance.mode = .light
        case .dark:
            appearance.selectedDarkThemeID = theme.id
            appearance.mode = .dark
        }
    }

    func setExtendedPalette(_ enabled: Bool, for targetAppearance: ThemeAppearance) {
        switch targetAppearance {
        case .light:
            appearance.useExtendedLightPalette = enabled
        case .dark:
            appearance.useExtendedDarkPalette = enabled
        }
        saveImmediately()
        if effectiveAppearance == targetAppearance && livePreviewOverride == nil {
            reRenderPreservingAnchor()
        }
    }

    /// A direct choice also replaces that part of a temporary reading setup.
    /// Returns false when nothing on screen or on disk needed to change.
    @discardableResult
    func updateTypography(_ update: (inout ReadingTypographySettings) -> Void) -> Bool {
        var next = appearance.typography
        update(&next)
        let shown = currentTypography
        var requested = shown
        update(&requested)
        if requested.fontSize != shown.fontSize { readingSession?.fontSize = nil }
        if requested.typeface != shown.typeface { readingSession?.typeface = nil }
        let saves = next != appearance.typography
        guard saves || shown != currentTypography else { return false }
        appearance.typography = next
        livePreviewOverride?.typography = currentTypography
        if saves { saveImmediately() }
        reRenderPreservingAnchor()
        return true
    }

    func saveCustomTheme(_ theme: ThemeDefinition, selectImmediately: Bool = true) {
        var custom = theme
        custom.group = .custom
        if let idx = appearance.customThemes.firstIndex(where: { $0.id == custom.id }) {
            appearance.customThemes[idx] = custom
        } else {
            appearance.customThemes.append(custom)
        }
        if selectImmediately { activateTheme(custom) }
        saveImmediately()
        if effectiveAppearance == custom.appearance && livePreviewOverride == nil {
            reRenderPreservingAnchor()
        }
    }

    /// Doesn't save, so the theme editor can still cancel.
    func makeCustomCopy(of source: ThemeDefinition) -> ThemeDefinition {
        let existingNames = ThemeCatalog.themes(for: source.appearance, customThemes: appearance.customThemes).map(\.name)
        let newName = ThemeCatalog.uniqueCustomName(basedOn: source.name, existingNames: existingNames)
        return ThemeDefinition(
            id: "custom-\(UUID().uuidString.lowercased())",
            name: newName,
            appearance: source.appearance,
            group: .custom,
            basePaletteID: source.isBuiltIn ? source.id : source.basePaletteID,
            overrides: source.overrides,
            landscape: source.landscape
        )
    }

    func duplicateTheme(_ source: ThemeDefinition) -> ThemeDefinition {
        let copy = makeCustomCopy(of: source)
        saveCustomTheme(copy, selectImmediately: false)
        return copy
    }

    func deleteCustomTheme(id: String) {
        guard let target = appearance.customThemes.first(where: { $0.id == id }) else { return }
        let shown = activeThemeSnapshot
        appearance.customThemes.removeAll { $0.id == id }
        if appearance.selectedLightThemeID == id {
            appearance.selectedLightThemeID = ThemeCatalog.defaultThemeID(for: .light)
        }
        if appearance.selectedDarkThemeID == id {
            appearance.selectedDarkThemeID = ThemeCatalog.defaultThemeID(for: .dark)
        }
        saveImmediately()
        if effectiveAppearance == target.appearance || activeThemeSnapshot != shown {
            reRenderPreservingAnchor()
        }
    }

    func resetAppearanceToDefaultPair() {
        appearance.resetToDefaultPair()
        livePreviewOverride = nil
        readingSession?.themeID = nil
        saveImmediately()
        reRenderPreservingAnchor()
        banners.showBanner("Restored default theme pair (Paper / Midnight, System).", kind: .info)
    }

    func beginLivePreview(theme: ThemeDefinition, useExtendedPalette: Bool) {
        let colors = ThemeCatalog.resolveColors(for: theme)
        livePreviewOverride = ResolvedThemeSnapshot(
            theme: theme,
            colors: colors,
            useExtendedPalette: useExtendedPalette,
            typography: currentTypography
        )
        reRenderPreservingAnchor()
    }

    func endLivePreview() {
        guard livePreviewOverride != nil else { return }
        livePreviewOverride = nil
        reRenderPreservingAnchor()
    }
}
