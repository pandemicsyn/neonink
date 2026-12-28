import Foundation
import NeonInkCore

/// Preserve unchanged text on either side of a replacement in LF-normalized
/// source. Computing this is reserved for a clean reload, never a keystroke.
@MainActor
package struct EditorSourceChange {
    private let old: NSString
    private let new: NSString
    private let prefix: Int
    private let oldEnd: Int
    private let newEnd: Int

    package init(from previous: String, to updated: String) {
        old = previous as NSString
        new = updated as NSString
        let change = Self.minimalUTF16Replacement(from: previous, to: updated)
        prefix = change.range.location
        oldEnd = NSMaxRange(change.range)
        newEnd = prefix + change.replacement.utf16.count
    }

    // Clean reloads run on the main actor. Skip ambiguous recovery rather
    // than searching a partial window that could hide another occurrence.
    private static let maxSnippetLength = 4_096
    private var canSearchReplacement: Bool {
        max(oldEnd, newEnd) - prefix <= 65_536 && newEnd > prefix
    }

    package func offset(_ original: Int, trailing: Bool = false) -> Int {
        let position = UTF16TextUtilities.snapToInsertionBoundary(original, in: old)
        let mapped: Int
        if position < prefix || (trailing && position == prefix) {
            mapped = position
        } else if position >= oldEnd {
            mapped = newEnd + (position - oldEnd)
        } else {
            mapped = paragraphOffset(for: NSRange(location: position, length: 0)) ?? min(position, newEnd)
        }
        return UTF16TextUtilities.snapToInsertionBoundary(mapped, in: new)
    }

    /// Several disjoint edits can leave a whole paragraph unchanged. A
    /// substring at the end of another paragraph isn't the same anchor.
    private func paragraphOffset(for range: NSRange) -> Int? {
        guard canSearchReplacement else { return nil }
        let line = old.paragraphRange(for: range)
        guard line.length > 1, let match = survivingRange(line),
              new.paragraphRange(for: match) == match else { return nil }
        return match.location + (range.location - line.location)
    }

    /// A match in the unchanged prefix or suffix already belongs to another
    /// occurrence. Within the replacement require a unique match on both sides.
    private func survivingRange(_ range: NSRange) -> NSRange? {
        guard canSearchReplacement, range.length <= Self.maxSnippetLength,
              range.location >= prefix, NSMaxRange(range) <= oldEnd,
              range.length <= newEnd - prefix else { return nil }
        let snippet = old.substring(with: range)
        func uniqueMatch(in text: NSString, end: Int) -> NSRange? {
            let bounds = NSRange(location: prefix, length: end - prefix)
            let first = text.range(of: snippet, options: .literal, range: bounds)
            guard first.location != NSNotFound else { return nil }
            // Include overlapping occurrences when checking uniqueness.
            let next = first.location + 1
            let rest = NSRange(location: next, length: end - next)
            guard text.range(of: snippet, options: .literal, range: rest).location == NSNotFound else { return nil }
            return first
        }
        guard uniqueMatch(in: old, end: oldEnd) == range,
              let match = uniqueMatch(in: new, end: newEnd),
              EditorSelection.safeRange(match, in: new) == match else { return nil }
        return match
    }

    package func remap(_ selection: EditorSelection) -> EditorSelection {
        let selection = EditorSelection(EditorSelection.safeRange(selection.nsRange, in: old))
        let range = remappedRange(selection)
        return EditorSelection(EditorSelection.safeRange(range, in: new))
    }

    private func remappedRange(_ selection: EditorSelection) -> NSRange {
        let start = selection.location
        let end = selection.endLocation
        if selection.isEmpty { return NSRange(location: offset(start), length: 0) }
        if end <= prefix { return selection.nsRange }
        if start >= oldEnd { return NSRange(location: newEnd + (start - oldEnd), length: selection.length) }
        if start >= prefix, end <= oldEnd {
            if let match = survivingRange(selection.nsRange) { return match }
            if let mapped = paragraphOffset(for: selection.nsRange) {
                return NSRange(location: mapped, length: selection.length)
            }
            return NSRange(location: min(start, newEnd), length: 0)
        }

        // A shared prefix can make an insertion or deletion appear to cut
        // through a surviving line. Only compare the part before the known suffix.
        if prefix == oldEnd || (prefix == newEnd && start >= prefix && end > oldEnd) {
            let lead = oldEnd - start
            if lead <= newEnd, lead <= Self.maxSnippetLength {
                let shifted = NSRange(location: newEnd - lead, length: selection.length)
                let snippet = old.substring(with: NSRange(location: start, length: lead))
                let candidate = NSRange(location: shifted.location, length: lead)
                if EditorSelection.safeRange(shifted, in: new) == shifted,
                   new.range(of: snippet, options: .literal, range: candidate) == candidate {
                    return shifted
                }
            }
        }

        // Preserve surviving endpoints. If just one side was replaced, trim
        // that side to the edit boundary instead of selecting unrelated text.
        let lower = start < prefix ? start : newEnd
        let upper = end > oldEnd ? newEnd + (end - oldEnd) : prefix
        return NSRange(location: lower, length: upper - lower)
    }

    package static func nearest(_ snippet: String, in text: NSString, to offset: Int) -> Int? {
        guard !snippet.isEmpty else { return nil }
        let point = max(0, min(offset, text.length))
        let after = text.range(of: snippet, options: .literal, range: NSRange(location: point, length: text.length - point))
        if after.location == point { return point }
        let before = text.range(of: snippet, options: [.backwards, .literal],
                                range: NSRange(location: 0, length: min(text.length, point + snippet.utf16.count)))
        if before.location == NSNotFound { return after.location == NSNotFound ? nil : after.location }
        if after.location == NSNotFound || point - before.location <= after.location - point { return before.location }
        return after.location
    }

    // MARK: - Minimal UTF-16 Replacement Helper

    package static func minimalUTF16Replacement(
        from old: String,
        to new: String
    ) -> (range: NSRange, replacement: String) {
        let oldNS = old as NSString
        let newNS = new as NSString
        let oldLen = oldNS.length
        let newLen = newNS.length

        var prefix = 0
        let minLen = min(oldLen, newLen)
        while prefix < minLen, oldNS.character(at: prefix) == newNS.character(at: prefix) {
            prefix += 1
        }
        // Keep the prefix boundary on a valid composed character boundary in both strings.
        while prefix > 0 {
            let oldSafe = UTF16TextUtilities.snapToInsertionBoundary(prefix, in: oldNS)
            let newSafe = UTF16TextUtilities.snapToInsertionBoundary(prefix, in: newNS)
            let snapped = min(oldSafe, newSafe)
            guard snapped < prefix else {
                break
            }
            prefix = snapped
        }

        var oldSuffixEnd = oldLen
        var newSuffixEnd = newLen
        while oldSuffixEnd > prefix,
              newSuffixEnd > prefix,
              oldNS.character(at: oldSuffixEnd - 1) == newNS.character(at: newSuffixEnd - 1) {
            oldSuffixEnd -= 1
            newSuffixEnd -= 1
        }
        // Keep the suffix boundary on a valid composed character boundary in both strings.
        while oldSuffixEnd < oldLen && newSuffixEnd < newLen {
            let oldComposed = oldNS.rangeOfComposedCharacterSequence(at: oldSuffixEnd)
            let oldDelta = oldComposed.location != NSNotFound && oldComposed.location < oldSuffixEnd
                ? NSMaxRange(oldComposed) - oldSuffixEnd
                : 0
            let newComposed = newNS.rangeOfComposedCharacterSequence(at: newSuffixEnd)
            let newDelta = newComposed.location != NSNotFound && newComposed.location < newSuffixEnd
                ? NSMaxRange(newComposed) - newSuffixEnd
                : 0
            let delta = max(oldDelta, newDelta)
            guard delta > 0 else {
                break
            }
            let maxStep = min(oldLen - oldSuffixEnd, newLen - newSuffixEnd)
            let step = min(delta, maxStep)
            oldSuffixEnd += step
            newSuffixEnd += step
        }

        let replaceRange = NSRange(location: prefix, length: max(0, oldSuffixEnd - prefix))
        let replacement = newNS.substring(with: NSRange(location: prefix, length: max(0, newSuffixEnd - prefix)))
        return (replaceRange, replacement)
    }
}
