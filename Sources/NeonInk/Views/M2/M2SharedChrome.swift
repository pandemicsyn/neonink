import NeonInkCore
import NeonInkRendering
import SwiftUI

// MARK: - Shared Themed Chrome Helpers for M2 Presentation Components

struct M2KeyHint: View {
    let key: String
    let label: String
    let colors: ThemePaletteColors

    var body: some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(colors.text.swiftUIColor)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(colors.windowBackground.swiftUIColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(colors.border.swiftUIColor, lineWidth: 1)
                )
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(colors.mutedText.swiftUIColor)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(label), key \(key)")
    }
}

struct M2EmptyStateView<Actions: View>: View {
    let systemImage: String
    let tint: Color?
    let title: String
    let message: String
    let colors: ThemePaletteColors
    let maxMessageWidth: CGFloat
    @ViewBuilder let actions: () -> Actions

    init(
        systemImage: String,
        tint: Color? = nil,
        title: String,
        message: String,
        colors: ThemePaletteColors,
        maxMessageWidth: CGFloat = 300,
        @ViewBuilder actions: @escaping () -> Actions = { EmptyView() }
    ) {
        self.systemImage = systemImage
        self.tint = tint
        self.title = title
        self.message = message
        self.colors = colors
        self.maxMessageWidth = maxMessageWidth
        self.actions = actions
    }

    var body: some View {
        VStack(spacing: 10) {
            Spacer()

            Image(systemName: systemImage)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(tint ?? colors.mutedText.swiftUIColor)
                .accessibilityHidden(true)

            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)
                .multilineTextAlignment(.center)

            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                // The split view probes a zero width when measuring its minimum height.
                // Keep the message from wrapping one character per line during that pass.
                .frame(minWidth: min(160, maxMessageWidth), maxWidth: maxMessageWidth)

            actions()
                .padding(.top, 4)

            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }
}

struct M2ProgressStateView: View {
    let label: Text
    let colors: ThemePaletteColors

    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            ProgressView()
                .controlSize(.regular)
            label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }
}

struct M2PrimaryButtonLabel: View {
    let title: String
    let systemImage: String?
    let colors: ThemePaletteColors

    init(_ title: String, systemImage: String? = nil, colors: ThemePaletteColors) {
        self.title = title
        self.systemImage = systemImage
        self.colors = colors
    }

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .semibold))
            }
            Text(title)
                .font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(colors.accent.contrastingText.swiftUIColor)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(colors.accent.swiftUIColor)
        )
    }
}

struct M2SecondaryButtonLabel: View {
    let title: String
    let systemImage: String?
    let colors: ThemePaletteColors
    var tint: Color?

    init(
        _ title: String,
        systemImage: String? = nil,
        colors: ThemePaletteColors,
        tint: Color? = nil
    ) {
        self.title = title
        self.systemImage = systemImage
        self.colors = colors
        self.tint = tint
    }

    var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 11, weight: .medium))
            }
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
        }
        .foregroundStyle(tint ?? colors.text.swiftUIColor)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(colors.windowBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke((tint ?? colors.border.swiftUIColor).opacity(tint == nil ? 1.0 : 0.45), lineWidth: 1)
        )
    }
}

enum M2FormatIcons {
    static func systemImage(for format: DocumentFormat) -> String {
        switch format {
        case .markdown: return "doc.text"
        case .html: return "chevron.left.forwardslash.chevron.right"
        }
    }

    static func accessibleDescription(for format: DocumentFormat) -> String {
        switch format {
        case .markdown: return "Markdown document"
        case .html: return "HTML file"
        }
    }
}
