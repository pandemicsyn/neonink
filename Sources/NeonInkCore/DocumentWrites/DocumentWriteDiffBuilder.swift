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

        if engineResult.summary.hasLineEndingOnlyChanges {
            let note = fromHeader + toHeader + "# Only line endings changed\n"
            let (bounded, wasTruncated) = truncateUTF8(note, maxBytes: maxDiffBytes)
            return DocumentWriteDiff(
                unifiedDiff: bounded,
                truncated: wasTruncated,
                addedLines: 0,
                removedLines: 0,
                totalHunks: 0,
                hasChanges: true,
                priorBytes: priorBytesCount,
                newBytes: newBytesCount
            )
        }

        if engineResult.isBoundedFallback {
            let summaryNote = fromHeader + toHeader + "# Diff preview truncated (document exceeds inline diff budget)\n"
            let (bounded, _) = truncateUTF8(summaryNote, maxBytes: maxDiffBytes)
            return DocumentWriteDiff(
                unifiedDiff: bounded,
                truncated: true,
                addedLines: engineResult.summary.addedLines,
                removedLines: engineResult.summary.removedLines,
                totalHunks: engineResult.summary.totalHunks,
                hasChanges: true,
                priorBytes: priorBytesCount,
                newBytes: newBytesCount
            )
        }

        if engineResult.hunks.isEmpty {
            // Bytes differed (e.g. BOM-only change) even though decoded lines matched.
            let note = fromHeader + toHeader + "# Document metadata or byte encoding changed\n"
            let (bounded, wasTruncated) = truncateUTF8(note, maxBytes: maxDiffBytes)
            return DocumentWriteDiff(
                unifiedDiff: bounded,
                truncated: wasTruncated || engineResult.isTruncated,
                addedLines: engineResult.summary.addedLines,
                removedLines: engineResult.summary.removedLines,
                totalHunks: engineResult.summary.totalHunks,
                hasChanges: true,
                priorBytes: priorBytesCount,
                newBytes: newBytesCount
            )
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
                    let rendered = "\(prefix)\(line.displayText)\n"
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

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> (String, Bool) {
        if text.utf8.count <= maxBytes {
            return (text, false)
        }
        var result = ""
        var used = 0
        for scalar in text.unicodeScalars {
            let scalarLen = scalar.utf8.count
            if used + scalarLen > maxBytes {
                break
            }
            result.unicodeScalars.append(scalar)
            used += scalarLen
        }
        return (result, true)
    }
}
