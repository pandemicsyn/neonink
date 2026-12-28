import NeonInkCore
import NeonInkRendering
import SwiftUI

struct ThemePreviewCard: View {
    let theme: ThemeDefinition
    let colors: ThemePaletteColors
    let useExtendedPalette: Bool
    let isSelected: Bool
    let isPreviewing: Bool
    let onSelect: () -> Void
    let onPreview: () -> Void
    let onEdit: () -> Void
    let onDuplicate: () -> Void
    let onExport: () -> Void
    let onDelete: (() -> Void)?

    @State private var isHovered: Bool = false

    private var groupTagText: String {
        switch theme.group {
        case .defaultTheme: return "Default"
        case .builtIn: return "Built-in"
        case .custom: return "Custom"
        }
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Button(action: onSelect) {
                VStack(alignment: .leading, spacing: 3) {
                    ThemeMiniaturePage(colors: colors, useExtendedPalette: useExtendedPalette, isPreviewing: isPreviewing)
                        .frame(height: 74)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(
                                    isSelected
                                        ? colors.accent.swiftUIColor
                                        : (isHovered ? colors.accent.swiftUIColor.opacity(0.6) : colors.border.swiftUIColor),
                                    lineWidth: isSelected ? 2.5 : 1
                                )
                        )
                        .overlay(alignment: .topTrailing) {
                            if isSelected {
                                ZStack {
                                    Circle()
                                        .fill(colors.accent.swiftUIColor)
                                        .frame(width: 20, height: 20)
                                        .shadow(color: .black.opacity(0.22), radius: 2, y: 1)
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(colors.readerAccentInk().swiftUIColor)
                                }
                                .padding(6)
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if isPreviewing {
                                HStack(spacing: 3) {
                                    Image(systemName: "eye.fill")
                                        .font(.system(size: 8, weight: .semibold))
                                    Text("Preview")
                                        .font(.system(size: 8.5, weight: .semibold))
                                }
                                .foregroundStyle(colors.readerAccentInk(opacity: 0.95).swiftUIColor)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2.5)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(colors.accent.swiftUIColor.opacity(0.95))
                                )
                                .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                                .padding(6)
                            }
                        }
                        .shadow(
                            color: .black.opacity(isSelected ? 0.14 : (isHovered ? 0.10 : 0.05)),
                            radius: isSelected ? 5 : 3,
                            y: isSelected ? 2 : 1
                        )

                    HStack(alignment: .center, spacing: 6) {
                        Text(theme.name)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        Color.clear.frame(width: 20, height: 17)
                    }
                    .frame(maxWidth: .infinity)
                }
                .padding(2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(theme.name) · \(theme.appearance.displayName)")
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(theme.name), \(theme.appearance.displayName) theme")
            .accessibilityValue(isPreviewing ? "Previewing" : "")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : [.isButton])
            .accessibilityHint("Applies \(theme.name) for \(theme.appearance.displayName.lowercased()) mode.")
            .contextMenu { actions }
            Menu {
                actions
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Actions for \(theme.name)")
            .help("\(theme.name) · \(groupTagText)")
        }
    }

    @ViewBuilder
    private var actions: some View {
        Text("\(groupTagText) · \(theme.appearance.displayName)")
        Button("Select", action: onSelect)
        Button(isPreviewing ? "Stop Previewing" : "Preview in Reader", action: onPreview)

        Divider()

        Button(theme.isBuiltIn ? "Customize Copy…" : "Edit…", action: onEdit)
        Button("Duplicate", action: onDuplicate)
        Button("Export JSON…", action: onExport)

        if let onDelete {
            Divider()
            Button("Delete", role: .destructive, action: onDelete)
        }
    }
}

struct ThemeAppearanceBadge: View {
    let appearance: ThemeAppearance

    var body: some View {
        Label(
            appearance.displayName,
            systemImage: appearance == .light ? "sun.max.fill" : "moon.stars.fill"
        )
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(0.07))
        )
    }
}

struct ThemeMiniaturePage: View {
    let colors: ThemePaletteColors
    let useExtendedPalette: Bool
    let isPreviewing: Bool

    private var headingColor: Color {
        (useExtendedPalette ? colors.heading1 : colors.text).swiftUIColor
    }

    var body: some View {
        HStack(spacing: 0) {
            miniSidebar
            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(width: 1)
            miniReaderSurface
        }
        .background(colors.windowBackground.swiftUIColor)
    }

    private var miniSidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3) {
                Circle()
                    .fill(colors.accent.swiftUIColor)
                    .frame(width: 5, height: 5)
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(colors.text.swiftUIColor.opacity(0.75))
                    .frame(width: 16, height: 3.5)
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 3.5)
            .background(
                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                    .fill(colors.selection.swiftUIColor)
            )

            RoundedRectangle(cornerRadius: 1.5)
                .fill(colors.mutedText.swiftUIColor.opacity(0.65))
                .frame(width: 22, height: 3)
                .padding(.horizontal, 4)

            RoundedRectangle(cornerRadius: 1.5)
                .fill(colors.mutedText.swiftUIColor.opacity(0.45))
                .frame(width: 18, height: 3)
                .padding(.horizontal, 4)

            RoundedRectangle(cornerRadius: 1.5)
                .fill(colors.mutedText.swiftUIColor.opacity(0.45))
                .frame(width: 20, height: 3)
                .padding(.horizontal, 4)

            Spacer(minLength: 0)
        }
        .padding(.top, 9)
        .padding(.horizontal, 4)
        .frame(width: 34)
        .frame(maxHeight: .infinity)
        .background(colors.sidebarBackground.swiftUIColor)
    }

    private var miniReaderSurface: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Field Notes")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(headingColor)
                .lineLimit(1)

            let link = Text("trail map").foregroundStyle(colors.readerLink(useExtendedPalette: useExtendedPalette).swiftUIColor).underline()
            Text("See the \(link)")
                .font(.system(size: 9))
                .foregroundStyle(colors.text.swiftUIColor)
                .lineLimit(1)

            Spacer(minLength: 0)
            if !isPreviewing {
                HStack(spacing: 5) {
                    swatch(colors.accent)
                    swatch(useExtendedPalette ? colors.heading3 : colors.link)
                    swatch(useExtendedPalette ? colors.syntaxString : colors.blockquoteBar)
                    swatch(useExtendedPalette ? colors.syntaxCall : colors.inlineCodeText)
                    swatch(colors.codeText)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(colors.readerBackground.swiftUIColor)
    }

    private func swatch(_ color: HexColor) -> some View {
        Circle()
            .fill(color.swiftUIColor)
            .frame(width: 10, height: 10)
            .overlay(Circle().strokeBorder(colors.border.swiftUIColor.opacity(0.5), lineWidth: 0.5))
    }
}
