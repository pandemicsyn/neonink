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

    // MARK: - Active Theme Resolution

    var effectiveAppearance: ThemeAppearance {
        if let livePreviewOverride {
            return livePreviewOverride.theme.appearance
        }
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
        return appearance.snapshot(for: effectiveAppearance)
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
        if appearance.mode == .system && livePreviewOverride == nil {
            reRenderPreservingAnchor()
        }
    }

    func setAppearanceMode(_ mode: AppearanceMode) {
        guard appearance.mode != mode || livePreviewOverride != nil else { return }
        livePreviewOverride = nil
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

    func updateTypography(_ update: (inout ReadingTypographySettings) -> Void) {
        var next = appearance.typography
        update(&next)
        guard next != appearance.typography else { return }
        appearance.typography = next
        livePreviewOverride?.typography = next
        saveImmediately()
        reRenderPreservingAnchor()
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
        appearance.customThemes.removeAll { $0.id == id }
        if appearance.selectedLightThemeID == id {
            appearance.selectedLightThemeID = ThemeCatalog.defaultThemeID(for: .light)
        }
        if appearance.selectedDarkThemeID == id {
            appearance.selectedDarkThemeID = ThemeCatalog.defaultThemeID(for: .dark)
        }
        saveImmediately()
        if effectiveAppearance == target.appearance {
            reRenderPreservingAnchor()
        }
    }

    func resetAppearanceToDefaultPair() {
        appearance.resetToDefaultPair()
        livePreviewOverride = nil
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
            typography: appearance.typography
        )
        reRenderPreservingAnchor()
    }

    func endLivePreview() {
        guard livePreviewOverride != nil else { return }
        livePreviewOverride = nil
        reRenderPreservingAnchor()
    }
}
