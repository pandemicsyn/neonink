import NeonInkCore
import SwiftUI

/// Quiet reader-mode banner alerting the user that an unsaved recoverable draft exists
/// for the current Markdown document without mutating disk content or auto-recovering.
struct ReaderRecoverableDraftBanner: View {
    let colors: ThemePaletteColors
    let isCompact: Bool
    let onResumeEditing: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(colors.accent.swiftUIColor)
                .accessibilityHidden(true)

            if isCompact {
                Text(ReaderWorkspaceCopy.recoverableDraftTitle)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)
            } else {
                HStack(spacing: 6) {
                    Text(ReaderWorkspaceCopy.recoverableDraftTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1)

                    Text("·")
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .accessibilityHidden(true)

                    Text(ReaderWorkspaceCopy.recoverableDraftDetail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            Button(action: onResumeEditing) {
                Label(ReaderWorkspaceCopy.recoverableDraftActionTitle, systemImage: "pencil")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(colors.accent.swiftUIColor.opacity(0.14))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(colors.accent.swiftUIColor.opacity(0.38), lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help("Open the Markdown editor to review or recover your unsaved draft (⌥⌘E)")
            .accessibilityLabel("Review unsaved draft in Markdown editor")
            .accessibilityHint("Opens the source editor where you can choose to recover or discard the draft")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(colors.accent.swiftUIColor.opacity(0.10))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.recoverableDraft.banner")
    }
}

/// Quiet bottom strip inside the reader column for capturing the active passage selection
/// into the Review inspector without shifting the document viewport or auto-sharing feedback.
struct ReaderPassageCaptureBar: View {
    let previewText: String
    let isCompact: Bool
    let colors: ThemePaletteColors
    let onCapturePassage: () -> Void

    var body: some View {
        let boundedPreview = ReaderWorkspaceCopy.boundedSelectionPreview(
            previewText,
            maxCharacters: isCompact ? 64 : 110
        )

        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "text.quote")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityHidden(true)

                Text(boundedPreview)
                    .font(.system(size: 11.5))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Selected passage: \(boundedPreview)")

            Button(action: onCapturePassage) {
                Label(
                    isCompact ? "Review" : "Annotate in Review",
                    systemImage: "text.bubble"
                )
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(colors.accent.swiftUIColor)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(colors.accent.swiftUIColor.opacity(0.14))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(colors.accent.swiftUIColor.opacity(0.38), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(ReaderWorkspaceCopy.passageCaptureHelp)
            .accessibilityIdentifier("reader.passageCapture.button")
            .accessibilityLabel("Annotate selected passage in Review")
            .accessibilityHint(ReaderWorkspaceCopy.passageCaptureAccessibilityHint)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(colors.windowBackground.swiftUIColor)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.passageCapture.bar")
    }
}
