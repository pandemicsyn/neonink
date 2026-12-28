import Foundation
import NeonInkCore

/// What the rename sheet says about a preview or a finished change.
struct TagRenamePresentation {
    let plan: TagRenamePreview
    let tag: String
    var result: TagRenameResult?

    static func nameHint(_ name: String) -> String? {
        guard !name.isEmpty, case .failure(let reason) = MarkdownMetadata.validateTag(name) else { return nil }
        return switch reason {
        case .numeric: "Include at least one letter, hyphen or underscore. For example, try 2026/travel."
        case .tooLong: "Shorten the tag to 256 UTF-8 bytes or less. Some characters take more than one byte."
        case .tooDeep: "Use up to 16 levels, including the first tag."
        case .syntax: "Use letters, numbers, hyphens or underscores. Separate nested tags with a slash."
        }
    }

    static func count(_ count: Int, _ noun: String) -> String {
        count == 1 ? "1 \(noun)" : "\(count.formatted()) \(noun)s"
    }

    private var updatesCollections: Bool {
        plan.unfinished.isEmpty && plan.collections.contains { $0.change != nil }
    }

    var changesNothing: Bool { plan.rows.isEmpty && !updatesCollections }

    var finished: Bool {
        guard let result else { return false }
        return result.remaining.isEmpty && plan.unfinished.isEmpty && !result.collections.needsRetry
    }

    var title: String {
        guard let result else { return plan.merge ? "Merge Tags" : "Rename Tag" }
        guard finished else { return plan.merge ? "Some tags still need merging" : "This rename isn’t finished" }
        if result.updated.isEmpty { return "Updated Collections" }
        return plan.merge ? "Merged #\(tag) into #\(plan.rename.new)" : "Renamed #\(tag) to #\(plan.rename.new)"
    }

    var summary: String {
        var parts = [String]()
        if let result {
            let waiting = Set(result.remaining).union(plan.unfinished).subtracting(result.updated).count
            let updated = result.updated.count
            if waiting > 0 {
                parts.append("\(updated.formatted()) of \(Self.count(updated + waiting, "note")) updated")
            } else if updated > 0 {
                parts.append("\(Self.count(updated, "note")) updated")
            }
            if result.collections == .updated {
                parts.append("\(Self.count(plan.collections.count { $0.change != nil }, "collection")) updated")
            }
        } else {
            parts.append(Self.count(plan.rows.count, "note"))
            if updatesCollections { parts.append(Self.count(plan.collections.count { $0.change != nil }, "collection")) }
            parts.append("Includes nested tags")
        }
        return parts.joined(separator: " · ")
    }

    var warning: String? {
        guard result == nil else { return nil }
        if changesNothing { return "No notes or collections are ready to update." }
        if plan.rows.isEmpty { return "Only collection filters will change. There’s no automatic undo." }
        return (plan.merge ? "Merging can’t be undone automatically." : "There’s no automatic undo.") + " Updated notes lose their approval."
    }

    struct Problem: Identifiable, Equatable {
        let id: String
        let reason: String
    }

    /// Failed notes come first. They're the ones a retry can finish.
    var problems: [Problem] {
        let failed = (result?.remaining ?? []).map { Problem(id: $0, reason: result?.failureReasons[$0] ?? "Not updated") }
        let paths = Set(failed.map(\.id))
        return failed + plan.skipped.keys.sorted().filter { !paths.contains($0) }.map { Problem(id: $0, reason: plan.skipped[$0] ?? "") }
    }

    var problemSummary: String? {
        switch problems.count {
        case 0: nil
        case 1: "1 item needs attention"
        default: "\(problems.count.formatted()) items need attention"
        }
    }

    /// Skipped notes aren't part of a retry, so say how to pick them up.
    var followUp: String? {
        guard result != nil else { return nil }
        if plan.skipped.keys.contains(where: { !plan.unfinished.contains($0) }) {
            return finished ? "If these items use #\(tag), rename it again once they’re ready."
                : "A retry leaves out skipped items. If they use #\(tag), rename it again once they’re ready."
        }
        return plan.uncheckedNotes && plan.unfinished.isEmpty && problems.isEmpty
            ? "Some notes weren’t part of this retry and may still use #\(tag)." : nil
    }

    var exclusionTitle: String {
        let noun = plan.excluded.allSatisfy(\.isFolder) ? "excluded folder" : "excluded item"
        let title = Self.count(plan.excluded.count, noun)
        return plan.excluded.count == 1 ? "\(title) · \(plan.excluded[0].id)" : title
    }

    static func reason(for item: TagRenamePreview.Exclusion) -> String {
        item.isFolder && item.id == ".obsidian"
            ? "Obsidian settings aren’t part of this library." : "Your library leaves this \(item.isFolder ? "folder" : "file") out."
    }

    static func editTitle(_ row: TagRenamePreview.Row) -> String { count(row.count, "edit") }

    static func hiddenTitle(_ count: Int) -> String? {
        switch count {
        case 0: nil
        case 1: "1 in a comment"
        default: "\(count.formatted()) in comments"
        }
    }

    struct Collection: Equatable {
        enum State { case changes, kept, updated, different }
        let state: State
        let name: String
        let scope: FullTextSearchScope
        let rule: String
        /// The filter before this change. Set when the rule is new.
        var previous: String?
        var detail: String?
    }

    /// A conflict can leave a collection pointed at another library.
    func scopeTitle(_ scope: FullTextSearchScope, label: (UUID) -> String?) -> String {
        switch scope {
        case .allLibraries: "All Libraries"
        case .library(plan.library.id): "This library"
        case .library(let id): label(id) ?? "Another library"
        }
    }

    /// Results read the live filter. A conflict can leave something the preview never saw.
    func collection(_ row: TagCollectionChange) -> Collection {
        func shown(_ query: String) -> String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
        let old = shown(row.search.query)
        let live = result?.searches.first { $0.id == row.id }
        func status(_ state: Collection.State, _ rule: String, previous: String? = nil, detail: String? = nil) -> Collection {
            let search = live ?? row.search
            return .init(state: state, name: search.name, scope: search.scope, rule: rule, previous: previous, detail: detail)
        }
        guard let result else {
            if let change = row.change, plan.unfinished.isEmpty {
                return status(.changes, shown(change.newQuery), previous: old)
            }
            return status(.kept, "Stays \(old)", detail: row.reason)
        }
        guard let live else {
            return status(.different, "Removed", detail: "This collection was removed after the preview.")
        }
        if row.change != nil, result.collections == .updated {
            return status(.updated, "Now uses \(shown(live.query))", previous: old)
        }
        guard live.query.utf8.elementsEqual(row.search.query.utf8), live.scope == row.search.scope else {
            return status(.different, "Uses \(shown(live.query))", detail: "This collection changed after the preview.")
        }
        return status(.kept, "Still uses \(old)", detail: row.reason)
    }
}
