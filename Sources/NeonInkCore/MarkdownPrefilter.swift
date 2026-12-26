import Foundation

/// Decides which Markdown passes a note needs. These run over the whole note on
/// every open and index, so scan bytes directly. Foundation and Swift collection searches
/// can take longer here than parsing the Markdown.
enum MarkdownPrefilter {
    static func hasWikiMarker(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return false }
            return memmem(base, bytes.count, "[[", 2) != nil
        }
    }

    /// Matches `#([\p{L}\p{N}_-])`.
    static func hasTagCandidate(_ text: String) -> Bool {
        anyByte(35, in: text) { bytes, hash in
            let next = hash + 1
            guard next < bytes.count else { return false }
            switch bytes[next] {
            case 48...57, 65...90, 97...122, 45, 95: return true
            case 0..<128: return false
            default:
                let scalar = String(decoding: bytes[next..<min(next + 4, bytes.count)], as: UTF8.self).unicodeScalars.first
                switch scalar?.properties.generalCategory {
                case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                     .decimalNumber, .letterNumber, .otherNumber: return true
                default: return false
                }
            }
        }
    }

    /// Looks for `://open?`. Callers still check the scheme, whose letters can
    /// match non-ASCII case variants.
    static func mayHaveNoteLink(_ text: String) -> Bool {
        let suffix = Array("://open?".utf8)
        return anyByte(58, in: text) { bytes, colon in
            guard colon + suffix.count <= bytes.count else { return false }
            return suffix.indices.allSatisfy { index in
                let byte = bytes[colon + index]
                return ((65...90).contains(byte) ? byte + 32 : byte) == suffix[index]
            }
        }
    }

    private static func anyByte(_ byte: Int32, in text: String, matches: (UnsafeBufferPointer<UInt8>, Int) -> Bool) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return false }
            var offset = 0
            while offset < bytes.count, let hit = memchr(base + offset, byte, bytes.count - offset) {
                let position = UnsafeRawPointer(base).distance(to: hit)
                if matches(bytes, position) { return true }
                offset = position + 1
            }
            return false
        }
    }
}
