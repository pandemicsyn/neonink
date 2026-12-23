import NeonInkCore
import NeonInkRendering
import SwiftUI

struct TagInput: Equatable {
    let range: Range<String.Index>
    let token: String
    let prefix: String
    let isHash: Bool

    init?(_ query: String, caret: String.Index? = nil, anyToken: Bool = false) {
        let words = query.split(whereSeparator: \.isWhitespace)
        var quoted = false
        let position = caret ?? query.endIndex
        var fallback: Substring?
        for word in words {
            defer { for character in word where character == "\"" { quoted.toggle() } }
            guard !quoted else { continue }
            let lower = word.lowercased()
            let hash = words.count == 1 && lower.hasPrefix("#")
            let negative = lower.hasPrefix("-tag:")
            guard hash || negative || lower.hasPrefix("tag:") else { continue }
            let value = String(word.dropFirst(hash ? 1 : negative ? 5 : 4))
            let partial = !hash && (value.isEmpty || value == "#")
            if !anyToken && !hash && !(position >= word.startIndex && position <= word.endIndex) {
                if partial && fallback == nil { fallback = word }
                continue
            }
            let branch = !hash && value.hasSuffix("/")
            let base = branch ? String(value.dropLast()) : value
            guard partial || (!base.hasPrefix("#") || !hash) && MarkdownMetadata.validTag(base) != nil else { continue }
            range = word.startIndex..<word.endIndex
            token = String(word)
            prefix = MarkdownMetadata.key(String(value.dropFirst(value.hasPrefix("#") ? 1 : 0)))
            isHash = hash
            return
        }
        guard let fallback else { return nil }
        range = fallback.startIndex..<fallback.endIndex
        token = String(fallback)
        prefix = ""
        isHash = false
    }

    var unfinished: Bool { !isHash && (prefix.isEmpty || prefix.hasSuffix("/")) }

    func replacing(in query: String, with name: String?) -> (String, String.Index) {
        let replacement = name.map { (token.hasPrefix("-") ? "-tag:" : "tag:") + $0 } ?? "\"\(token)\""
        let before = String(query[..<range.lowerBound]) + replacement
        return (before + query[range.upperBound...], before.endIndex)
    }

    func options(_ inventory: [TagSuggestion]) -> [TagSuggestion] {
        // The actor sorts once per index change. Never rescan a vault's
        // entire vocabulary on the main thread for each keystroke.
        var lower = 0
        var upper = inventory.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if inventory[middle].name < prefix { lower = middle + 1 } else { upper = middle }
        }
        if lower < inventory.count, inventory[lower].name == prefix {
            return isHash ? [inventory[lower]] : []
        }
        guard !isHash else { return [] }
        return Array(inventory[lower...].prefix(24).prefix { prefix.isEmpty || $0.name.hasPrefix(prefix) })
    }
}

struct TagInventoryKey: Equatable {
    let libraries: [LibraryRecord]
    let revision: Int

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.revision == rhs.revision && lhs.sameScope(as: rhs)
    }

    func sameScope(as other: Self) -> Bool {
        libraries.elementsEqual(other.libraries) {
            $0.id == $1.id && $0.rootPath == $1.rootPath && $0.rootIdentity == $1.rootIdentity && $0.exclusions == $1.exclusions
        }
    }
}

struct TagSuggestions: View {
    let input: TagInput
    let options: [TagSuggestion]
    let selected: Int
    let colors: ThemePaletteColors
    let choose: (String?) -> Void

    var body: some View {
        if input.isHash {
            if let option = options.first {
                VStack(alignment: .leading, spacing: 5) {
                    row(option, index: 0).keyboardShortcut(.return, modifiers: .control)
                        .accessibilityHint("Control Return searches this tag")
                    Text("Includes YAML properties and nested tags.")
                        .font(.caption).foregroundStyle(colors.mutedText.swiftUIColor)
                    Text("Text matches").font(.caption.weight(.semibold)).padding(.top, 6)
                }.padding(.horizontal, 12).padding(.top, 10)
            }
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(options.isEmpty ? "Enter a tag name" : "Choose a tag")
                            .font(.headline).padding(.bottom, 5)
                        ForEach(Array(options.enumerated()), id: \.element.name) { index, option in
                            row(option, index: index).id(index)
                        }
                        Divider().padding(.vertical, 6)
                        Text("More ways to search").font(.headline)
                        Text("Exclude a tag with -tag:archived. Find notes without tags with is:untagged.")
                            .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("Search for “\(input.token)” as text") { choose(nil) }
                            .buttonStyle(.link).keyboardShortcut(.return, modifiers: .control)
                            .padding(.vertical, 6)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }.onChange(of: selected) { _, index in proxy.scrollTo(index) }
            }
        }
    }

    private func row(_ option: TagSuggestion, index: Int) -> some View {
        let count = option.count == 1 ? "1 note" : "\(option.count) notes"
        return Button { choose(option.name) } label: {
            HStack(spacing: 6) {
                Image(systemName: "number").foregroundStyle(colors.accent.swiftUIColor)
                Text(input.isHash ? "Search tag " + option.name : option.name)
                    .font(.callout.weight(.medium)).lineLimit(2).truncationMode(.middle)
                Spacer(minLength: 0)
                if input.isHash { Text("⌃↩").font(.caption).accessibilityHidden(true) }
                Text(count).font(.caption.monospacedDigit()).fixedSize()
            }
            .padding(8)
            .background(colors.accent.swiftUIColor.opacity(selected == index || input.isHash ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 7))
            .overlay { if selected == index { RoundedRectangle(cornerRadius: 7).stroke(colors.accent.swiftUIColor) } }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel("Search tag \(option.name), \(count), including nested tags")
            .accessibilityAddTraits(selected == index ? .isSelected : [])
    }
}
