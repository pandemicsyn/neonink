import NeonInkCore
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

    private var headingColor: Color {
        (useExtendedPalette ? colors.heading1 : colors.text).swiftUIColor
    }

    private var fourthSwatchColor: Color {
        (useExtendedPalette ? colors.heading2 : colors.blockquoteBar).swiftUIColor
    }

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
                VStack(alignment: .leading, spacing: 6) {
                    miniaturePage
                        .frame(width: 176, height: 112)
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
                                        .foregroundStyle(colors.accent.contrastingText.swiftUIColor)
                                }
                                .padding(6)
                            }
                        }
                        .overlay(alignment: .topLeading) {
                            if isPreviewing {
                                HStack(spacing: 3) {
                                    Image(systemName: "eye.fill")
                                        .font(.system(size: 8, weight: .semibold))
                                    Text("Preview")
                                        .font(.system(size: 8.5, weight: .semibold))
                                }
                                .foregroundStyle(colors.accent.contrastingText.swiftUIColor)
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

                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(theme.name)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        Color.clear.frame(width: 20, height: 18)
                    }
                    .frame(width: 176)
                }
                .padding(2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable(true)
            .onHover { hovering in
                withAnimation(.easeInOut(duration: 0.12)) {
                    isHovered = hovering
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(theme.name), \(theme.appearance.displayName) theme, \(isSelected ? "selected" : "not selected")")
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
        Button("Select") {
            onSelect()
        }

        Button(isPreviewing ? "Stop Previewing" : "Preview on Current Document") {
            onPreview()
        }

        Divider()

        Button(theme.isBuiltIn ? "Customize Copy…" : "Edit…") {
            onEdit()
        }

        Button("Duplicate") {
            onDuplicate()
        }

        Button("Export JSON…") {
            onExport()
        }

        if let onDelete {
            Divider()
            Button("Delete", role: .destructive) {
                onDelete()
            }
        }
    }

    private var miniaturePage: some View {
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
        .frame(width: 36)
        .frame(maxHeight: .infinity)
        .background(colors.sidebarBackground.swiftUIColor)
    }

    private var miniReaderSurface: some View {
        VStack(alignment: .leading, spacing: 5) {
            // Miniature heading
            Text("Field Notes")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(headingColor)
                .lineLimit(1)

            // Body text + underlined link
            miniBodyText
                .font(.system(size: 8.5, weight: .regular))
                .lineSpacing(1.5)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            // Inline code pill + subtle blockquote bar
            HStack(spacing: 5) {
                Text("render()")
                    .font(.system(size: 7.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(colors.inlineCodeText.swiftUIColor)
                    .padding(.horizontal, 4.5)
                    .padding(.vertical, 1.5)
                    .background(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(colors.inlineCodeBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .strokeBorder(colors.border.swiftUIColor.opacity(0.6), lineWidth: 0.5)
                    )

                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill((useExtendedPalette ? colors.blockquoteBar : colors.accent).swiftUIColor)
                        .frame(width: 2, height: 9)
                    RoundedRectangle(cornerRadius: 1.5)
                        .fill(colors.mutedText.swiftUIColor.opacity(0.55))
                        .frame(width: 34, height: 3)
                }
            }

            Spacer(minLength: 0)

            // Bottom row of 4 color swatches: accent, link, codeBackground, heading2/blockquoteBar
            HStack(spacing: 5) {
                colorSwatch(colors.accent.swiftUIColor, innerDot: nil)
                colorSwatch(colors.link.swiftUIColor, innerDot: nil)
                colorSwatch(colors.codeBackground.swiftUIColor, innerDot: colors.codeText.swiftUIColor)
                colorSwatch(fourthSwatchColor, innerDot: nil)
                Spacer(minLength: 0)
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(colors.readerBackground.swiftUIColor)
    }

    private var miniBodyText: Text {
        let lead = Text("Crisp prose with ")
            .foregroundStyle(colors.text.swiftUIColor)
        let link = Text("linked docs")
            .foregroundStyle(colors.link.swiftUIColor)
            .underline(true, color: colors.link.swiftUIColor)
        let tail = Text(" ready to scan.")
            .foregroundStyle(colors.text.swiftUIColor)
        return Text("\(lead)\(link)\(tail)")
    }

    private func colorSwatch(_ fill: Color, innerDot: Color?) -> some View {
        ZStack {
            Circle()
                .fill(fill)
                .frame(width: 11, height: 11)
            if let innerDot {
                Circle()
                    .fill(innerDot)
                    .frame(width: 3.5, height: 3.5)
            }
        }
        .overlay(
            Circle()
                .strokeBorder(colors.border.swiftUIColor, lineWidth: 0.75)
        )
    }
}
