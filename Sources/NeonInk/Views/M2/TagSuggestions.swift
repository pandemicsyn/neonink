import NeonInkCore
import NeonInkRendering
import SwiftUI

struct SearchChoice: Equatable {
    /// The text to insert. Choose Dates opens a sheet that writes it.
    let name: String
    let title: String
    let detail: String
    var opensDates = false
}

struct TagInput: Equatable {
    let range: Range<String.Index>
    let token: String
    let prefix: String
    let isHash: Bool
    var filter: String?

    var filterChoices: [SearchChoice] {
        guard let filter else { return [] }
        guard needsChoice else { return [] }
        let dates = filter == "modified:"
        let values = (dates ? ["today", "yesterday", "7d"] : ["task", "attachment"]).filter { $0.hasPrefix(prefix) }
        // Offer the opposite too. Nobody should need to know about the minus sign.
        var names = values.map { (isNegative ? "-" : "") + filter + $0 }
        if !dates, !isNegative { names += values.map { "-" + filter + $0 } }
        var choices = names.compactMap { name in
            SearchPredicate(name).map { SearchChoice(name: name, title: $0.summary(), detail: name) }
        }
        if dates {
            choices.append(SearchChoice(name: "dates", title: isNegative ? "Exclude Dates…" : "Choose Dates…",
                                        detail: "Pick a start, an end or both.", opensDates: true))
        }
        return choices
    }

    /// An unfinished filter would search as text. Ask before saving it that way.
    var needsChoice: Bool { filter != nil && DocumentSearchQuery.isUnfinishedFilter(token) }

    init?(_ query: String, caret: String.Index? = nil, anyToken: Bool = false) {
        let words = query.split(whereSeparator: \.isWhitespace)
        var quoted = false
        let position = caret ?? query.endIndex
        var fallback: Substring?
        var finished: Substring?
        func operation(_ word: Substring) -> (name: String, value: String)? {
            let lower = word.lowercased()
            let unsigned = lower.dropFirst(lower.hasPrefix("-") ? 1 : 0)
            return ["has:", "modified:"].first { unsigned.hasPrefix($0) }.map { ($0, String(unsigned.dropFirst($0.count))) }
        }
        for word in words {
            defer { for character in word where character == "\"" { quoted.toggle() } }
            guard !quoted else { continue }
            let lower = word.lowercased()
            if operation(word) != nil {
                guard !anyToken else { continue }
                let atCaret = position >= word.startIndex && position <= word.endIndex
                if DocumentSearchQuery.isUnfinishedFilter(word) {
                    // The caret wins. Otherwise ask about the first one left behind.
                    if atCaret { fallback = word; break }
                    if fallback == nil { fallback = word }
                } else if atCaret { finished = word }
                continue
            }
            let hash = words.count == 1 && lower.hasPrefix("#")
            let negative = lower.hasPrefix("-tag:")
            guard hash || negative || lower.hasPrefix("tag:") else { continue }
            let value = String(word.dropFirst(hash ? 1 : negative ? 5 : 4))
            let partial = !hash && (value.isEmpty || value == "#")
            if !anyToken && !hash && !(position >= word.startIndex && position <= word.endIndex) {
                if partial || DocumentSearchQuery.isTagBranch(value), fallback == nil { fallback = word }
                continue
            }
            let branch = !hash && DocumentSearchQuery.isTagBranch(value)
            guard partial || branch || (!value.hasPrefix("#") || !hash) && MarkdownMetadata.validTag(value) != nil else { continue }
            range = word.startIndex..<word.endIndex
            token = String(word)
            prefix = MarkdownMetadata.key(String(value.dropFirst(value.hasPrefix("#") ? 1 : 0)))
            isHash = hash
            return
        }
        guard let word = fallback ?? finished else { return nil }
        let filtering = operation(word)
        range = word.startIndex..<word.endIndex
        token = String(word)
        prefix = filtering?.value ?? MarkdownMetadata.key(String(word.drop { $0 != ":" }.dropFirst().drop { $0 == "#" }))
        isHash = false
        filter = filtering?.name
    }

    var isNegative: Bool { token.hasPrefix("-") }

    var unfinished: Bool { !isHash && (prefix.isEmpty || prefix.hasSuffix("/")) }

    /// Leaves the caret where the next word can start, with whitespace on both
    /// sides. `added` is true when that took a new space.
    func replacing(in query: String, with name: String?) -> (query: String, caret: String.Index, added: Bool) {
        let replacement = name.map { filter != nil ? $0 : (token.hasPrefix("-") ? "-tag:" : "tag:") + $0 } ?? "\"\(token)\""
        var before = String(query[..<range.lowerBound]) + replacement
        var after = query[range.upperBound...]
        let spare = after.dropFirst()
        let added = after.isEmpty || spare.first?.isWhitespace == false
        if added {
            before += " "
        } else if let space = after.popFirst() {
            before.append(space)
        }
        let updated = before + after
        return (updated, updated.utf8.index(updated.startIndex, offsetBy: before.utf8.count), added)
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

/// Spaces the search field added after a suggestion. A saved search leaves out
/// the ones nobody used and keeps everything someone typed.
struct AddedSpaces {
    private var query: [UInt8] = []
    private var offsets: [Int] = []
    var hasMarkers: Bool { !offsets.isEmpty }

    mutating func add(before caret: String.Index, in text: String) {
        update(to: text)
        offsets.append(text.utf8.distance(from: text.startIndex, to: caret) - 1)
    }

    /// Follow each space through an edit. Forget it when the edit replaces it
    /// or the text right before it, since a pasted search can end in a space too.
    mutating func update(to text: String, editedRange: NSRange? = nil) {
        let updated = Array(text.utf8)
        defer { query = updated }
        guard !offsets.isEmpty, updated != query else { return }
        // The field editor reports the replacement in the new text. A paste
        // may share both a prefix and a suffix with the deleted selection.
        let edit = editedRange.flatMap { Range($0, in: text) }
        let before = edit.map { text[..<$0.lowerBound].utf8.count } ?? updated.count
        let after = edit.map { text[$0.upperBound...].utf8.count } ?? updated.count
        let prefix = zip(query, updated.prefix(before)).prefix { $0 == $1 }.count
        let suffix = zip(query.dropFirst(prefix).reversed(), updated.dropFirst(prefix).suffix(after).reversed()).prefix { $0 == $1 }.count
        let end = query.count - suffix
        offsets = offsets.compactMap { offset in
            if offset < prefix { return offset }
            guard offset > end || (offset == end && prefix == end) else { return nil }
            // Without an editor range, a shared word ending alone doesn't
            // establish that the completed token survived a replacement.
            if edit == nil, prefix < end, !query[end..<offset].contains(where: { $0 == 32 || $0 == 9 || $0 == 10 }) { return nil }
            return offset + updated.count - query.count
        }
    }

    func removed(from text: String) -> String {
        var current = self
        current.update(to: text)
        var result = text
        for offset in Set(current.offsets).sorted(by: >) {
            let space = result.utf8.index(result.startIndex, offsetBy: offset)
            // An accent typed after the space belongs to the same character.
            guard result[space] == " " else { continue }
            let next = result.index(after: space)
            if next == result.endIndex || result[next].isWhitespace { result.remove(at: space) }
        }
        return result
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
    }

    static func literalTitle(_ input: TagInput) -> String { "Find “\(input.token)” as text" }
    static func literalHint(_ input: TagInput) -> String { "Control Return searches for \(input.token) as text" }

    static let hashSearchHint = "Also finds tags in note properties and tags under this one."

    static func guidance(for input: TagInput, hasMatches: Bool) -> Guidance {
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
            moreWays: moreWays
        )
    }

    let input: TagInput
    let options: [SearchChoice]
    let selected: Int
    let colors: ThemePaletteColors
    let choose: (SearchChoice?) -> Void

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
            // The filter names explain themselves. Tags need an example.
            let guidance = input.filter == nil ? Self.guidance(for: input, hasMatches: !options.isEmpty) : nil
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        if let guidance {
                            Text(guidance.heading)
                                .font(.headline).padding(.bottom, guidance.example == nil ? 5 : 2)
                        }
                        if let example = guidance?.example {
                            Text(example)
                                .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.bottom, 4)
                        }
                        ForEach(Array(options.enumerated()), id: \.element.name) { index, option in
                            row(option, index: index).id(index)
                        }
                        Divider().padding(.vertical, 6)
                        if let guidance {
                            Text("More ways to search").font(.headline)
                            Text(guidance.moreWays)
                                .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Button(Self.literalTitle(input)) { choose(nil) }
                            .buttonStyle(.link).keyboardShortcut(.return, modifiers: .control)
                            .accessibilityHint(Self.literalHint(input))
                            .padding(.vertical, 6)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(12)
                }.onChange(of: selected) { _, index in proxy.scrollTo(index) }
            }
        }
    }

    private func row(_ option: SearchChoice, index: Int) -> some View {
        return Button { choose(option) } label: {
            HStack(spacing: 6) {
                Image(systemName: input.filter == nil ? "number" : option.opensDates ? "calendar" : "line.3.horizontal.decrease.circle").foregroundStyle(colors.accent.swiftUIColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(input.isHash ? "Search tag " + option.title : option.title)
                        .font(.callout.weight(.medium)).lineLimit(2).truncationMode(.middle)
                    if input.filter != nil {
                        Text(option.detail).font(option.opensDates ? .caption : .caption.monospaced())
                            .foregroundStyle(colors.mutedText.swiftUIColor)
                    }
                }
                Spacer(minLength: 0)
                if input.filter != nil, selected == index { Image(systemName: "return").font(.caption).accessibilityHidden(true) }
                if input.isHash { Text("⌃↩").font(.caption).accessibilityHidden(true) }
                if input.filter == nil { Text(option.detail).font(.caption.monospacedDigit()).fixedSize() }
            }
            .padding(8)
            .background(colors.accent.swiftUIColor.opacity(selected == index || input.isHash ? 0.13 : 0), in: RoundedRectangle(cornerRadius: 7))
            .overlay { if selected == index { RoundedRectangle(cornerRadius: 7).stroke(colors.accent.swiftUIColor) } }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel(input.filter != nil ? "\(option.title), \(option.detail)" : "Search tag \(option.name), \(option.detail), including nested tags")
            .accessibilityAddTraits(selected == index ? .isSelected : [])
    }
}
