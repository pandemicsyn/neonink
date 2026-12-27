import NeonInkCore
import NeonInkRendering
import SwiftUI

struct SearchChoice {
    let name: String
    let detail: String
}

struct TagInput: Equatable {
    let range: Range<String.Index>
    let token: String
    let prefix: String
    let isHash: Bool
    var filter: String?

    var filterChoices: [SearchChoice] {
        guard let filter else { return [] }
        let values = filter == "has:"
            ? [("task", "Unfinished tasks"), ("attachment", "Local attachments")]
            : [("today", "Today"), ("yesterday", "Yesterday"), ("7d", "Last 7 days")]
        return values.filter { $0.0.hasPrefix(prefix) && $0.0 != prefix }.map {
            SearchChoice(name: (isNegative ? "-" : "") + filter + $0.0, detail: $0.1)
        }
    }

    init?(_ query: String, caret: String.Index? = nil, anyToken: Bool = false) {
        let words = query.split(whereSeparator: \.isWhitespace)
        var quoted = false
        let position = caret ?? query.endIndex
        var fallback: Substring?
        for word in words {
            defer { for character in word where character == "\"" { quoted.toggle() } }
            guard !quoted else { continue }
            let lower = word.lowercased()
            let unsigned = lower.dropFirst(lower.hasPrefix("-") ? 1 : 0)
            if !anyToken, position >= word.startIndex, position <= word.endIndex,
               let op = ["has:", "modified:"].first(where: { unsigned.hasPrefix($0) }) {
                range = word.startIndex..<word.endIndex
                token = String(word)
                prefix = String(unsigned.dropFirst(op.count))
                isHash = false
                filter = op
                return
            }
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

    var isNegative: Bool { token.hasPrefix("-") }

    var unfinished: Bool { !isHash && (prefix.isEmpty || prefix.hasSuffix("/")) }

    func replacing(in query: String, with name: String?) -> (String, String.Index) {
        let replacement = name.map { filter != nil ? $0 : (token.hasPrefix("-") ? "-tag:" : "tag:") + $0 } ?? "\"\(token)\""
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
    struct Guidance: Equatable {
        let heading: String
        let example: String?
        let moreWays: String
        let literalActionTitle: String
        let literalAccessibilityHint: String
    }

    static let hashSearchHint = "Also finds tags in note properties and tags under this one."

    static func guidance(for input: TagInput, hasMatches: Bool) -> Guidance {
        if let filter = input.filter {
            return Guidance(
                heading: input.isNegative ? "Exclude matches" : "Choose a filter",
                example: nil,
                moreWays: filter == "has:"
                    ? "Use -has:task to skip notes with unfinished tasks."
                    : "Try modified:2026-12-01..2026-12-26 for a date range. Leave either end open to search before or after a date.",
                literalActionTitle: "Search for “\(input.token)” as text",
                literalAccessibilityHint: "Control Return searches for \(input.token) as text"
            )
        }
        let heading: String
        let example: String?
        if hasMatches {
            heading = "Choose a tag"
            example = nil
        } else if input.prefix.isEmpty {
            if input.isNegative {
                heading = "Try -tag:archived"
                example = "Exclude notes tagged #archived, including nested tags."
            } else {
                heading = "Try tag:travel"
                example = "Find notes tagged #travel, including #travel/iceland."
            }
        } else {
            heading = input.prefix.hasSuffix("/")
                ? "No nested tags under #\(input.prefix.dropLast())"
                : "No tags match “\(input.prefix)”"
            example = input.isNegative
                ? "Try -tag:archived to exclude notes tagged #archived, including nested tags."
                : "Try tag:travel to find notes tagged #travel, including #travel/iceland."
        }
        let moreWays = input.isNegative
            ? "Find a tag with tag:travel. Find notes without tags with is:untagged."
            : "Exclude a tag with -tag:archived. Find notes without tags with is:untagged."
        return Guidance(
            heading: heading,
            example: example,
            moreWays: moreWays,
            literalActionTitle: "Search for “\(input.token)” as text",
            literalAccessibilityHint: "Control Return searches for \(input.token) as text"
        )
    }

    let input: TagInput
    let options: [SearchChoice]
    let selected: Int
    let colors: ThemePaletteColors
    let choose: (String?) -> Void

    var body: some View {
        if input.isHash {
            if let option = options.first {
                VStack(alignment: .leading, spacing: 5) {
                    row(option, index: 0).keyboardShortcut(.return, modifiers: .control)
                        .accessibilityHint("Control Return searches this tag")
                    Text(Self.hashSearchHint)
                        .font(.caption).foregroundStyle(colors.mutedText.swiftUIColor)
                    Text("Text matches").font(.caption.weight(.semibold)).padding(.top, 6)
                }.padding(.horizontal, 12).padding(.top, 10)
            }
        } else {
            let guidance = Self.guidance(for: input, hasMatches: !options.isEmpty)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(guidance.heading)
                            .font(.headline).padding(.bottom, guidance.example == nil ? 5 : 2)
                        if let example = guidance.example {
                            Text(example)
                                .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.bottom, 4)
                        }
                        ForEach(Array(options.enumerated()), id: \.element.name) { index, option in
                            row(option, index: index).id(index)
                        }
                        Divider().padding(.vertical, 6)
                        Text("More ways to search").font(.headline)
                        Text(guidance.moreWays)
                            .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                            .fixedSize(horizontal: false, vertical: true)
                        Button(guidance.literalActionTitle) { choose(nil) }
                            .buttonStyle(.link).keyboardShortcut(.return, modifiers: .control)
                            .accessibilityHint(guidance.literalAccessibilityHint)
                            .padding(.vertical, 6)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }.onChange(of: selected) { _, index in proxy.scrollTo(index) }
            }
        }
    }

    private func row(_ option: SearchChoice, index: Int) -> some View {
        return Button { choose(option.name) } label: {
            HStack(spacing: 6) {
                Image(systemName: input.filter == nil ? "number" : "line.3.horizontal.decrease.circle").foregroundStyle(colors.accent.swiftUIColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(input.isHash ? "Search tag " + option.name : option.name)
                        .font(.callout.weight(.medium)).lineLimit(2).truncationMode(.middle)
                    if input.filter != nil {
                        Text(option.detail).font(.caption).foregroundStyle(colors.mutedText.swiftUIColor)
                    }
                }
                Spacer(minLength: 0)
                if input.isHash { Text("⌃↩").font(.caption).accessibilityHidden(true) }
                if input.filter == nil { Text(option.detail).font(.caption.monospacedDigit()).fixedSize() }
            }
            .padding(8)
            .background(colors.accent.swiftUIColor.opacity(selected == index || input.isHash ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 7))
            .overlay { if selected == index { RoundedRectangle(cornerRadius: 7).stroke(colors.accent.swiftUIColor) } }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel(input.filter != nil ? "\(option.name), \(option.detail)" : "Search tag \(option.name), \(option.detail), including nested tags")
            .accessibilityAddTraits(selected == index ? .isSelected : [])
    }
}
