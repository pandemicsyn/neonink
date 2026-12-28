import Darwin
import Foundation
@testable import NeonInkCore
import XCTest

final class MCPWriteServiceTests: XCTestCase {
    // MARK: - Fixtures & Helpers

    private enum TestResolverError: Error, Equatable {
        case sectionNotFound(String)
        case ambiguousSection(String)
    }

    private var tempRoot: URL!
    private var libraryRoot: URL!
    private var outsideRoot: URL!
    private var stateURL: URL!
    private var library: LibraryRecord!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeonInkMCPWriteTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempRoot = base

        libraryRoot = base.appendingPathComponent("Library", isDirectory: true)
        outsideRoot = base.appendingPathComponent("OutsideSecret", isDirectory: true)
        let stateDir = base.appendingPathComponent("AppState", isDirectory: true)
        try FileManager.default.createDirectory(at: libraryRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outsideRoot, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)

        stateURL = stateDir.appendingPathComponent("state.json", isDirectory: false)
        library = LibraryRecord(
            displayName: "SharedDocs",
            rootPath: libraryRoot.path,
            exclusions: LibraryRecord.defaultExclusions + ["private", "*.draft.md"]
        )
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    private func writeBytes(_ data: Data, relativePath: String, in root: URL? = nil) throws -> URL {
        let base = root ?? libraryRoot!
        let url = base.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: url, options: .atomic)
        return url
    }

    private func writeUTF8(_ text: String, relativePath: String, in root: URL? = nil) throws -> URL {
        try writeBytes(Data(text.utf8), relativePath: relativePath, in: root)
    }

    /// Real UTF-8 byte-range Markdown section fixture resolver (ATX headings outside fenced code blocks).
    /// Section IDs have the form `"rev:<sha256>:heading:<exact title>"` or `"idx:<zero-based-index>"`.
    private static func fixtureResolveSection(in data: Data, sectionID: String) throws -> Range<Int> {
        let sections = extractSections(in: data)
        if sectionID.hasPrefix("idx:"), let index = Int(sectionID.dropFirst(4)) {
            guard sections.indices.contains(index) else {
                throw TestResolverError.sectionNotFound(sectionID)
            }
            return sections[index].range
        }

        let currentRev = DocumentRevisionHasher.sha256Hex(data: data)
        let revPrefix = "rev:\(currentRev):heading:"
        if sectionID.hasPrefix(revPrefix) {
            let title = String(sectionID.dropFirst(revPrefix.count))
            let matches = sections.filter { $0.title == title }
            if matches.isEmpty {
                throw TestResolverError.sectionNotFound(sectionID)
            }
            if matches.count > 1 {
                throw TestResolverError.ambiguousSection(sectionID)
            }
            return matches[0].range
        }

        throw TestResolverError.sectionNotFound(sectionID)
    }

    private struct FixtureSection {
        let level: Int
        let title: String
        let range: Range<Int>
    }

    private static func extractSections(in data: Data) -> [FixtureSection] {
        let bytes = Array(data)
        let count = bytes.count
        var lineStarts: [Int] = []
        var lineEnds: [Int] = []
        var pos = 0
        while pos < count {
            lineStarts.append(pos)
            var end = pos
            while end < count && bytes[end] != 0x0A && bytes[end] != 0x0D {
                end += 1
            }
            lineEnds.append(end)
            if end < count {
                if bytes[end] == 0x0D && end + 1 < count && bytes[end + 1] == 0x0A {
                    pos = end + 2
                } else {
                    pos = end + 1
                }
            } else {
                pos = end
            }
        }

        var headings: [(level: Int, title: String, startByte: Int)] = []
        var inFence = false
        for i in 0..<lineStarts.count {
            let start = lineStarts[i]
            let end = lineEnds[i]
            // Strip optional UTF-8 BOM on line 0
            let effectiveStart = (i == 0 && end - start >= 3 &&
                bytes[start] == 0xEF && bytes[start + 1] == 0xBB && bytes[start + 2] == 0xBF)
                ? start + 3 : start
            let line = String(decoding: bytes[effectiveStart..<end], as: UTF8.self)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                inFence.toggle()
                continue
            }
            guard !inFence else { continue }
            var level = 0
            for ch in line {
                if ch == "#" {
                    level += 1
                } else {
                    break
                }
            }
            if (1...6).contains(level), line.count > level {
                let afterHashes = line.dropFirst(level)
                if afterHashes.first == " " || afterHashes.first == "\t" {
                    let title = afterHashes.trimmingCharacters(in: .whitespaces)
                    headings.append((level: level, title: title, startByte: effectiveStart))
                }
            }
        }

        var result: [FixtureSection] = []
        for idx in 0..<headings.count {
            let current = headings[idx]
            var endByte = count
            for nextIdx in (idx + 1)..<headings.count {
                if headings[nextIdx].level <= current.level {
                    endByte = headings[nextIdx].startByte
                    break
                }
            }
            result.append(FixtureSection(level: current.level, title: current.title, range: current.startByte..<endByte))
        }
        return result
    }

    // MARK: - Public Signature & Contract Tests

    func testExactEightParameterPublicSignatureCompilesAndRuns() throws {
        let applyRef: (
            LibraryRecord,
            String,
            String?,
            String,
            String?,
            Bool,
            @Sendable (Data, String) throws -> Range<Int>,
            @Sendable () throws -> LibraryRecord
        ) throws -> MCPWriteResult = MCPWriteService.apply

        let lib = library!
        let result = try applyRef(
            lib,
            "notes/welcome.md",
            nil,
            "# Welcome\n\nCreated via 8-param API.\n",
            nil,
            true,
            Self.fixtureResolveSection,
            { lib }
        )

        XCTAssertTrue(result.preview)
        XCTAssertFalse(result.applied)
        XCTAssertEqual(result.operation, .create)
        XCTAssertEqual(result.path, "notes/welcome.md")
        XCTAssertEqual(result.format, .markdown)
        XCTAssertNil(result.previousRevision)
        XCTAssertEqual(result.revision.count, 64)
        XCTAssertEqual(result.revision, result.revision.lowercased())
        XCTAssertEqual(try allEntries(in: libraryRoot), [])
    }

    func testCreateMarkdownAndHTMLAndNoClobberConflictWithFreshRevision() throws {
        let lib = library!
        let mdContent = "# Migration Plan\n\n## Rollback\n\nRestore snapshot.\n"
        let mdResult = try MCPWriteService.apply(
            library: lib,
            path: "plans/v1/migration.md",
            expectedRevision: nil,
            content: mdContent,
            sectionID: nil,
            preview: false,
            stateURL: stateURL,
            resolveSection: Self.fixtureResolveSection,
            reauthorize: { lib }
        )

        XCTAssertFalse(mdResult.preview)
        XCTAssertTrue(mdResult.applied)
        XCTAssertEqual(mdResult.operation, .create)
        XCTAssertNil(mdResult.previousRevision)
        XCTAssertEqual(mdResult.revision, DocumentRevisionHasher.sha256Hex(data: Data(mdContent.utf8)))
        XCTAssertTrue(mdResult.diff.unifiedDiff.contains("--- /dev/null"))
        XCTAssertTrue(mdResult.diff.unifiedDiff.contains("+++ b/plans/v1/migration.md"))

        let writtenMD = try Data(contentsOf: libraryRoot.appendingPathComponent("plans/v1/migration.md"))
        XCTAssertEqual(writtenMD, Data(mdContent.utf8))

        // Attempt to create the same file again -> no clobber, typed conflict with fresh revision!
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "plans/v1/migration.md",
                expectedRevision: nil,
                content: "# Clobber attempt\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.conflict(let conflict) = error else {
                return XCTFail("Expected conflict, got \(error)")
            }
            XCTAssertEqual(conflict.libraryID, lib.id)
            XCTAssertEqual(conflict.path, "plans/v1/migration.md")
            XCTAssertEqual(conflict.reason, .alreadyExists)
            XCTAssertNil(conflict.expectedRevision)
            XCTAssertEqual(conflict.currentRevision, mdResult.revision)
        }
        XCTAssertEqual(
            try Data(contentsOf: libraryRoot.appendingPathComponent("plans/v1/migration.md")),
            Data(mdContent.utf8)
        )

        // Create HTML report
        let htmlContent = "<!doctype html>\n<html><body><h1>Benchmark</h1></body></html>\n"
        let htmlResult = try MCPWriteService.apply(
            library: lib,
            path: "reports/bench.html",
            expectedRevision: nil,
            content: htmlContent,
            sectionID: nil,
            preview: false,
            stateURL: stateURL,
            resolveSection: Self.fixtureResolveSection,
            reauthorize: { lib }
        )
        XCTAssertEqual(htmlResult.format, .html)
        XCTAssertEqual(htmlResult.operation, .create)
        XCTAssertEqual(htmlResult.revision, DocumentRevisionHasher.sha256Hex(data: Data(htmlContent.utf8)))
        XCTAssertEqual(
            try Data(contentsOf: libraryRoot.appendingPathComponent("reports/bench.html")),
            Data(htmlContent.utf8)
        )

        // Verify zero lock or metadata files were placed inside the user library
        let libraryEntries = try allEntries(in: libraryRoot)
        XCTAssertEqual(
            libraryEntries,
            ["plans", "plans/v1", "plans/v1/migration.md", "reports", "reports/bench.html"]
        )
        // Lock files live outside library under stateURL's MCP/locks directory
        let lockDir = DocumentWriteLockDirectory.lockDirectoryURL(stateURL: stateURL)
        let lockFiles = try FileManager.default.contentsOfDirectory(atPath: lockDir.path)
        XCTAssertFalse(lockFiles.isEmpty)
        XCTAssertTrue(lockFiles.allSatisfy { $0.hasSuffix(".lock") })
    }

    func testWriteContractInvalidCombinations() throws {
        let lib = library!
        let mdURL = try writeUTF8("# Title\n\n## Intro\n\nBody.\n", relativePath: "doc.md")
        let mdRev = DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: mdURL))
        let htmlURL = try writeUTF8("<html><body>Hi</body></html>\n", relativePath: "report.html")
        let htmlRev = DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: htmlURL))

        // 1. Create (nil revision) with sectionID -> invalidOperation
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "new.md",
                expectedRevision: nil,
                content: "# New\n",
                sectionID: "idx:0",
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.invalidOperation = error else {
                return XCTFail("Expected invalidOperation, got \(error)")
            }
        }

        // 2. Markdown edit without sectionID -> invalidOperation (complete replacement is HTML-only)
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "doc.md",
                expectedRevision: mdRev,
                content: "# Replaced\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.invalidOperation = error else {
                return XCTFail("Expected invalidOperation, got \(error)")
            }
        }

        // 3. HTML edit WITH sectionID -> invalidOperation
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "report.html",
                expectedRevision: htmlRev,
                content: "<html><body>New</body></html>\n",
                sectionID: "idx:0",
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.invalidOperation = error else {
                return XCTFail("Expected invalidOperation, got \(error)")
            }
        }

        // 4. Empty expectedRevision -> invalidOperation
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "report.html",
                expectedRevision: "   ",
                content: "<html></html>",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.invalidOperation = error else {
                return XCTFail("Expected invalidOperation, got \(error)")
            }
        }

        // 5. Empty sectionID -> invalidOperation
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "doc.md",
                expectedRevision: mdRev,
                content: "## Intro\n",
                sectionID: "",
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.invalidOperation = error else {
                return XCTFail("Expected invalidOperation, got \(error)")
            }
        }

        // 6. Edit missing file -> fileNotFound
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "missing.html",
                expectedRevision: htmlRev,
                content: "<html></html>",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .fileNotFound(path: "missing.html"))
        }
    }

    // MARK: - Preview With Zero Mutation

    func testPreviewReturnsDiffAndRevisionWithoutAnyMutation() throws {
        let lib = library!
        let original = "# Plan\n\n## Rollout\n\nStep 1.\n\n## Metrics\n\nLatency.\n"
        let fileURL = try writeUTF8(original, relativePath: "plan.md")
        let initialData = try Data(contentsOf: fileURL)
        let initialRev = DocumentRevisionHasher.sha256Hex(data: initialData)
        let initialIdentity = LibraryFileSystem.fileIdentity(of: fileURL)

        let previewResult = try MCPWriteService.apply(
            library: lib,
            path: "plan.md",
            expectedRevision: initialRev,
            content: "## Rollout\n\nStep 1.\nStep 2: Rollback plan.\n\n",
            sectionID: "rev:\(initialRev):heading:Rollout",
            preview: true,
            stateURL: stateURL,
            resolveSection: Self.fixtureResolveSection,
            reauthorize: { lib }
        )

        XCTAssertTrue(previewResult.preview)
        XCTAssertFalse(previewResult.applied)
        XCTAssertEqual(previewResult.operation, .replaceSection)
        XCTAssertEqual(previewResult.previousRevision, initialRev)
        XCTAssertNotEqual(previewResult.revision, initialRev)
        XCTAssertTrue(previewResult.diff.hasChanges)
        XCTAssertGreaterThan(previewResult.diff.addedLines, 0)
        XCTAssertTrue(previewResult.diff.unifiedDiff.contains("+Step 2: Rollback plan."))

        // File on disk must be completely untouched (same bytes and same inode)
        XCTAssertEqual(try Data(contentsOf: fileURL), initialData)
        XCTAssertEqual(LibraryFileSystem.fileIdentity(of: fileURL), initialIdentity)
        // Preview must not create lock files either
        let lockDir = DocumentWriteLockDirectory.lockDirectoryURL(stateURL: stateURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockDir.path))
    }

    func testPreviewSerializesFullChangedLinesWithinByteBudget() {
        let prefix = String(repeating: "x", count: 4_100)
        func preview(_ budget: Int) -> DocumentWriteDiff {
            DocumentWriteDiffBuilder.buildDiff(
                priorData: Data((prefix + "OLD").utf8), newData: Data((prefix + "NEW").utf8),
                relativePath: "plan.md", format: .markdown, isCreate: false, maxDiffBytes: budget
            )
        }
        let full = preview(256 * 1024)
        XCTAssertFalse(full.truncated)
        XCTAssertTrue(full.unifiedDiff.contains("-" + prefix + "OLD\n+" + prefix + "NEW\n"))
        let limited = preview(full.unifiedDiff.utf8.count - 1)
        XCTAssertTrue(limited.truncated)
        XCTAssertLessThan(limited.unifiedDiff.utf8.count, full.unifiedDiff.utf8.count)
    }

    func testPreviewDiffRespectsMaxDiffBytesTruncation() throws {
        let lib = library!
        let longBody = (1...200).map { "Line \($0): synthetic benchmark payload for diff truncation." }.joined(separator: "\n") + "\n"
        let limits = MCPWriteLimits(maxDiffBytes: 300)

        let result = try MCPWriteService.apply(
            library: lib,
            path: "large.md",
            expectedRevision: nil,
            content: longBody,
            sectionID: nil,
            preview: true,
            stateURL: stateURL,
            limits: limits,
            resolveSection: Self.fixtureResolveSection,
            reauthorize: { lib }
        )

        XCTAssertTrue(result.diff.truncated)
        XCTAssertLessThanOrEqual(result.diff.unifiedDiff.utf8.count, 300)
        XCTAssertEqual(result.diff.addedLines, 200)
    }

    // MARK: - Byte & Line Ending Preservation

    func testMarkdownSectionReplacementPreservesUntouchedBytesBOMCRLFAndTrailingNewline() throws {
        let lib = library!

        // Build a file with UTF-8 BOM, CRLF line endings, trailing spaces, emoji, and raw non-UTF-8 bytes
        // inside an untouched prefix and suffix section!
        var prefixBytes = Data([0xEF, 0xBB, 0xBF]) // UTF-8 BOM
        prefixBytes.append(Data("# Document 🚀   \r\n\r\nUntouched raw bytes: ".utf8))
        prefixBytes.append(Data([0xFF, 0xFE])) // intentionally non-UTF-8 in untouched prefix
        prefixBytes.append(Data("\r\n\r\n".utf8))

        let middleSection = Data("## Target Section\r\nOld line 1.\r\n### Nested Sub\r\nOld nested.\r\n\r\n".utf8)

        var suffixBytes = Data("## Final Section\r\nKeep trailing spaces   \r\nRaw tail: ".utf8)
        suffixBytes.append(Data([0x80, 0xC0])) // intentionally non-UTF-8 in untouched suffix
        suffixBytes.append(Data("\r\n".utf8))

        var fullOriginal = Data()
        fullOriginal.append(prefixBytes)
        fullOriginal.append(middleSection)
        fullOriginal.append(suffixBytes)

        let fileURL = try writeBytes(fullOriginal, relativePath: "complex.md")
        let rev = DocumentRevisionHasher.sha256Hex(data: fullOriginal)
        let targetRange = prefixBytes.count..<(prefixBytes.count + middleSection.count)

        // Caller sends LF-only content WITHOUT a trailing newline!
        let incomingLF = "## Target Section\nNew line 1.\n### Nested Sub\nUpdated nested."

        let result = try MCPWriteService.apply(
            library: lib,
            path: "complex.md",
            expectedRevision: rev,
            content: incomingLF,
            sectionID: "sec-target",
            preview: false,
            stateURL: stateURL,
            resolveSection: { _, _ in targetRange },
            reauthorize: { lib }
        )

        let written = try Data(contentsOf: fileURL)
        XCTAssertEqual(result.revision, DocumentRevisionHasher.sha256Hex(data: written))

        XCTAssertEqual(written.prefix(prefixBytes.count), prefixBytes)
        XCTAssertEqual(written.suffix(suffixBytes.count), suffixBytes)

        // Replaced middle must use CRLF and end with CRLF so "## Final Section" stays on a fresh line!
        let expectedMiddle = Data("## Target Section\r\nNew line 1.\r\n### Nested Sub\r\nUpdated nested.\r\n".utf8)
        XCTAssertEqual(written, prefixBytes + expectedMiddle + suffixBytes)
    }

    func testMarkdownSectionReplacementNormalizesCRLFInputIntoLFDocument() throws {
        let lib = library!
        let original = "# Guide\n\n## Alpha\nOld A\n\n## Beta\nOld B\n"
        let fileURL = try writeUTF8(original, relativePath: "guide.md")
        let rev = DocumentRevisionHasher.sha256Hex(data: Data(original.utf8))

        let result = try MCPWriteService.apply(
            library: lib,
            path: "guide.md",
            expectedRevision: rev,
            content: "## Alpha\r\nNew A\r\n\r\n",
            sectionID: "rev:\(rev):heading:Alpha",
            preview: false,
            stateURL: stateURL,
            resolveSection: Self.fixtureResolveSection,
            reauthorize: { lib }
        )

        let written = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertEqual(written, "# Guide\n\n## Alpha\nNew A\n\n## Beta\nOld B\n")
        XCTAssertEqual(result.revision, DocumentRevisionHasher.sha256Hex(data: Data(written.utf8)))
    }

    func testHTMLReplacementPreservesCRLFLineEndingsAndBOM() throws {
        let lib = library!
        var original = Data([0xEF, 0xBB, 0xBF])
        original.append(Data("<!doctype html>\r\n<html>\r\n<body>Old</body>\r\n</html>\r\n".utf8))
        let fileURL = try writeBytes(original, relativePath: "report.html")
        let rev = DocumentRevisionHasher.sha256Hex(data: original)

        let result = try MCPWriteService.apply(
            library: lib,
            path: "report.html",
            expectedRevision: rev,
            content: "<!doctype html>\n<html>\n<body>New Report</body>\n</html>\n",
            sectionID: nil,
            preview: false,
            stateURL: stateURL,
            resolveSection: Self.fixtureResolveSection,
            reauthorize: { lib }
        )

        let written = try Data(contentsOf: fileURL)
        var expected = Data([0xEF, 0xBB, 0xBF])
        expected.append(Data("<!doctype html>\r\n<html>\r\n<body>New Report</body>\r\n</html>\r\n".utf8))
        XCTAssertEqual(written, expected)
        XCTAssertEqual(result.revision, DocumentRevisionHasher.sha256Hex(data: expected))
        XCTAssertEqual(result.operation, .replaceDocument)
    }

    func testPreservesFilePermissionsAndLeavesNoTempFiles() throws {
        let lib = library!
        let fileURL = try writeUTF8("<html><body>v1</body></html>\n", relativePath: "secure.html")
        XCTAssertEqual(Darwin.chmod(fileURL.path, 0o600), 0)
        let rev = DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: fileURL))

        _ = try MCPWriteService.apply(
            library: lib,
            path: "secure.html",
            expectedRevision: rev,
            content: "<html><body>v2</body></html>\n",
            sectionID: nil,
            preview: false,
            stateURL: stateURL,
            resolveSection: Self.fixtureResolveSection,
            reauthorize: { lib }
        )

        var st = stat()
        XCTAssertEqual(Darwin.lstat(fileURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let entries = try allEntries(in: libraryRoot)
        XCTAssertEqual(entries, ["secure.html"])
    }

    func testNoOpEditLeavesInodeUntouched() throws {
        let lib = library!
        let content = "<html><body>Same</body></html>\n"
        let fileURL = try writeUTF8(content, relativePath: "same.html")
        let rev = DocumentRevisionHasher.sha256Hex(data: Data(content.utf8))
        let beforeIdentity = LibraryFileSystem.fileIdentity(of: fileURL)

        let result = try MCPWriteService.apply(
            library: lib,
            path: "same.html",
            expectedRevision: rev,
            content: content,
            sectionID: nil,
            preview: false,
            stateURL: stateURL,
            resolveSection: Self.fixtureResolveSection,
            reauthorize: { lib }
        )

        XCTAssertTrue(result.applied)
        XCTAssertFalse(result.diff.hasChanges)
        XCTAssertEqual(result.diff.unifiedDiff, "")
        XCTAssertEqual(result.revision, rev)
        XCTAssertEqual(LibraryFileSystem.fileIdentity(of: fileURL), beforeIdentity)
    }

    // MARK: - Resolver Error Propagation & Range Validation

    func testAmbiguousHeadingResolverErrorPropagates() throws {
        let lib = library!
        let doc = "# Doc\n\n## Notes\nFirst.\n\n## Notes\nSecond.\n"
        let url = try writeUTF8(doc, relativePath: "ambig.md")
        let rev = DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: url))

        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "ambig.md",
                expectedRevision: rev,
                content: "## Notes\nUpdated.\n",
                sectionID: "rev:\(rev):heading:Notes",
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? TestResolverError, .ambiguousSection("rev:\(rev):heading:Notes"))
        }
    }

    func testInvalidSectionRangesRejected() throws {
        let lib = library!
        // Contains multi-byte emoji "🚀" (4 bytes) and CRLF
        let doc = "# Hi 🚀\r\nBody\r\n"
        let data = Data(doc.utf8)
        _ = try writeBytes(data, relativePath: "bounds.md")
        let rev = DocumentRevisionHasher.sha256Hex(data: data)

        // Find index inside multi-byte UTF-8 sequence for 🚀
        let emojiStart = "# Hi ".utf8.count
        let crlfIndex = "# Hi 🚀\r".utf8.count // points directly at \n after \r

        let badRanges: [Range<Int>] = [
            0..<0,                       // empty
            -1..<data.count,             // before start
            0..<(data.count + 1),        // past end
            (emojiStart + 1)..<data.count, // splits UTF-8 codepoint
            0..<crlfIndex                // splits CRLF
        ]

        for badRange in badRanges {
            XCTAssertThrowsError(
                try MCPWriteService.apply(
                    library: lib,
                    path: "bounds.md",
                    expectedRevision: rev,
                    content: "# Replacement\n",
                    sectionID: "bad-sec",
                    preview: false,
                    stateURL: stateURL,
                    resolveSection: { _, _ in badRange },
                    reauthorize: { lib }
                )
            ) { error in
                XCTAssertEqual(error as? MCPWriteError, .invalidSectionRange(sectionID: "bad-sec"))
            }
        }
    }

    // MARK: - Bounded Input Tests

    func testBoundedInputLimitsEnforced() throws {
        let lib = library!
        let limits = MCPWriteLimits(maxInputBytes: 64, maxFileBytes: 100)

        // 1. Incoming content exceeds maxInputBytes
        let oversizedContent = String(repeating: "a", count: 65)
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "too-big.md",
                expectedRevision: nil,
                content: oversizedContent,
                sectionID: nil,
                preview: true,
                stateURL: stateURL,
                limits: limits,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .inputTooLarge(actualBytes: 65, limitBytes: 64))
        }

        // 2. Existing file exceeds maxFileBytes
        let existingLarge = "# H\n" + String(repeating: "x", count: 120) + "\n"
        let largeURL = try writeUTF8(existingLarge, relativePath: "existing-large.md")
        let largeRev = DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: largeURL))
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "existing-large.md",
                expectedRevision: largeRev,
                content: "# H\nshort\n",
                sectionID: "idx:0",
                preview: false,
                stateURL: stateURL,
                limits: limits,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.inputTooLarge(_, let limit) = error else {
                return XCTFail("Expected inputTooLarge, got \(error)")
            }
            XCTAssertEqual(limit, 100)
        }

        // 3. Resulting spliced file exceeds maxFileBytes
        let existingSmall = "# H\n" + String(repeating: "y", count: 60) + "\n## S\na\n"
        let smallURL = try writeUTF8(existingSmall, relativePath: "grows.md")
        let smallRev = DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: smallURL))
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "grows.md",
                expectedRevision: smallRev,
                content: "## S\n" + String(repeating: "z", count: 55) + "\n",
                sectionID: "rev:\(smallRev):heading:S",
                preview: false,
                stateURL: stateURL,
                limits: limits,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            guard case MCPWriteError.inputTooLarge(let actual, let limit) = error else {
                return XCTFail("Expected inputTooLarge, got \(error)")
            }
            XCTAssertGreaterThan(actual, 100)
            XCTAssertEqual(limit, 100)
        }
    }

    // MARK: - Independent Security Guards (Path, Exclusions, Symlinks, Types)

    func testPathTraversalAndMalformedPathsRejected() {
        let lib = library!
        let badPaths = [
            "",
            "   ",
            "/etc/passwd.md",
            "../outside.md",
            "sub/../../outside.md",
            "./note.md",
            "sub/./note.md",
            "sub//note.md",
            "sub/",
            "sub\\note.md",
            "bad\0name.md",
            "bad\nname.md"
        ]

        for bad in badPaths {
            XCTAssertThrowsError(
                try MCPWriteService.apply(
                    library: lib,
                    path: bad,
                    expectedRevision: nil,
                    content: "# Test\n",
                    sectionID: nil,
                    preview: false,
                    stateURL: stateURL,
                    resolveSection: Self.fixtureResolveSection,
                    reauthorize: { lib }
                ),
                "Expected path '\(bad)' to be rejected"
            ) { error in
                guard case MCPWriteError.invalidPath = error else {
                    return XCTFail("Expected invalidPath for '\(bad)', got \(error)")
                }
            }
        }
    }

    func testExcludedAndHiddenPathsRejected() {
        let lib = library!
        let excludedPaths = [
            ".hidden.md",
            ".git/note.md",
            "docs/.secret/note.md",
            "node_modules/pkg/README.md",
            "build/report.html",
            "private/secret.md",
            "notes/wip.draft.md"
        ]

        for path in excludedPaths {
            XCTAssertThrowsError(
                try MCPWriteService.apply(
                    library: lib,
                    path: path,
                    expectedRevision: nil,
                    content: "# Blocked\n",
                    sectionID: nil,
                    preview: false,
                    stateURL: stateURL,
                    resolveSection: Self.fixtureResolveSection,
                    reauthorize: { lib }
                ),
                "Expected excluded path '\(path)' to be rejected"
            ) { error in
                XCTAssertEqual(error as? MCPWriteError, .excludedPath(path: path))
            }
        }
    }

    func testUnsupportedFileTypesRejected() {
        let lib = library!
        let unsupported = [
            "notes.txt",
            "script.sh",
            "app.swift",
            "data.json",
            "image.svg",
            "README",
            "report.xhtml"
        ]

        for path in unsupported {
            XCTAssertThrowsError(
                try MCPWriteService.apply(
                    library: lib,
                    path: path,
                    expectedRevision: nil,
                    content: "hello",
                    sectionID: nil,
                    preview: false,
                    stateURL: stateURL,
                    resolveSection: Self.fixtureResolveSection,
                    reauthorize: { lib }
                )
            ) { error in
                XCTAssertEqual(error as? MCPWriteError, .unsupportedFileType(path: path))
            }
        }
    }

    func testSymlinkEscapesInternalSymlinksDanglingSymlinksAndSpecialFilesRejected() throws {
        let lib = library!
        let outsideFile = try writeUTF8("<html><body>Secret</body></html>\n", relativePath: "secret.html", in: outsideRoot)
        let outsideRev = DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: outsideFile))
        let insideFile = try writeUTF8("<html><body>Inside</body></html>\n", relativePath: "real.html")
        let insideRev = DocumentRevisionHasher.sha256Hex(data: try Data(contentsOf: insideFile))

        // 1. Leaf symlink escaping outside library (edit & preview)
        let escapeLeaf = libraryRoot.appendingPathComponent("escape.html")
        try FileManager.default.createSymbolicLink(at: escapeLeaf, withDestinationURL: outsideFile)
        for isPreview in [true, false] {
            XCTAssertThrowsError(
                try MCPWriteService.apply(
                    library: lib,
                    path: "escape.html",
                    expectedRevision: outsideRev,
                    content: "<html><body>Pwned</body></html>\n",
                    sectionID: nil,
                    preview: isPreview,
                    stateURL: stateURL,
                    resolveSection: Self.fixtureResolveSection,
                    reauthorize: { lib }
                )
            ) { error in
                XCTAssertEqual(error as? MCPWriteError, .symlinkNotAllowed(path: "escape.html"))
            }
        }
        XCTAssertEqual(try String(contentsOf: outsideFile, encoding: .utf8), "<html><body>Secret</body></html>\n")

        // 2. Internal leaf symlink pointing inside library
        let internalLeaf = libraryRoot.appendingPathComponent("alias.html")
        try FileManager.default.createSymbolicLink(at: internalLeaf, withDestinationURL: insideFile)
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "alias.html",
                expectedRevision: insideRev,
                content: "<html><body>Mutated</body></html>\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .symlinkNotAllowed(path: "alias.html"))
        }
        XCTAssertEqual(try String(contentsOf: insideFile, encoding: .utf8), "<html><body>Inside</body></html>\n")

        // 3. Dangling symlink pointing outside library on CREATE -> must NOT create outside file!
        let danglingTarget = outsideRoot.appendingPathComponent("should-not-exist.md")
        let danglingLink = libraryRoot.appendingPathComponent("dangling.md")
        try FileManager.default.createSymbolicLink(at: danglingLink, withDestinationURL: danglingTarget)
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "dangling.md",
                expectedRevision: nil,
                content: "# Escape\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .symlinkNotAllowed(path: "dangling.md"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: danglingTarget.path))

        // 4. Intermediate directory symlink escaping outside library (create & edit)
        let dirEscape = libraryRoot.appendingPathComponent("linked-dir")
        try FileManager.default.createSymbolicLink(at: dirEscape, withDestinationURL: outsideRoot)
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "linked-dir/new.md",
                expectedRevision: nil,
                content: "# Escape\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .symlinkNotAllowed(path: "linked-dir/new.md"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: outsideRoot.appendingPathComponent("new.md").path))

        // 5. Directory at file path -> invalidFileType
        let dirAsFile = libraryRoot.appendingPathComponent("folder.md")
        try FileManager.default.createDirectory(at: dirAsFile, withIntermediateDirectories: true)
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "folder.md",
                expectedRevision: nil,
                content: "# Not a dir\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .invalidFileType(path: "folder.md"))
        }

        // 6. Regular file blocking ancestor directory -> invalidFileType
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "real.html/child.md",
                expectedRevision: nil,
                content: "# Blocked\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .invalidFileType(path: "real.html/child.md"))
        }

        // 7. Named pipe (FIFO) at target path -> must not block and must reject as invalidFileType
        let fifoPath = libraryRoot.appendingPathComponent("pipe.html").path
        XCTAssertEqual(Darwin.mkfifo(fifoPath, 0o600), 0)
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: lib,
                path: "pipe.html",
                expectedRevision: insideRev,
                content: "<html></html>",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { lib }
            )
        ) { error in
            XCTAssertEqual(error as? MCPWriteError, .invalidFileType(path: "pipe.html"))
        }
    }

    // MARK: - Wire Schema (snake_case) & No Private Root Path Leakage

    func testWireSerializationUsesSnakeCaseAndNeverLeaksHostPaths() throws {
        let lib = library!
        let result = try MCPWriteService.apply(
            library: lib,
            path: "reports/wire.html",
            expectedRevision: nil,
            content: "<html><body>Wire</body></html>\n",
            sectionID: nil,
            preview: false,
            stateURL: stateURL,
            resolveSection: Self.fixtureResolveSection,
            reauthorize: { lib }
        )

        let data = try JSONEncoder().encode(result)
        let jsonString = String(decoding: data, as: UTF8.self)
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(jsonObject["library_id"] as? String, lib.id.uuidString)
        XCTAssertEqual(jsonObject["path"] as? String, "reports/wire.html")
        XCTAssertEqual(jsonObject["operation"] as? String, "create")
        XCTAssertEqual(jsonObject["preview"] as? Bool, false)
        XCTAssertEqual(jsonObject["applied"] as? Bool, true)
        XCTAssertEqual(jsonObject["revision"] as? String, result.revision)
        XCTAssertNotNil(jsonObject["byte_count"])

        let diffObj = try XCTUnwrap(jsonObject["diff"] as? [String: Any])
        XCTAssertNotNil(diffObj["unified_diff"])
        XCTAssertNotNil(diffObj["added_lines"])
        XCTAssertNotNil(diffObj["removed_lines"])
        XCTAssertNotNil(diffObj["total_hunks"])
        XCTAssertNotNil(diffObj["has_changes"])
        XCTAssertNotNil(diffObj["prior_bytes"])
        XCTAssertNotNil(diffObj["new_bytes"])

        // Must never contain host paths
        XCTAssertFalse(jsonString.contains(libraryRoot.path))
        XCTAssertFalse(jsonString.contains(tempRoot.path))

        // Check conflict JSON encoding too
        let conflict = MCPWriteConflict(
            libraryID: lib.id,
            path: "reports/wire.html",
            reason: .revisionMismatch,
            expectedRevision: "abc",
            currentRevision: result.revision
        )
        let conflictData = try JSONEncoder().encode(conflict)
        let conflictObj = try XCTUnwrap(JSONSerialization.jsonObject(with: conflictData) as? [String: Any])
        XCTAssertEqual(conflictObj["library_id"] as? String, lib.id.uuidString)
        XCTAssertEqual(conflictObj["reason"] as? String, "revision_mismatch")
        XCTAssertEqual(conflictObj["expected_revision"] as? String, "abc")
        XCTAssertEqual(conflictObj["current_revision"] as? String, result.revision)

        // Check error descriptions never leak host root path
        let missingLib = LibraryRecord(displayName: "PrivateSecret", rootPath: "/Users/private-secret-root/docs")
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: missingLib,
                path: "note.md",
                expectedRevision: nil,
                content: "# Hi\n",
                sectionID: nil,
                preview: false,
                stateURL: stateURL,
                resolveSection: Self.fixtureResolveSection,
                reauthorize: { missingLib }
            )
        ) { error in
            let desc = error.localizedDescription
            XCTAssertFalse(desc.contains("private-secret-root"))
            XCTAssertFalse(desc.contains("PrivateSecret"))
        }
    }

    // MARK: - Real Parser Lossless Section Update Round-Trips

    func testUpdateSectionRoundTripWithGFMTableAndThematicBreak() throws {
        let lib = library!
        let original = """
        # Benchmark Report

        ## Metrics
        | Metric | Value |
        | --- | --- |
        | p99 | 4.2ms |
        ---
        Summary below.

        ## Notes
        Keep verbatim.
        """
        let fileURL = try writeUTF8(original, relativePath: "reports/metrics.md")

        let outline = try MCPReadService.outline(library: lib, path: "reports/metrics.md")
        XCTAssertEqual(outline.sections.map(\.title), ["Benchmark Report", "Metrics", "Notes"])
        let metricsSection = try XCTUnwrap(outline.sections.dropFirst().first)

        let replacement = """
        ## Metrics
        | Metric | Value |
        | --- | --- |
        | p99 | 2.8ms |
        ---
        Updated summary below.


        """
        let writeResult = try MCPWriteService.apply(
            library: lib,
            path: "reports/metrics.md",
            expectedRevision: outline.revision,
            content: replacement,
            sectionID: metricsSection.sectionID,
            preview: false,
            stateURL: stateURL,
            resolveSection: MCPReadService.sectionRange(in:sectionID:),
            reauthorize: { lib }
        )

        let expected = """
        # Benchmark Report

        ## Metrics
        | Metric | Value |
        | --- | --- |
        | p99 | 2.8ms |
        ---
        Updated summary below.

        ## Notes
        Keep verbatim.
        """
        let written = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertEqual(written, expected)
        XCTAssertEqual(writeResult.revision, DocumentRevisionHasher.sha256Hex(data: Data(expected.utf8)))

        let updatedOutline = try MCPReadService.outline(library: lib, path: "reports/metrics.md")
        XCTAssertEqual(updatedOutline.sections.map(\.title), ["Benchmark Report", "Metrics", "Notes"])
        let reread = try MCPReadService.readSection(
            library: lib,
            path: "reports/metrics.md",
            sectionID: XCTUnwrap(updatedOutline.sections.dropFirst().first).sectionID
        )
        XCTAssertEqual(reread.content, replacement)
    }

    func testUpdateSectionRoundTripWithWrappedListAndThematicBreak() throws {
        let lib = library!
        let original = """
        # Rollout

        ## Checklist
        - Verify rollback
          across all shards
        ---
        Post-check note.

        ## Sign-off
        Pending review.
        """
        let fileURL = try writeUTF8(original, relativePath: "plans/rollout.md")

        let outline = try MCPReadService.outline(library: lib, path: "plans/rollout.md")
        XCTAssertEqual(outline.sections.map(\.title), ["Rollout", "Checklist", "Sign-off"])
        let checklistSection = try XCTUnwrap(outline.sections.dropFirst().first)

        let replacement = """
        ## Checklist
        - Verify rollback
          across all shards and replicas
        - Confirm zero error budget burn
        ---
        Verified.


        """
        let writeResult = try MCPWriteService.apply(
            library: lib,
            path: "plans/rollout.md",
            expectedRevision: outline.revision,
            content: replacement,
            sectionID: checklistSection.sectionID,
            preview: false,
            stateURL: stateURL,
            resolveSection: MCPReadService.sectionRange(in:sectionID:),
            reauthorize: { lib }
        )

        let expected = """
        # Rollout

        ## Checklist
        - Verify rollback
          across all shards and replicas
        - Confirm zero error budget burn
        ---
        Verified.

        ## Sign-off
        Pending review.
        """
        let written = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertEqual(written, expected)
        XCTAssertEqual(writeResult.revision, DocumentRevisionHasher.sha256Hex(data: Data(expected.utf8)))

        let updatedOutline = try MCPReadService.outline(library: lib, path: "plans/rollout.md")
        XCTAssertEqual(updatedOutline.sections.map(\.title), ["Rollout", "Checklist", "Sign-off"])
    }

    func testUpdateSectionRoundTripWithHTMLRawBlocksContainingHashComments() throws {
        let lib = library!
        let original = """
        # Diagnostics

        ## Snippets
        <pre>
        # bash comment
        echo "before"
        </pre>
        <style>
        #panel { display: block; }
        </style>
        <script>
        # pseudo comment in raw script block
        console.log("before");
        </script>
        Trailing explanation.

        ## Appendix
        Untouched appendix.
        """
        let fileURL = try writeUTF8(original, relativePath: "ops/diagnostics.md")

        let outline = try MCPReadService.outline(library: lib, path: "ops/diagnostics.md")
        XCTAssertEqual(outline.sections.map(\.title), ["Diagnostics", "Snippets", "Appendix"])
        let snippetsSection = try XCTUnwrap(outline.sections.dropFirst().first)

        let replacement = """
        ## Snippets
        <pre>
        # updated bash comment
        echo "after"
        </pre>
        <style>
        #panel { display: grid; }
        </style>
        <script>
        # updated script block line
        console.log("after");
        </script>
        Updated explanation.


        """
        let writeResult = try MCPWriteService.apply(
            library: lib,
            path: "ops/diagnostics.md",
            expectedRevision: outline.revision,
            content: replacement,
            sectionID: snippetsSection.sectionID,
            preview: false,
            stateURL: stateURL,
            resolveSection: MCPReadService.sectionRange(in:sectionID:),
            reauthorize: { lib }
        )

        let expected = """
        # Diagnostics

        ## Snippets
        <pre>
        # updated bash comment
        echo "after"
        </pre>
        <style>
        #panel { display: grid; }
        </style>
        <script>
        # updated script block line
        console.log("after");
        </script>
        Updated explanation.

        ## Appendix
        Untouched appendix.
        """
        let written = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertEqual(written, expected)
        XCTAssertEqual(writeResult.revision, DocumentRevisionHasher.sha256Hex(data: Data(expected.utf8)))

        let updatedOutline = try MCPReadService.outline(library: lib, path: "ops/diagnostics.md")
        XCTAssertEqual(updatedOutline.sections.map(\.title), ["Diagnostics", "Snippets", "Appendix"])
        let reread = try MCPReadService.readSection(
            library: lib,
            path: "ops/diagnostics.md",
            sectionID: XCTUnwrap(updatedOutline.sections.dropFirst().first).sectionID
        )
        XCTAssertEqual(reread.content, replacement)
    }

    func testUpdateSectionRoundTripPreservesBOMCRLFAndComplexYAMLFrontmatterVerbatim() throws {
        let lib = library!
        let bom = Data([0xEF, 0xBB, 0xBF])
        let frontmatter = "---\r\n"
            + "author.name: Alice\r\n"
            + "\"og:title\": Migration Plan\r\n"
            + "'meta:owner': Core\r\n"
            + "created date: 2026-12-19\r\n"
            + "k8s.io/component: parser\r\n"
            + "---\r\n\r\n"
        let section1 = "## Overview\r\nInitial overview.\r\n\r\n"
        let section2 = "## Risks\r\nUntouched risks.\r\n"

        var originalData = Data()
        originalData.append(bom)
        originalData.append(Data((frontmatter + section1 + section2).utf8))

        let fileURL = try writeBytes(originalData, relativePath: "plans/frontmatter.md")

        let outline = try MCPReadService.outline(library: lib, path: "plans/frontmatter.md")
        XCTAssertEqual(outline.sections.map(\.title), ["Overview", "Risks"])
        let overviewSection = try XCTUnwrap(outline.sections.first)
        XCTAssertEqual(overviewSection.byteStart, bom.count + frontmatter.utf8.count)

        // Supply LF replacement; MCPWriteService must normalize to CRLF and preserve BOM + frontmatter + suffix verbatim.
        let writeResult = try MCPWriteService.apply(
            library: lib,
            path: "plans/frontmatter.md",
            expectedRevision: outline.revision,
            content: "## Overview\nRevised overview.\n\n",
            sectionID: overviewSection.sectionID,
            preview: false,
            stateURL: stateURL,
            resolveSection: MCPReadService.sectionRange(in:sectionID:),
            reauthorize: { lib }
        )

        var expectedData = Data()
        expectedData.append(bom)
        expectedData.append(Data((frontmatter + "## Overview\r\nRevised overview.\r\n\r\n" + section2).utf8))

        let writtenData = try Data(contentsOf: fileURL)
        XCTAssertEqual(writtenData, expectedData)
        XCTAssertEqual(writeResult.revision, DocumentRevisionHasher.sha256Hex(data: expectedData))

        let updatedOutline = try MCPReadService.outline(library: lib, path: "plans/frontmatter.md")
        XCTAssertEqual(updatedOutline.sections.map(\.title), ["Overview", "Risks"])
        let reread = try MCPReadService.readSection(
            library: lib,
            path: "plans/frontmatter.md",
            sectionID: XCTUnwrap(updatedOutline.sections.first).sectionID
        )
        XCTAssertEqual(reread.content, "## Overview\r\nRevised overview.\r\n\r\n")
    }

    func testUpdateSectionPreservesFlowCollectionsAtColumn0AndDollarAtFrontmatterBytesVerbatim() throws {
        let lib = library!

        // Case 1: Multiline flow sequence & mapping closing at column 0
        let flowFrontmatter = "---\n"
            + "title: Plan\n"
            + "tags: [\n"
            + "  alpha,\n"
            + "  beta\n"
            + "]\n"
            + "meta: {\n"
            + "  owner: core,\n"
            + "  tier: 1\n"
            + "}\n"
            + "---\n"
        let flowBody = "# Real Heading\n\nBody.\n"
        let flowOriginal = Data((flowFrontmatter + flowBody).utf8)
        let flowURL = try writeBytes(flowOriginal, relativePath: "plans/flow-frontmatter.md")

        let flowOutline = try MCPReadService.outline(library: lib, path: "plans/flow-frontmatter.md")
        XCTAssertEqual(flowOutline.sections.map { "\($0.level):\($0.title)" }, ["1:Real Heading"])
        let flowSection = try XCTUnwrap(flowOutline.sections.first)
        XCTAssertEqual(flowSection.byteStart, flowFrontmatter.utf8.count)

        let flowWrite = try MCPWriteService.apply(
            library: lib,
            path: "plans/flow-frontmatter.md",
            expectedRevision: flowOutline.revision,
            content: "# Real Heading\n\nUpdated body.\n",
            sectionID: flowSection.sectionID,
            preview: false,
            stateURL: stateURL,
            resolveSection: MCPReadService.sectionRange(in:sectionID:),
            reauthorize: { lib }
        )
        XCTAssertTrue(flowWrite.applied)

        let flowExpected = Data((flowFrontmatter + "# Real Heading\n\nUpdated body.\n").utf8)
        let flowWritten = try Data(contentsOf: flowURL)
        XCTAssertEqual(flowWritten, flowExpected)
        XCTAssertEqual(flowWrite.revision, DocumentRevisionHasher.sha256Hex(data: flowExpected))

        // Case 2: `$schema` and `@context` keys in CRLF frontmatter with UTF-8 BOM
        let bom = Data([0xEF, 0xBB, 0xBF])
        let schemaFrontmatter = "---\r\n"
            + "$schema: https://example.com/schema.json\r\n"
            + "@context: https://schema.org\r\n"
            + "title: Plan\r\n"
            + "---\r\n"
        let schemaBody = "# Real Heading\r\n\r\nBody.\r\n"
        var schemaOriginal = Data()
        schemaOriginal.append(bom)
        schemaOriginal.append(Data((schemaFrontmatter + schemaBody).utf8))
        let schemaURL = try writeBytes(schemaOriginal, relativePath: "plans/schema-frontmatter.md")

        let schemaOutline = try MCPReadService.outline(library: lib, path: "plans/schema-frontmatter.md")
        XCTAssertEqual(schemaOutline.sections.map { "\($0.level):\($0.title)" }, ["1:Real Heading"])
        let schemaSection = try XCTUnwrap(schemaOutline.sections.first)
        XCTAssertEqual(schemaSection.byteStart, bom.count + schemaFrontmatter.utf8.count)

        let schemaWrite = try MCPWriteService.apply(
            library: lib,
            path: "plans/schema-frontmatter.md",
            expectedRevision: schemaOutline.revision,
            content: "# Real Heading\n\nRevised body.\n",
            sectionID: schemaSection.sectionID,
            preview: false,
            stateURL: stateURL,
            resolveSection: MCPReadService.sectionRange(in:sectionID:),
            reauthorize: { lib }
        )
        XCTAssertTrue(schemaWrite.applied)

        var schemaExpected = Data()
        schemaExpected.append(bom)
        schemaExpected.append(Data((schemaFrontmatter + "# Real Heading\r\n\r\nRevised body.\r\n").utf8))
        let schemaWritten = try Data(contentsOf: schemaURL)
        XCTAssertEqual(schemaWritten, schemaExpected)
        XCTAssertEqual(schemaWrite.revision, DocumentRevisionHasher.sha256Hex(data: schemaExpected))
    }
}
