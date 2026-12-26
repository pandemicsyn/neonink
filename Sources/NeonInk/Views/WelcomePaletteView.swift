import NeonInkCore
import NeonInkRendering
import SwiftUI

struct WelcomePaletteView: View {
    let store: AppStore
    @Binding var selection: Int

    static func preview(_ selection: Int, in store: AppStore) -> ResolvedThemeSnapshot {
        guard selection > 0 else { return store.activeThemeSnapshot }
        let theme = themes[selection - 1]
        return ResolvedThemeSnapshot(
            theme: theme,
            colors: ThemeCatalog.resolveColors(for: theme),
            useExtendedPalette: store.appearance.isExtendedPaletteEnabled(for: theme.appearance),
            typography: store.appearance.typography
        )
    }

    static func apply(_ selection: Int, to store: AppStore) {
        guard selection > 0 else { return }
        let theme = themes[selection - 1]
        store.themes.selectTheme(id: theme.id, for: theme.appearance)
    }

    static let themes = ["neon", "aurora", "porcelain", "silver"].compactMap { ThemeCatalog.builtInTheme(id: $0) }

    var body: some View {
        let colors = Self.preview(selection, in: store).colors
        VStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Chasing the aurora")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityAddTraits(.isHeader)
                Text("We switched off the headlamps at the edge of the lake. For a while the only light came from a cabin across the water.")
                    .font(.system(size: 15))
                    .lineSpacing(3)
                    .foregroundStyle(colors.text.swiftUIColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 15)
            .background(colors.readerBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.25), radius: 10, y: 4)

            HStack(spacing: 6) {
                ForEach(0...Self.themes.count, id: \.self) { index in
                    let theme = index == 0 ? nil : Self.themes[index - 1]
                    let selected = selection == index
                    Button {
                        selection = index
                    } label: {
                        HStack(spacing: 5) {
                            if let theme {
                                Circle()
                                    .fill(ThemeCatalog.resolveColors(for: theme).accent.swiftUIColor)
                                    .frame(width: 11, height: 11)
                            }
                            Text(theme?.name ?? (store.appearance.mode == .system ? "System" : "Current"))
                                .font(.body.weight(.medium))
                        }
                        .fixedSize()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .frame(height: 32)
                        .background(.black.opacity(0.55), in: Capsule())
                        .overlay(Capsule().stroke(.white.opacity(selected ? 1 : 0.3), lineWidth: selected ? 2 : 1))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
        }
        .frame(maxWidth: 460)
    }
}
