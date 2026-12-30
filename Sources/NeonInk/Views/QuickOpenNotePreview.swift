import SwiftUI

/// Render a small, inert subset here. The reader handles full documents.
struct QuickOpenNotePreview: View {
    let markdown: String

    var body: some View {
        let lines = markdown.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        LazyVStack(alignment: .leading, spacing: 5) {
            ForEach(lines.indices, id: \.self) { index in
                line(String(lines[index]))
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
