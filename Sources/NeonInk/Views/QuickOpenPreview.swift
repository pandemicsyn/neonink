import NeonInkCore
import NeonInkRendering
import SwiftUI

/// Borrow the reader override without putting temporary values in preferences.
@MainActor final class QuickOpenPreview {
    private var previous: ResolvedThemeSnapshot?
    private var displayed: ResolvedThemeSnapshot?

    /// Settings can update the type in an existing preview or take over
    /// with a different theme. Only undo the preview we still own.
    private func ownsPreview(in store: AppearanceStore) -> Bool {
        guard var displayed, let active = store.livePreviewOverride else { return false }
        displayed.typography = active.typography
        return displayed == active
    }

    func show(_ adjustment: QuickOpenAdjustment, in store: AppearanceStore) {
        if !ownsPreview(in: store) { previous = store.livePreviewOverride }
        var snapshot = store.activeThemeSnapshot
        switch adjustment {
        case let .size(size):
            snapshot.typography.fontSize = size
        case let .theme(theme):
            snapshot = ResolvedThemeSnapshot(theme: theme, colors: ThemeCatalog.resolveColors(for: theme),
                                             useExtendedPalette: store.appearance.isExtendedPaletteEnabled(for: theme.appearance),
                                             typography: store.currentTypography)
        }
        displayed = snapshot
        if store.livePreviewOverride != snapshot {
            store.livePreviewOverride = snapshot
            store.reRenderPreservingAnchor()
        }
    }

    func cancel(in store: AppearanceStore) {
        defer { previous = nil; displayed = nil }
        guard ownsPreview(in: store) else { return }
        previous?.typography = store.currentTypography
        guard previous != store.livePreviewOverride else { return }
        store.livePreviewOverride = previous
        store.reRenderPreservingAnchor()
    }

    func apply(_ adjustment: QuickOpenAdjustment, in store: AppearanceStore) {
        guard displayed != nil else { return }
        switch adjustment {
        case let .theme(theme):
            store.selectTheme(id: theme.id, for: theme.appearance)
            cancel(in: store)
        case let .size(size):
            if ownsPreview(in: store) {
                previous?.typography = store.currentTypography
                store.livePreviewOverride = previous
            }
            if !store.updateTypography({ $0.fontSize = size }) { store.reRenderPreservingAnchor() }
            self.displayed = nil
            previous = nil
        }
    }
}

struct QuickOpenPreviewPane: View {
    let store: AppearanceStore
    let adjustment: QuickOpenAdjustment
    let change: (QuickOpenAdjustment) -> Void
    let cancel: () -> Void
    let apply: () -> Void

    private var themes: [ThemeDefinition] { ThemeCatalog.builtInThemes + store.appearance.customThemes }

    private var applyTitle: LocalizedStringKey {
        switch adjustment {
        case .theme: "Use Theme"
        case .size: "Use Text Size"
        }
    }

    var body: some View {
        let snapshot = store.activeThemeSnapshot
        VStack(alignment: .leading, spacing: 18) {
            switch adjustment {
            case let .size(size):
                Text("Text Size").font(.headline)
                HStack {
                    Slider(value: Binding(get: { size }, set: { change(.size($0)) }), in: ReadingTypographySettings.fontSizeRange, step: 1) { Text("Text size") }
                        .labelsHidden().accessibilityValue("\(Int(size)) points")
                    Text("\(Int(size)) pt").monospacedDigit()
                }
            case let .theme(theme):
                HStack {
                    Text("Change Theme").font(.headline)
                    Spacer()
                    Picker("Theme", selection: Binding(get: { theme }, set: { change(.theme($0)) })) {
                        ForEach(themes) { Text($0.name).tag($0) }
                    }.labelsHidden().frame(maxWidth: 240, alignment: .trailing)
                }
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(themes) { option in
                                let colors = ThemeCatalog.resolveColors(for: option)
                                Button { change(.theme(option)) } label: {
                                    Text("Aa").font(.title2).foregroundStyle(colors.text.swiftUIColor)
                                        .containerRelativeFrame(.horizontal, count: min(themes.count, 11), spacing: 8)
                                        .frame(height: 44).background(colors.windowBackground.swiftUIColor, in: .rect(cornerRadius: 8))
                                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(option == theme ? snapshot.colors.accent.swiftUIColor : .secondary.opacity(0.3), lineWidth: option == theme ? 2 : 1))
                                }.buttonStyle(.plain).help(option.name).accessibilityLabel(option.name)
                                    .accessibilityAddTraits(option == theme ? .isSelected : [])
                            }
                        }
                    }.onChange(of: theme.id, initial: true) { _, id in proxy.scrollTo(id) }
                }
            }
            Text("The last light lingered on the water.")
                .font(Font(snapshot.typography.typeface.nsFont(size: snapshot.typography.fontSize, weight: .regular)))
                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                .background(snapshot.colors.listBackground.swiftUIColor, in: .rect(cornerRadius: 10))
            if case let .theme(theme) = adjustment, store.appearance.mode == .system {
                Text("Neon Ink will stay in \(theme.appearance.displayName). To follow your Mac again, choose System in Appearance settings.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("Press ← or → to preview").foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button(applyTitle, action: apply).keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }.padding(20)
            .focusable().focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
                let delta = key.key == .leftArrow ? -1 : 1
                switch adjustment {
                case let .theme(theme):
                    let next = M2KeyboardNavigation.movedIndex(current: themes.firstIndex(of: theme) ?? 0, delta: delta, count: themes.count)
                    change(.theme(themes[next]))
                case let .size(size):
                    let next = size + Double(delta)
                    if ReadingTypographySettings.fontSizeRange.contains(next) { change(.size(next)) }
                }
                return .handled
            }
    }
}
