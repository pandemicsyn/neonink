import SwiftUI

/// Render a small, inert subset here. The reader handles full documents.
struct QuickOpenNotePreview: View {
    let markdown: String
    var sourceLink: String?
    var sourceName: String?

    /// Only the known, generated footer can stand in for a source link.
    /// Leave links in the body alone, even when they point to the same note.
    func sourceCaption(for footer: Substring) -> String? {
        guard let sourceLink, !sourceLink.isEmpty, let sourceName, !sourceName.isEmpty,
              footer.hasPrefix(sourceLink) else { return nil }
        let suffix = footer.dropFirst(sourceLink.count)
        if suffix.allSatisfy(\.isWhitespace) { return sourceName }
        guard suffix.hasPrefix(" · ") else { return nil }
        return sourceName + String(suffix)
    }

    var body: some View {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let footer = sourceLink == nil ? nil : lines.lastIndex { !$0.allSatisfy(\.isWhitespace) }
        LazyVStack(alignment: .leading, spacing: 5) {
            ForEach(lines.indices, id: \.self) { index in
                if index == footer, let caption = sourceCaption(for: lines[index]) {
                    Label {
                        Text(verbatim: caption)
                    } icon: {
                        Image(systemName: "link")
                    }
                    .font(.callout).foregroundStyle(.secondary)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Text("Source note, \(caption)"))
                } else {
                    line(String(lines[index]))
                }
            }
        }
    }

    @ViewBuilder private func line(_ text: String) -> some View {
        if text.isEmpty {
            Color.clear.frame(height: 2).accessibilityHidden(true)
        } else if let match = text.firstMatch(of: /^(#{1,6}) (.*)/) {
            Text(verbatim: String(match.2)).font(match.1.count == 1 ? .title2.weight(.semibold) : .headline)
                .accessibilityAddTraits(.isHeader)
        } else if let task = text.firstMatch(of: /^([ \t]*)- \[([ xX])\] (.*)/) {
            let checked = task.2 != " "
            Label {
                Text(verbatim: String(task.3))
            } icon: {
                Image(systemName: checked ? "checkmark.square.fill" : "square")
                    .accessibilityLabel(checked ? "Done" : "Open")
            }.padding(.leading, CGFloat(min(12, task.1.replacingOccurrences(of: "\t", with: "    ").count)) * 6)
        } else if text.hasPrefix("> ") {
            HStack {
                Rectangle().frame(width: 2).foregroundStyle(.secondary)
                Text(verbatim: String(text.dropFirst(2))).italic()
            }
        } else {
            Text(verbatim: text.hasPrefix("- ") ? "• " + String(text.dropFirst(2)) : text)
        }
    }
}
