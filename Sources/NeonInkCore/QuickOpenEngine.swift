import Foundation

public struct QuickOpenResult: Identifiable, Hashable, Sendable {
    public let item: DocumentItem
    public let libraryName: String
    public let isDuplicateFileName: Bool
    public let score: Int

    public var id: DocumentID { item.id }

    public init(
        item: DocumentItem,
        libraryName: String,
        isDuplicateFileName: Bool,
        score: Int
    ) {
        self.item = item
        self.libraryName = libraryName
        self.isDuplicateFileName = isDuplicateFileName
        self.score = score
    }
}

public enum QuickOpenEngine {
    public static func search(
        query: String,
        libraries: [LibraryRecord],
        documentsByLibrary: [UUID: [DocumentItem]],
        scopeLibraryID: UUID?,
        exactNamesOnly: Bool = false
    ) -> [QuickOpenResult] {
        let activeLibraries = libraries.filter { scopeLibraryID == nil || $0.id == scopeLibraryID }
        let libraryNameMap = Dictionary(uniqueKeysWithValues: libraries.map { ($0.id, $0.displayName) })

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let needle = trimmed.lowercased()
        var allItems: [DocumentItem] = []
        for lib in activeLibraries {
            if let docs = documentsByLibrary[lib.id] {
                if exactNamesOnly {
                    allItems.append(contentsOf: docs.filter { exactName($0.fileName.lowercased(), needle: needle) })
                } else {
                    allItems.append(contentsOf: docs)
                }
            }
        }

        // Count filename duplicates across the searched set
        var fileNameCounts: [String: Int] = [:]
        for item in allItems {
            fileNameCounts[item.fileName.lowercased(), default: 0] += 1
        }

        if trimmed.isEmpty {
            return allItems.map { item in
                QuickOpenResult(
                    item: item,
                    libraryName: libraryNameMap[item.libraryID] ?? "Library",
                    isDuplicateFileName: (fileNameCounts[item.fileName.lowercased()] ?? 0) > 1,
                    score: 0
                )
            }
        }

        let tokens = needle.split(whereSeparator: \.isWhitespace).map(String.init)
        var results: [QuickOpenResult] = []
        results.reserveCapacity(min(allItems.count, 100))

        for item in allItems {
            let libName = libraryNameMap[item.libraryID] ?? ""
            let score = scoreMatch(
                needle: needle,
                tokens: tokens,
                fileName: item.fileName.lowercased(),
                title: item.title.lowercased(),
                relativePath: item.relativePath.lowercased(),
                libraryName: libName.lowercased()
            )
            if score > 0 {
                results.append(
                    QuickOpenResult(
                        item: item,
                        libraryName: libName,
                        isDuplicateFileName: (fileNameCounts[item.fileName.lowercased()] ?? 0) > 1,
                        score: score
                    )
                )
            }
        }

        results.sort { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.item.fileName != rhs.item.fileName {
                return lhs.item.fileName.localizedStandardCompare(rhs.item.fileName) == .orderedAscending
            }
            if lhs.libraryName != rhs.libraryName {
                return lhs.libraryName.localizedStandardCompare(rhs.libraryName) == .orderedAscending
            }
            return lhs.item.relativePath.localizedStandardCompare(rhs.item.relativePath) == .orderedAscending
        }
        return results
    }

    public static func exactName(_ name: String, needle: String) -> Bool {
        name == needle || name.lastIndex(of: ".").map { name[..<$0] == needle } == true
    }

    private static func scoreMatch(
        needle: String,
        tokens: [String],
        fileName: String,
        title: String,
        relativePath: String,
        libraryName: String
    ) -> Int {
        let combined = "\(libraryName)/\(relativePath)"

        if exactName(fileName, needle: needle) { return 1200 }

        // Every whitespace-separated token must match somewhere in combined
        if tokens.count > 1 {
            var total = 0
            for token in tokens {
                if fileName.contains(token) {
                    total += 40
                } else if relativePath.contains(token) {
                    total += 25
                } else if libraryName.contains(token) {
                    total += 15
                } else if subsequenceScore(token, in: combined) > 0 {
                    total += 10
                } else {
                    return 0
                }
            }
            return total
        }

        // Single-token scoring hierarchy
        if title == needle || fileName == needle {
            return 1000
        }
        if fileName.hasPrefix(needle) || title.hasPrefix(needle) {
            return 800 - min(fileName.count, 100)
        }
        if fileName.contains(needle) {
            return 600 - min(fileName.count, 100)
        }
        if relativePath.contains(needle) {
            return 400 - min(relativePath.count, 100)
        }
        if libraryName.contains(needle) {
            return 250
        }
        let fuzzyFile = subsequenceScore(needle, in: fileName)
        if fuzzyFile > 0 {
            return 300 + min(99, fuzzyFile)
        }
        let fuzzyPath = subsequenceScore(needle, in: combined)
        if fuzzyPath > 0 {
            return 100 + min(99, fuzzyPath)
        }
        return 0
    }

    private static func subsequenceScore(_ needle: String, in haystack: String) -> Int {
        var needleIdx = needle.startIndex
        var hayIdx = haystack.startIndex
        var consecutive = 0
        var bonus = 0

        while needleIdx < needle.endIndex && hayIdx < haystack.endIndex {
            if needle[needleIdx] == haystack[hayIdx] {
                consecutive += 1
                bonus += consecutive * 3
                needleIdx = needle.index(after: needleIdx)
            } else {
                consecutive = 0
            }
            hayIdx = haystack.index(after: hayIdx)
        }
        return needleIdx == needle.endIndex ? max(1, bonus) : 0
    }
}
