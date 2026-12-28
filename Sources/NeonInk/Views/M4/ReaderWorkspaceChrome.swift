import NeonInkCore
import NeonInkRendering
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
            .help("Open the Markdown editor to review or restore your unsaved changes (⌥⌘E)")
            .accessibilityLabel("Review unsaved changes in Markdown editor")
            .accessibilityHint("Opens the editor where you can restore or discard the changes")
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
    let document: ReviewDocumentContext?
    let canResearch: Bool
    let previewText: String
    let isCompact: Bool
    let colors: ThemePaletteColors
    let onAction: (PassageActionIntent) -> Void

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

            PassageActions(document: document, canResearch: canResearch, onAction: onAction)
                .layoutPriority(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(colors.windowBackground.swiftUIColor)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("reader.passageCapture.bar")
    }
}

struct PassageActions: View {
    let document: ReviewDocumentContext?
    let canResearch: Bool
    let onAction: (PassageActionIntent) -> Void

    var body: some View {
        // Keep Research named even in the narrow Review rail.
        ViewThatFits(in: .horizontal) {
            actions(annotations.labelStyle(.titleAndIcon))
            actions(annotations.labelStyle(.iconOnly))
        }
    }

    private func actions(_ passageActions: some View) -> some View {
        HStack(spacing: 6) {
            if canResearch {
                Button("Research", systemImage: PassageResearch.symbol) { onAction(.research) }
                    .labelStyle(.titleAndIcon)
                    .help("Research Selection (⌃⌘R)").accessibilityLabel("Research Selection")
            }
            passageActions
        }.controlSize(.small).fixedSize()
    }

    var canNote: Bool { document?.canCreatePrivateNote == true }
    var canComment: Bool { document?.canCreateSharedComment == true }

    var noteHelp: String {
        document?.availability.bannerMessage ?? "Private notes and highlights aren’t available in this view."
    }

    var commentHelp: String {
        if canComment { return "Write a comment for agents" }
        return document?.availability.bannerMessage ?? "Shared comments aren’t available in this view."
    }

    private var annotations: some View {
        HStack(spacing: 6) {
            Button("Highlight", systemImage: "highlighter") { onAction(.highlight) }
                .disabled(!canNote).help(canNote ? "Save a private highlight (⇧⌘H)" : noteHelp).accessibilityLabel("Private Highlight")
            Button("Note", systemImage: "lock") { onAction(.privateNote) }
                .disabled(!canNote).help(canNote ? "Add a private note (⌥⌘N)" : noteHelp).accessibilityLabel("Private Note")
            Button("Comment", systemImage: "bubble.left") { onAction(.sharedComment) }
                .disabled(!canComment).help(commentHelp).accessibilityLabel("Shared Comment")
        }.controlSize(.small).fixedSize()
    }
}
