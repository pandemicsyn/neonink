import Foundation
import NeonInkCore
import XCTest

final class MCPMarkdownSectionsTests: XCTestCase {
    private func makeTempDirectory(prefix: String = "MCPMarkdownSections") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @discardableResult
    private func writeBytes(_ data: Data, to relativePath: String, in root: URL) throws -> URL {
        let fileURL = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: fileURL, options: .atomic)
        return fileURL
    }

    // MARK: - Nested Sections & Exact UTF-8 Byte Ranges

    func testNestedSectionRangesIncludeHeadingAndNestedContentUpToSameOrHigherHeading() throws {
        let source = """
        # Plan
        Intro line.

        ## Phase 1
        Phase 1 body.

        ### Step 1A
        Details for 1A.

        #### Substep 1A-i
        Deep detail.

        ### Step 1B
        Details for 1B.

        ## Phase 2
        Phase 2 body.

        # Appendix
        Final notes.
        """
        let data = Data(source.utf8)
        let libraryID = UUID()

        let outline = try MCPReadService.outline(in: data, libraryID: libraryID, path: "plan.md")
        XCTAssertEqual(outline.title, "Plan")
        XCTAssertEqual(outline.revision, DocumentRevisionHasher.sha256Hex(data: data))
        XCTAssertEqual(
            outline.sections.map(\.title),
            ["Plan", "Phase 1", "Step 1A", "Substep 1A-i", "Step 1B", "Phase 2", "Appendix"]
        )

        // H1 "Plan" stops right before H1 "Appendix"
        let planRange = try MCPReadService.sectionRange(in: data, sectionID: outline.sections[0].sectionID)
        let planSlice = String(decoding: data[planRange], as: UTF8.self)
        XCTAssertTrue(planSlice.hasPrefix("# Plan\n"))
        XCTAssertTrue(planSlice.contains("## Phase 2\nPhase 2 body."))
        XCTAssertFalse(planSlice.contains("# Appendix"))

        // H2 "Phase 1" includes Step 1A, Substep 1A-i, Step 1B, and stops before "## Phase 2"
        let phase1Range = try MCPReadService.sectionRange(in: data, sectionID: outline.sections[1].sectionID)
        let phase1Slice = String(decoding: data[phase1Range], as: UTF8.self)
        XCTAssertTrue(phase1Slice.hasPrefix("## Phase 1\n"))
        XCTAssertTrue(phase1Slice.contains("### Step 1A"))
        XCTAssertTrue(phase1Slice.contains("#### Substep 1A-i"))
        XCTAssertTrue(phase1Slice.contains("### Step 1B"))
        XCTAssertFalse(phase1Slice.contains("## Phase 2"))

        // H3 "Step 1A" includes H4 "Substep 1A-i" and stops before H3 "Step 1B"
        let step1ARange = try MCPReadService.sectionRange(in: data, sectionID: outline.sections[2].sectionID)
        let step1ASlice = String(decoding: data[step1ARange], as: UTF8.self)
        XCTAssertTrue(step1ASlice.hasPrefix("### Step 1A\n"))
        XCTAssertTrue(step1ASlice.contains("#### Substep 1A-i\nDeep detail."))
        XCTAssertFalse(step1ASlice.contains("### Step 1B"))

        // H3 "Step 1B" stops before higher-level H2 "Phase 2"
        let step1BRange = try MCPReadService.sectionRange(in: data, sectionID: outline.sections[4].sectionID)
        let step1BSlice = String(decoding: data[step1BRange], as: UTF8.self)
        XCTAssertTrue(step1BSlice.hasPrefix("### Step 1B\nDetails for 1B."))
        XCTAssertFalse(step1BSlice.contains("## Phase 2"))

        // Final H1 "Appendix" runs through EOF
        let appendixRange = try MCPReadService.sectionRange(in: data, sectionID: outline.sections[6].sectionID)
        XCTAssertEqual(appendixRange.upperBound, data.count)
        XCTAssertEqual(String(decoding: data[appendixRange], as: UTF8.self), "# Appendix\nFinal notes.")
    }

    // MARK: - Duplicate Headings Disambiguation

    func testDuplicateHeadingsGetDistinctOpaqueSectionIDsAndDisambiguatingContext() throws {
        let source = """
        # Migration

        ## Rollback
        First rollback checklist.

        ## Rollback
        Second rollback checklist.

        ## Canary

        ### Rollback
        Canary-specific rollback checklist.
        """
        let data = Data(source.utf8)
        let outline = try MCPReadService.outline(in: data, libraryID: UUID(), path: "migration.md")

        let rollbacks = outline.sections.filter { $0.title == "Rollback" }
        XCTAssertEqual(rollbacks.count, 3)

        // All three section IDs must be opaque and distinct
        let ids = Set(rollbacks.map(\.sectionID))
        XCTAssertEqual(ids.count, 3)
        for id in ids {
            XCTAssertTrue(id.hasPrefix("sec_"))
        }

        // Heading paths, occurrence indices, parent IDs, and previews disambiguate every duplicate
        XCTAssertEqual(rollbacks[0].headingPath, ["Migration", "Rollback"])
        XCTAssertEqual(rollbacks[0].occurrenceIndex, 0)
        XCTAssertEqual(rollbacks[0].preview, "First rollback checklist.")
        XCTAssertEqual(rollbacks[0].parentSectionID, outline.sections[0].sectionID)

        XCTAssertEqual(rollbacks[1].headingPath, ["Migration", "Rollback"])
        XCTAssertEqual(rollbacks[1].occurrenceIndex, 1)
        XCTAssertEqual(rollbacks[1].preview, "Second rollback checklist.")
        XCTAssertEqual(rollbacks[1].parentSectionID, outline.sections[0].sectionID)

        XCTAssertEqual(rollbacks[2].headingPath, ["Migration", "Canary", "Rollback"])
        XCTAssertEqual(rollbacks[2].occurrenceIndex, 0)
        XCTAssertEqual(rollbacks[2].preview, "Canary-specific rollback checklist.")
        XCTAssertEqual(rollbacks[2].parentSectionID, outline.sections[3].sectionID)

        // Verify each resolves to its exact own bytes
        let firstSlice = String(decoding: data[try MCPReadService.sectionRange(in: data, sectionID: rollbacks[0].sectionID)], as: UTF8.self)
        let secondSlice = String(decoding: data[try MCPReadService.sectionRange(in: data, sectionID: rollbacks[1].sectionID)], as: UTF8.self)
        let thirdSlice = String(decoding: data[try MCPReadService.sectionRange(in: data, sectionID: rollbacks[2].sectionID)], as: UTF8.self)

        XCTAssertTrue(firstSlice.contains("First rollback checklist.") && !firstSlice.contains("Second rollback"))
        XCTAssertTrue(secondSlice.contains("Second rollback checklist.") && !secondSlice.contains("Canary"))
        XCTAssertTrue(thirdSlice.contains("Canary-specific rollback checklist."))
    }

    // MARK: - Revision Binding & Tampering Rejection

    func testSectionIDsAreStrictlyRevisionBoundAndRejectTampering() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let v1 = "# Title\n\n## Section\nOriginal body.\n"
        let v2 = "# Title\n\n## Section\nUpdated body.\n"
        try writeBytes(Data(v1.utf8), to: "doc.md", in: workspace)

        let library = LibraryRecord(displayName: "Test", rootPath: workspace.path)
        let outlineV1 = try MCPReadService.outline(library: library, path: "doc.md")
        let sectionIDV1 = try XCTUnwrap(outlineV1.sections.last?.sectionID)

        // Succeeds against v1
        let readV1 = try MCPReadService.readSection(library: library, path: "doc.md", sectionID: sectionIDV1)
        XCTAssertEqual(readV1.revision, outlineV1.revision)
        XCTAssertEqual(readV1.content, "## Section\nOriginal body.\n")

        // Mutate file on disk to v2
        try writeBytes(Data(v2.utf8), to: "doc.md", in: workspace)
        let revV2 = DocumentRevisionHasher.sha256Hex(data: Data(v2.utf8))

        // Both sectionRange(in:sectionID:) and readSection reject the stale sectionID
        XCTAssertThrowsError(try MCPReadService.sectionRange(in: Data(v2.utf8), sectionID: sectionIDV1)) { error in
            XCTAssertEqual(
                error as? MCPReadError,
                .staleRevision(expectedRevision: outlineV1.revision, actualRevision: revV2)
            )
        }

        XCTAssertThrowsError(try MCPReadService.readSection(library: library, path: "doc.md", sectionID: sectionIDV1)) { error in
            XCTAssertEqual(
                error as? MCPReadError,
                .staleRevision(expectedRevision: outlineV1.revision, actualRevision: revV2)
            )
        }

        // Malformed section IDs rejected as invalidSectionID
        for bogus in ["", "0", "#section", "sec_", "sec_!!!", "sec_djE6bm90YXNoYQ"] {
            XCTAssertThrowsError(try MCPReadService.sectionRange(in: Data(v2.utf8), sectionID: bogus)) { error in
                guard case MCPReadError.invalidSectionID = error else {
                    return XCTFail("Expected invalidSectionID for '\(bogus)', got \(error)")
                }
            }
        }

        // Forged section ID carrying the real SHA-256 of v2 but bogus byte bounds must be rejected!
        let forgedPayload = "v1:\(revV2):0:0:5"
        let forgedID = "sec_" + Data(forgedPayload.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        XCTAssertThrowsError(try MCPReadService.sectionRange(in: Data(v2.utf8), sectionID: forgedID)) { error in
            guard case MCPReadError.invalidSectionID = error else {
                return XCTFail("Expected invalidSectionID for forged bounds, got \(error)")
            }
        }
    }

    // MARK: - Unicode, CRLF, & BOM Byte Preservation

    func testUnicodeCRLFAndBOMByteRangeAccuracy() throws {
        // Includes UTF-8 BOM, CRLF endings, emoji (4 bytes), ZWJ sequence (25 bytes), CJK (3 bytes),
        // combining diacritic, and RTL script.
        let bom = Data([0xEF, 0xBB, 0xBF])
        let body = "# 🚀 部署計画 (Cafe\u{0301})\r\n"
            + "Intro 👨‍👩‍👧‍👦 مرحبا\r\n\r\n"
            + "## 第二節: テスト\r\n"
            + "日本語テキスト with CRLF.\r\n\r\n"
            + "## 第三節: 完了\r\n"
            + "Final emoji 🎉\r\n"

        var data = Data()
        data.append(bom)
        data.append(Data(body.utf8))

        let outline = try MCPReadService.outline(in: data, libraryID: UUID(), path: "unicode.md")
        XCTAssertEqual(outline.sections.count, 3)
        XCTAssertEqual(outline.sections[0].title, "🚀 部署計画 (Cafe\u{0301})")
        XCTAssertEqual(outline.sections[1].title, "第二節: テスト")
        XCTAssertEqual(outline.sections[2].title, "第三節: 完了")

        // Section 0 starts after the 3-byte UTF-8 BOM so replacing section 0 preserves BOM
        XCTAssertEqual(outline.sections[0].byteStart, 3)

        // Simulate atomic byte-range replacement of Section 1 and confirm untouched bytes are preserved identically
        let range1 = try MCPReadService.sectionRange(in: data, sectionID: outline.sections[1].sectionID)
        let extracted1 = try XCTUnwrap(String(data: data[range1], encoding: .utf8))
        XCTAssertEqual(extracted1, "## 第二節: テスト\r\n日本語テキスト with CRLF.\r\n\r\n")

        let replacement = Data("## 第二節: 更新済み\r\n新しい本文。\r\n\r\n".utf8)
        var spliced = Data()
        spliced.append(data[0..<range1.lowerBound])
        spliced.append(replacement)
        spliced.append(data[range1.upperBound..<data.count])

        // BOM still intact at 0..<3
        XCTAssertEqual(Array(spliced.prefix(3)), [0xEF, 0xBB, 0xBF])
        let expectedBody = "# 🚀 部署計画 (Cafe\u{0301})\r\n"
            + "Intro 👨‍👩‍👧‍👦 مرحبا\r\n\r\n"
            + "## 第二節: 更新済み\r\n"
            + "新しい本文。\r\n\r\n"
            + "## 第三節: 完了\r\n"
            + "Final emoji 🎉\r\n"
        XCTAssertEqual(String(decoding: spliced.dropFirst(3), as: UTF8.self), expectedBody)
    }

    // MARK: - Fences, YAML Frontmatter, HTML Comments, Indented Code & Setext

    func testFencesCommentsFrontmatterAndSetextHeadings() throws {
        let source = """
        ---
        title: Frontmatter Example
        # Not a heading inside YAML frontmatter
        tags:
          - mcp
        ---

        # Real Top Heading

        ```markdown
        # Fake Heading Inside Backtick Fence
        ~~~
        ## Still Inside Backtick Fence
        ```

        ````markdown
        ```
        # Fake Heading Inside 4-Backtick Fence
        ```
        ````

        ~~~
        # Fake Heading Inside Tilde Fence
        ```
        ~~~

        Inline code ```not a fence``` on one line.

        ## Heading After Inline Code

            # Indented 4-space code block heading (ignored)
        \t# Tab-indented code block heading (ignored)

        <!--
        # Fake Heading Inside HTML Comment
        -->

        ## Closing Hashes ##
        Body text.

        ## Escaped Hash \\#
        Body text.

        ####### Not A Heading (7 hashes)
        ##NoSpaceNotHeading

        Setext Level One
        ================
        Setext one body.

        Setext Level Two
        ----------------
        Setext two body.

        Paragraph before thematic break.

        ---

        - list item
        ---

        > blockquote
        ---

        ## Final Heading
        Done.
        """
        let data = Data(source.utf8)
        let outline = try MCPReadService.outline(in: data, libraryID: UUID(), path: "fences.md")

        XCTAssertEqual(
            outline.sections.map { "\($0.level):\($0.title)" },
            [
                "1:Real Top Heading",
                "2:Heading After Inline Code",
                "2:Closing Hashes",
                "2:Escaped Hash #",
                "1:Setext Level One",
                "2:Setext Level Two",
                "2:Final Heading"
            ]
        )

        // Verify Setext heading byte range includes both the heading text line and underline
        let setextTwo = outline.sections[5]
        let setextRange = try MCPReadService.sectionRange(in: data, sectionID: setextTwo.sectionID)
        let setextContent = String(decoding: data[setextRange], as: UTF8.self)
        XCTAssertTrue(setextContent.hasPrefix("Setext Level Two\n----------------\nSetext two body."))
        XCTAssertFalse(setextContent.contains("## Final Heading"))
    }

    func testThematicBreakAtTopOfFileIsNotSwallowedAsFrontmatter() throws {
        let source = """
        ---

        # Visible Heading After Thematic Break

        ---
        """
        let data = Data(source.utf8)
        let outline = try MCPReadService.outline(in: data, libraryID: UUID(), path: "break.md")
        XCTAssertEqual(outline.sections.map(\.title), ["Visible Heading After Thematic Break"])
    }

    // MARK: - HTML Document Outline & Section Read Rejection

    func testHTMLOutlineReturnsEmptySectionsAndReadSectionRejectsHTML() throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let html = "<!doctype html><html><head><title>Benchmark &amp; Latency</title></head><body><h1>Summary</h1><p>Fast.</p></body></html>"
        try writeBytes(Data(html.utf8), to: "report.html", in: workspace)

        let library = LibraryRecord(displayName: "Reports", rootPath: workspace.path)
        let outline = try MCPReadService.outline(library: library, path: "report.html")
        XCTAssertEqual(outline.format, .html)
        XCTAssertEqual(outline.title, "Benchmark & Latency")
        XCTAssertEqual(outline.revision, DocumentRevisionHasher.sha256Hex(data: Data(html.utf8)))
        XCTAssertTrue(outline.sections.isEmpty)

        XCTAssertThrowsError(
            try MCPReadService.readSection(library: library, path: "report.html", sectionID: "sec_any")
        ) { error in
            guard case MCPReadError.unsupportedOperation = error else {
                return XCTFail("Expected unsupportedOperation for HTML section read, got \(error)")
            }
        }
    }

    // MARK: - CommonMark / GFM & YAML Frontmatter Regression Tests

    func testGFMTableFollowedByThematicBreakDoesNotFabricateSetextHeading() throws {
        let source = """
        # Release Notes

        ## Metrics
        | Metric | Value |
        | --- | --- |
        | p99 | 4.2ms |
        ---
        Summary below.

        ## Pipe-less Table
        Metric | Value
        --- | ---
        p50 | 1.1ms
        ---
        Still in pipe-less section.

        ## Next
        After tables.
        """
        let data = Data(source.utf8)
        let outline = try MCPReadService.outline(in: data, libraryID: UUID(), path: "metrics.md")

        XCTAssertEqual(
            outline.sections.map { "\($0.level):\($0.title)" },
            [
                "1:Release Notes",
                "2:Metrics",
                "2:Pipe-less Table",
                "2:Next"
            ]
        )

        let metricsRange = try MCPReadService.sectionRange(in: data, sectionID: outline.sections[1].sectionID)
        let metricsContent = String(decoding: data[metricsRange], as: UTF8.self)
        XCTAssertEqual(
            metricsContent,
            """
            ## Metrics
            | Metric | Value |
            | --- | --- |
            | p99 | 4.2ms |
            ---
            Summary below.


            """
        )

        let pipelessRange = try MCPReadService.sectionRange(in: data, sectionID: outline.sections[2].sectionID)
        let pipelessContent = String(decoding: data[pipelessRange], as: UTF8.self)
        XCTAssertEqual(
            pipelessContent,
            """
            ## Pipe-less Table
            Metric | Value
            --- | ---
            p50 | 1.1ms
            ---
            Still in pipe-less section.


            """
        )
    }

    func testWrappedListItemsFollowedByThematicBreakDoNotFabricateSetextHeading() throws {
        let source = """
        # Operations

        ## Checklist
        - Verify rollback
          across all shards
        ---
        Trailing note after bullet break.

        ## Ordered Checklist
        1. Drain canary traffic
           across every region
        ---
        Trailing note after ordered break.

        ## Lazy Continuation
        - First line
        lazy continuation line
        ---

        ## Final
        Done.
        """
        let data = Data(source.utf8)
        let outline = try MCPReadService.outline(in: data, libraryID: UUID(), path: "ops.md")

        XCTAssertEqual(
            outline.sections.map { "\($0.level):\($0.title)" },
            [
                "1:Operations",
                "2:Checklist",
                "2:Ordered Checklist",
                "2:Lazy Continuation",
                "2:Final"
            ]
        )

        let checklistRange = try MCPReadService.sectionRange(in: data, sectionID: outline.sections[1].sectionID)
        let checklistContent = String(decoding: data[checklistRange], as: UTF8.self)
        XCTAssertEqual(
            checklistContent,
            """
            ## Checklist
            - Verify rollback
              across all shards
            ---
            Trailing note after bullet break.


            """
        )

        let orderedRange = try MCPReadService.sectionRange(in: data, sectionID: outline.sections[2].sectionID)
        let orderedContent = String(decoding: data[orderedRange], as: UTF8.self)
        XCTAssertTrue(orderedContent.contains("1. Drain canary traffic\n   across every region\n---\nTrailing note after ordered break."))
        XCTAssertFalse(orderedContent.contains("## Lazy Continuation"))
    }

    func testYAMLFrontmatterWithDottedQuotedSlashedAndSpacedKeysIsSkippedCleanly() throws {
        let source = """
        ---
        author.name: Alice
        "og:title": Migration Plan
        'meta:owner': "Core Platform"
        created date: 2026-12-19
        k8s.io/component: neonink-mcp
        "escaped \\"quote\\"": true
        'it''s ok': yes
        nested.tags:
          - mcp
          - parser
        ---

        # Rollout Plan
        Intro body.

        ## Verification
        Check metrics.
        """
        let data = Data(source.utf8)
        let outline = try MCPReadService.outline(in: data, libraryID: UUID(), path: "frontmatter.md")

        XCTAssertEqual(outline.title, "Rollout Plan")
        XCTAssertEqual(
            outline.sections.map { "\($0.level):\($0.title)" },
            [
                "1:Rollout Plan",
                "2:Verification"
            ]
        )

        let rolloutSection = outline.sections[0]
        XCTAssertEqual(rolloutSection.line, 14)
        let prefix = String(decoding: data[0..<rolloutSection.byteStart], as: UTF8.self)
        XCTAssertTrue(prefix.hasPrefix("---\nauthor.name: Alice\n"))
        XCTAssertTrue(prefix.hasSuffix("---\n\n"))

        let rolloutRange = try MCPReadService.sectionRange(in: data, sectionID: rolloutSection.sectionID)
        let rolloutContent = String(decoding: data[rolloutRange], as: UTF8.self)
        XCTAssertTrue(rolloutContent.hasPrefix("# Rollout Plan\nIntro body.\n"))
        XCTAssertTrue(rolloutContent.contains("## Verification\nCheck metrics."))
    }

    func testHTMLRawBlocksPreScriptStyleDoNotFabricateHeadings() throws {
        let source = """
        # Runbook

        ## Diagnostics
        <pre>
        # bash comment inside pre

        ## second comment after blank line
        echo "healthy"
        </pre>

        <style>
        #banner { color: cyan; }
        </style>

        <script>
        # not a markdown heading
        const ok = true;
        </script>

        <PRE class="shell">
        # uppercase pre tag comment
        </PRE>

        Still inside diagnostics.

        ## Cleanup
        Finish up.
        """
        let data = Data(source.utf8)
        let outline = try MCPReadService.outline(in: data, libraryID: UUID(), path: "runbook.md")

        XCTAssertEqual(
            outline.sections.map { "\($0.level):\($0.title)" },
            [
                "1:Runbook",
                "2:Diagnostics",
                "2:Cleanup"
            ]
        )

        let diagnosticsRange = try MCPReadService.sectionRange(in: data, sectionID: outline.sections[1].sectionID)
        let diagnosticsContent = String(decoding: data[diagnosticsRange], as: UTF8.self)
        XCTAssertTrue(diagnosticsContent.hasPrefix("## Diagnostics\n<pre>\n# bash comment inside pre"))
        XCTAssertTrue(diagnosticsContent.contains("#banner { color: cyan; }"))
        XCTAssertTrue(diagnosticsContent.contains("# not a markdown heading"))
        XCTAssertTrue(diagnosticsContent.contains("# uppercase pre tag comment"))
        XCTAssertTrue(diagnosticsContent.contains("Still inside diagnostics."))
        XCTAssertFalse(diagnosticsContent.contains("## Cleanup"))
    }

    func testNestedContainerHeadingsInlineFormattingAndSetextAfterReferenceDefinition() throws {
        let source = """
        # Using `update_section` for "v1" -- [Guide](guide.md)

        > ## Quoted Heading Ignored
        > Quoted text.

        - ## List Heading Ignored
          List body.

        [ref]: https://example.com
        Setext After Ref
        ----------------
        Setext body.
        """
        let data = Data(source.utf8)
        let outline = try MCPReadService.outline(in: data, libraryID: UUID(), path: "containers.md")

        XCTAssertEqual(
            outline.sections.map { "\($0.level):\($0.title)" },
            [
                "1:Using update_section for \"v1\" -- Guide",
                "2:Setext After Ref"
            ]
        )

        let setextSection = outline.sections[1]
        XCTAssertEqual(setextSection.line, 10)
        let setextRange = try MCPReadService.sectionRange(in: data, sectionID: setextSection.sectionID)
        let setextContent = String(decoding: data[setextRange], as: UTF8.self)
        XCTAssertEqual(
            setextContent,
            """
            Setext After Ref
            ----------------
            Setext body.
            """
        )
    }
}
