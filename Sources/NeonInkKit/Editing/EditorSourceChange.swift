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

    package func offset(_ original: Int, trailing: Bool = false) -> Int {
        let position = max(0, min(original, old.length))
        if position < prefix || (trailing && position == prefix) { return position }
        if position >= oldEnd { return newEnd + position - oldEnd }

        // Several disjoint edits can leave the paragraph in between unchanged.
        let line = old.paragraphRange(for: NSRange(location: position, length: 0))
        let projected = min(position, newEnd)
        if line.length > 1 {
            let snippet = old.substring(with: line)
            let match = Self.nearest(snippet, in: new, to: max(0, projected - (position - line.location)))
            if let match { return match + position - line.location }
        }
        return projected
    }

    package func remap(_ selection: EditorSelection) -> EditorSelection {
        let start = offset(selection.location)
        let end = selection.isEmpty ? start : offset(selection.endLocation, trailing: true)
        var range = NSRange(location: start, length: max(0, end - start))
        // An insertion beginning with the same characters as the selection
        // can make the common prefix end partway through that selection.
        if !selection.isEmpty, selection.endLocation <= old.length, range.length != selection.length,
           let match = Self.nearest(old.substring(with: selection.nsRange), in: new, to: start) {
            range = NSRange(location: match, length: selection.length)
        }
        return EditorSelection(EditorSelection.safeRange(range, in: new))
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
            guard step > 0 else {
                break
            }
            oldSuffixEnd += step
            newSuffixEnd += step
        }

        let replaceRange = NSRange(location: prefix, length: max(0, oldSuffixEnd - prefix))
        let replacement = newNS.substring(with: NSRange(location: prefix, length: max(0, newSuffixEnd - prefix)))
        return (replaceRange, replacement)
    }
}
