import Foundation
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct ReviewDraftContent<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

extension View {
    @ViewBuilder
    func reviewSubmitShortcut(when focused: Bool) -> some View {
        if focused {
            keyboardShortcut(.return, modifiers: [.command, .shift])
        } else {
            self
        }
    }
}

struct ReviewInspectorPalette {
    let colors: ThemePaletteColors

    var isDarkSurface: Bool {
        colors.sidebarBackground.relativeLuminance < 0.35
    }

    var accentForeground: Color {
        colors.accent.contrastingText.swiftUIColor
    }

    var approved: Color {
        isDarkSurface
            ? Color(.sRGB, red: 0.38, green: 0.82, blue: 0.52, opacity: 1)
            : Color(.sRGB, red: 0.08, green: 0.41, blue: 0.20, opacity: 1)
    }

    var warning: Color {
        colors.sidebarBackground.warningText.swiftUIColor
    }

    var destructive: Color {
        isDarkSurface
            ? Color(.sRGB, red: 0.96, green: 0.45, blue: 0.42, opacity: 1)
            : Color(.sRGB, red: 0.76, green: 0.18, blue: 0.16, opacity: 1)
    }

    var destructiveButtonFill: Color {
        isDarkSurface
            ? Color(.sRGB, red: 0.80, green: 0.22, blue: 0.20, opacity: 1)
            : Color(.sRGB, red: 0.74, green: 0.16, blue: 0.14, opacity: 1)
    }
}

struct ReviewAnchorBadge: View {
    let label: String
    let tint: Color

    var body: some View {
        Text(label)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                Capsule()
                    .fill(tint.opacity(0.14))
            )
    }
}

struct ReviewQuoteLinkRow: View {
    let quote: String
    let anchorStatus: ReviewAnchorStatus
    let barColor: Color
    let canNavigate: Bool
    let colors: ThemePaletteColors
    let onNavigate: () -> Void

    @State private var isHovered = false

    private var boundedQuote: String {
        ReviewInspectorPresentation.boundedQuote(quote, maxCharacters: 180)
    }

    var body: some View {
        Button {
            if canNavigate {
                onNavigate()
            }
        } label: {
            HStack(alignment: .top, spacing: 7) {
                RoundedRectangle(cornerRadius: 1)
                    .fill(barColor)
                    .frame(width: 2)
                    .accessibilityHidden(true)

                Text(boundedQuote)
                    .font(.caption)
                    .foregroundStyle(
                        anchorStatus.isMissing
                            ? colors.mutedText.swiftUIColor
                            : colors.blockquoteText.swiftUIColor
                    )
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if canNavigate {
                    Image(systemName: "arrow.up.right")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(
                            isHovered
                                ? colors.accent.swiftUIColor
                                : colors.mutedText.swiftUIColor.opacity(0.65)
                        )
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                }
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canNavigate)
        .onHover { hovering in
            isHovered = hovering
        }
        .help(
            canNavigate
                ? "Jump to quoted passage in document"
                : "Quoted passage is missing in this revision"
        )
        .accessibilityLabel("Quoted passage: \(boundedQuote)")
        .accessibilityHint(
            canNavigate
                ? "Navigates to this passage in the reader"
                : "Cannot navigate until reattached to a passage"
        )
    }
}

struct ReviewAnchorWarningBar: View {
    let status: ReviewAnchorStatus
    let canReattach: Bool
    let tint: Color
    let colors: ThemePaletteColors
    let onReattach: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 6) {
            Image(systemName: "exclamationmark.triangle")
                .font(.caption2)
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            Text(status.detailMessage ?? "Passage needs reattachment.")
                .font(.caption2)
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            if canReattach {
                Button("Reattach…", action: onReattach)
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                    .fixedSize()
                    .accessibilityHint("Choose a new text selection to reattach this annotation")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(tint.opacity(0.10))
        )
    }
}

struct ReviewReattachStrip: View {
    let kindLabel: String
    let activeSelection: ReviewSelectionContext?
    let canConfirm: Bool
    let isInFlight: Bool
    let colors: ThemePaletteColors
    let palette: ReviewInspectorPalette
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Reattach \(kindLabel) to current selection")
                .font(.caption.weight(.semibold))
                .foregroundStyle(colors.text.swiftUIColor)

            if let selection = activeSelection {
                let preview = ReviewInspectorPresentation.boundedQuote(selection.quote, maxCharacters: 140)
                Text("“\(preview)”")
                    .font(.caption2)
                    .foregroundStyle(colors.blockquoteText.swiftUIColor)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Select a passage in the document, then confirm here.")
                    .font(.caption2)
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("Cancel", action: onCancel)
                    .buttonStyle(.plain)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .disabled(isInFlight)

                Spacer(minLength: 4)

                Button(action: onConfirm) {
                    HStack(spacing: 4) {
                        if isInFlight {
                            ProgressView()
                                .controlSize(.mini)
                        }
                        Text(isInFlight ? "Reattaching…" : "Attach Here")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(
                        canConfirm
                            ? palette.accentForeground
                            : colors.mutedText.swiftUIColor.opacity(0.55)
                    )
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(canConfirm ? colors.accent.swiftUIColor : colors.windowBackground.swiftUIColor)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(canConfirm ? Color.clear : colors.border.swiftUIColor, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canConfirm)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(colors.windowBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(palette.warning.opacity(0.45), lineWidth: 1)
        )
    }
}

struct ReviewDeleteConfirmationStrip: View {
    let prompt: String
    let isInFlight: Bool
    let canConfirm: Bool
    let colors: ThemePaletteColors
    let palette: ReviewInspectorPalette
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(prompt)
                .font(.caption)
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            Button("Cancel", action: onCancel)
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .disabled(isInFlight)

            Button(action: onConfirm) {
                HStack(spacing: 4) {
                    if isInFlight {
                        ProgressView()
                            .controlSize(.mini)
                    }
                    Text(isInFlight ? "Deleting…" : "Delete")
                        .font(.caption.weight(.semibold))
                }
                .foregroundStyle(Color.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(palette.destructiveButtonFill.opacity(canConfirm ? 1.0 : 0.45))
                )
            }
            .buttonStyle(.plain)
            .disabled(!canConfirm)
            .accessibilityLabel("Confirm delete")
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(palette.destructive.opacity(0.10))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(palette.destructive.opacity(0.35), lineWidth: 1)
        )
    }
}

struct ReviewInlineTextEditor: View {
    @Binding var text: String
    let placeholder: String
    let accessibilityLabel: String
    let isDisabled: Bool
    let colors: ThemePaletteColors
    @Binding var isFocused: Bool

    @FocusState private var fieldFocused: Bool
    @AccessibilityFocusState(for: .voiceOver) private var voiceOverFocused: Bool

    private var shouldFocus: Bool { isFocused && !isDisabled }

    private func setEditorFocus(_ focused: Bool) {
        fieldFocused = focused
        voiceOverFocused = focused
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            if text.isEmpty {
                Text(placeholder)
                    .font(.callout)
                    .foregroundStyle(colors.mutedText.swiftUIColor.opacity(0.75))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }

            TextEditor(text: $text)
                .font(.callout)
                .foregroundStyle(colors.text.swiftUIColor)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, 2)
                .padding(.vertical, 2)
                .frame(minHeight: 58, maxHeight: 112)
                .disabled(isDisabled)
                .focused($fieldFocused)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityFocused($voiceOverFocused)
        }
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(colors.windowBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(
                    fieldFocused
                        ? colors.accent.swiftUIColor.opacity(0.85)
                        : colors.border.swiftUIColor,
                    lineWidth: fieldFocused ? 1.5 : 1
                )
        )
        .task(id: shouldFocus) {
            if shouldFocus {
                // Let AppKit remove the button that opened this editor first.
                await Task.yield()
            }
            // A replacement task or onDisappear owns focus after cancellation.
            guard !Task.isCancelled else { return }
            setEditorFocus(shouldFocus)
        }
        .onDisappear { setEditorFocus(false) }
        .onChange(of: fieldFocused) { _, current in
            // Keep a pending request when AppKit resigns focus during a save.
            if !isDisabled, isFocused != current {
                isFocused = current
            }
        }
    }
}

struct ReviewInlineBanner: View {
    let systemImage: String
    let message: String
    let tint: Color
    let colors: ThemePaletteColors
    var compact: Bool = false
    let onDismiss: (() -> Void)?

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: systemImage)
                .font(.caption)
                .foregroundStyle(tint)
                .padding(.top, 1)
                .accessibilityHidden(true)

            Text(message)
                .font(.caption)
                .foregroundStyle(colors.text.swiftUIColor)
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 4)

            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss error")
            }
        }
        .padding(.horizontal, compact ? 8 : 12)
        .padding(.vertical, compact ? 6 : 8)
        .background {
            if compact {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(tint.opacity(0.12))
            } else {
                tint.opacity(0.11)
            }
        }
    }
}
