import NeonInkCore
import NeonInkRendering
import SwiftUI

// MARK: - Search Result Row

struct FullTextSearchResultRow: View {
    let item: SearchResultRowItem
    let libraryLabel: String
    let isKeyboardSelected: Bool
    let isQueryFocused: Bool
    let isOpenInReader: Bool
    let location: String
    let colors: ThemePaletteColors
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    private var accessibilitySummary: String {
        var parts: [String] = [
            item.title, item.fileName,
            M2FormatIcons.accessibleDescription(for: item.format),
            "in \(libraryLabel)",
            "path \(item.relativePath)"
        ]
        if let heading = item.matchedHeading, !heading.isEmpty {
            parts.append("section \(heading)")
        }
        if item.matchCount > 1 {
            parts.append("\(item.matchCount) matches")
        }
        parts += item.evidence.map(\.text)
        if !item.snippet.isEmpty {
            parts.append(item.snippet)
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    if item.format == .html { HTMLFileIcon() }
                    Text(item.title).font(.headline).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 2)
                    if isKeyboardSelected && !isQueryFocused { Image(systemName: "return").accessibilityHidden(true) }
                    if isOpenInReader {
                        Label("Open", systemImage: "doc").font(.caption.weight(.semibold)).fixedSize()
                    }
                }
                let detail = [item.title == item.fileName ? "" : item.fileName, location].filter { !$0.isEmpty }.joined(separator: " · ")
                if !detail.isEmpty {
                    Text(detail).truncationMode(.middle).font(.caption).lineLimit(1)
                        .foregroundStyle(isKeyboardSelected ? colors.text.swiftUIColor : colors.mutedText.swiftUIColor)
                }
                let excerpt = SearchPassage.excerpt(item, compact: true)
                if !item.evidence.isEmpty {
                    SearchEvidenceView(evidence: item.evidence)
                } else if !excerpt.characters.isEmpty {
                    Text(excerpt).font(.callout).lineLimit(2).multilineTextAlignment(.leading)
                }
            }
            .foregroundStyle(colors.text.swiftUIColor)
            .padding(10)
            .background(colors.rowBackground(selected: isOpenInReader, hovered: isHovered), in: RoundedRectangle(cornerRadius: 8))
            .overlay { if isKeyboardSelected && isQueryFocused { RoundedRectangle(cornerRadius: 8).stroke(colors.accent.swiftUIColor, lineWidth: 1.5) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { isHovered = $0 }
        .accessibilityLabel(accessibilitySummary)
        .accessibilityValue(isOpenInReader ? "Open" : "")
        .accessibilityHint("Jump to this match")
        .accessibilityAddTraits(isKeyboardSelected ? .isSelected : [])
    }
}

/// The task gets its own lines. Everything else shares one quieter line.
struct SearchEvidenceView: View {
    let evidence: [SearchEvidence]

    var body: some View {
        let tasks = evidence.filter { if case .task = $0 { true } else { false } }
        let others = evidence.filter { !tasks.contains($0) }
        ForEach(tasks, id: \.self) { Text($0.text).font(.callout).lineLimit(2).multilineTextAlignment(.leading) }
        if !others.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                if others.contains(.fileLink) { Image(systemName: "paperclip").accessibilityHidden(true) }
                Text(others.map(\.text).joined(separator: " · ")).lineLimit(2).multilineTextAlignment(.leading)
            }.font(tasks.isEmpty ? .callout : .caption)
        }
    }
}
