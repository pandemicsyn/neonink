import Foundation

enum DocumentWriteDiffBuilder {
    /// Renders a bounded unified diff and statistics from raw prior/proposed bytes.
    static func buildDiff(
        priorData: Data?,
        newData: Data,
        relativePath: String,
        format: DocumentFormat,
        isCreate: Bool,
        maxDiffBytes: Int
    ) -> DocumentWriteDiff {
        let priorBytesCount = priorData?.count ?? 0
        let newBytesCount = newData.count

        if let priorData, priorData == newData {
            return DocumentWriteDiff(
                unifiedDiff: "",
                truncated: false,
                addedLines: 0,
                removedLines: 0,
                totalHunks: 0,
                hasChanges: false,
                priorBytes: priorBytesCount,
                newBytes: newBytesCount
            )
        }

        let priorText = priorData.map { String(decoding: $0, as: UTF8.self) } ?? ""
        let newText = String(decoding: newData, as: UTF8.self)

        let engineResult = DocumentDiffEngine.diff(
            prior: priorText,
            current: newText,
            format: format
        )

        let fromHeader = isCreate ? "--- /dev/null\n" : "--- a/\(relativePath)\n"
        let toHeader = "+++ b/\(relativePath)\n"

        func noteOnly(_ note: String, truncated: Bool) -> DocumentWriteDiff {
            let (bounded, wasTruncated) = truncateUTF8Scalars("\(fromHeader)\(toHeader)# \(note)\n", maxBytes: maxDiffBytes)
            return DocumentWriteDiff(
                unifiedDiff: bounded,
                truncated: wasTruncated || truncated,
                addedLines: engineResult.summary.addedLines,
                removedLines: engineResult.summary.removedLines,
                totalHunks: engineResult.summary.totalHunks,
                hasChanges: true,
                priorBytes: priorBytesCount,
                newBytes: newBytesCount
            )
        }

        if engineResult.summary.hasLineEndingOnlyChanges {
            return noteOnly("Only line endings changed", truncated: false)
        }

        if engineResult.isBoundedFallback {
            return noteOnly("Diff preview truncated (document exceeds inline diff budget)", truncated: true)
        }

        if engineResult.hunks.isEmpty {
            // Bytes differed (e.g. BOM-only change) even though decoded lines matched.
            return noteOnly("Document metadata or byte encoding changed", truncated: engineResult.isTruncated)
        }

        var output = ""
        var currentBytes = 0
        var truncated = engineResult.isTruncated

        func appendLine(_ line: String) -> Bool {
            let lineBytes = line.utf8.count
            if currentBytes + lineBytes > maxDiffBytes {
                truncated = true
                return false
            }
            output.append(line)
            currentBytes += lineBytes
            return true
        }

        if appendLine(fromHeader), appendLine(toHeader) {
            hunkLoop: for hunk in engineResult.hunks {
                let hunkHeader = "\(hunk.headerRangeLabel)\n"
                guard appendLine(hunkHeader) else { break hunkLoop }
                for line in hunk.lines {
                    let prefix: String
                    switch line.kind {
                    case .context: prefix = " "
                    case .removed: prefix = "-"
                    case .added: prefix = "+"
                    }
                    let rendered = "\(prefix)\(line.text)\n"
                    guard appendLine(rendered) else { break hunkLoop }
                }
            }
        }

        return DocumentWriteDiff(
            unifiedDiff: output,
            truncated: truncated,
            addedLines: engineResult.summary.addedLines,
            removedLines: engineResult.summary.removedLines,
            totalHunks: engineResult.summary.totalHunks,
            hasChanges: true,
            priorBytes: priorBytesCount,
            newBytes: newBytesCount
        )
    }
}
