import Foundation
import NeonInkCore
import XCTest

final class MCPMarkdownSectionsTests: XCTestCase {
    func testNumberedTitlesAndRepeatedHeadingsHaveDistinctSlugs() throws {
        for (titles, expected) in [(["Foo", "Foo", "Foo-1"], ["foo", "foo-1", "foo-1-1"]),
                                   (["Foo", "Foo-1", "Foo"], ["foo", "foo-1", "foo-2"])] {
            let data = Data(titles.map { "# \($0)\n" }.joined().utf8)
            let outline = try MCPReadService.outline(in: data, libraryID: UUID(), path: "plan.md")
            XCTAssertEqual(outline.sections.map(\.slug), expected)
            let third = try XCTUnwrap(outline.sections.last)
            let range = try MCPReadService.sectionRange(in: data, sectionID: third.sectionID)
            XCTAssertEqual(String(decoding: data[range], as: UTF8.self), "# \(titles[2])\n")
        }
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

    func testOutlineUsesMetadataBoundaryForPunctuatedKeys() throws {
        for key in ["cost", "cost (usd)"] {
            let header = "---\r\n\(key): 12\r\n---\r\n"
            let text = header + "# Rollout\n"
            XCTAssertEqual(MarkdownMetadata.body(from: text), "# Rollout\n")
            let outline = try MCPReadService.outline(in: Data(text.utf8), libraryID: UUID(), path: "plan.md")
            XCTAssertEqual(outline.sections.map(\.title), ["Rollout"])
            XCTAssertEqual(outline.sections.first?.byteStart, header.utf8.count)
            XCTAssertEqual(outline.sections.first?.line, 4)
        }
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

    func testYAMLFrontmatterFlowCollectionsClosingAtColumn0AndDollarAtKeysDoNotFabricateSetextHeadings() throws {
        // Repro 1: multiline flow sequence closing at column 0
        let flowSequenceSource = """
        ---
        title: Plan
        tags: [
          alpha,
          beta
        ]
        ---
        # Real Heading

        Body.
        """
        let flowSeqData = Data(flowSequenceSource.utf8)
        let flowSeqOutline = try MCPReadService.outline(in: flowSeqData, libraryID: UUID(), path: "flow-seq.md")
        XCTAssertEqual(flowSeqOutline.title, "Real Heading")
        XCTAssertEqual(flowSeqOutline.sections.map { "\($0.level):\($0.title)" }, ["1:Real Heading"])
        XCTAssertEqual(flowSeqOutline.sections[0].line, 8)
        let flowSeqPrefix = String(decoding: flowSeqData[0..<flowSeqOutline.sections[0].byteStart], as: UTF8.self)
        XCTAssertEqual(flowSeqPrefix, "---\ntitle: Plan\ntags: [\n  alpha,\n  beta\n]\n---\n")

        // Repro 2: `$schema` and `@context` keys
        let schemaAtSource = """
        ---
        $schema: https://example.com/schema.json
        @context: https://schema.org
        @type: TechArticle
        title: Plan
        ---
        # Real Heading

        Body.
        """
        let schemaAtData = Data(schemaAtSource.utf8)
        let schemaAtOutline = try MCPReadService.outline(in: schemaAtData, libraryID: UUID(), path: "schema-at.md")
        XCTAssertEqual(schemaAtOutline.title, "Real Heading")
        XCTAssertEqual(schemaAtOutline.sections.map { "\($0.level):\($0.title)" }, ["1:Real Heading"])
        XCTAssertEqual(schemaAtOutline.sections[0].line, 7)
        let schemaAtPrefix = String(decoding: schemaAtData[0..<schemaAtOutline.sections[0].byteStart], as: UTF8.self)
        XCTAssertEqual(
            schemaAtPrefix,
            "---\n$schema: https://example.com/schema.json\n@context: https://schema.org\n@type: TechArticle\ntitle: Plan\n---\n"
        )

        // Nested flow mapping + sequence closing at column 0, quoted brackets, apostrophes, comments, and block scalar with `[` / `---`
        let complexFlowSource = """
        ---
        $id: urn:example:plan
        @owner: core@example.com
        meta: {
          owners: [
            "alice]team",
            'it''s } fine',
            don't-split
          ], # trailing comment
          flags: {
            canary: true
          }
        }
        matrix:
          - [
              1,
              2
        ]
        notes: |
          [unclosed literal bracket inside block scalar
          ---
          still inside block scalar
        ---

        # Top Section

        ## Details
        Body.
        """
        let complexData = Data(complexFlowSource.utf8)
        let complexOutline = try MCPReadService.outline(in: complexData, libraryID: UUID(), path: "complex-flow.md")
        XCTAssertEqual(complexOutline.title, "Top Section")
        XCTAssertEqual(
            complexOutline.sections.map { "\($0.level):\($0.title)" },
            ["1:Top Section", "2:Details"]
        )
        XCTAssertEqual(complexOutline.sections[0].line, 25)
    }

    func testMalformedFlowCollectionsAndThematicBreaksAreNotFalselySwallowedAsFrontmatter() throws {
        // 1. Unclosed flow collection before `---` must not be accepted as YAML frontmatter.
        let unclosedFlow = """
        ---
        title: Plan
        tags: [
          alpha,
          beta
        ---

        # Visible Heading
        """
        let unclosedOutline = try MCPReadService.outline(
            in: Data(unclosedFlow.utf8),
            libraryID: UUID(),
            path: "unclosed.md"
        )
        XCTAssertTrue(unclosedOutline.sections.contains(where: { $0.level == 1 && $0.title == "Visible Heading" }))
        XCTAssertGreaterThan(unclosedOutline.sections.count, 1)

        // 2. Mismatched closing bracket (`[` closed by `}`) must not be accepted as YAML frontmatter.
        let mismatchedFlow = """
        ---
        title: Plan
        tags: [
          alpha
        }
        ---

        # Visible Heading
        """
        let mismatchedOutline = try MCPReadService.outline(
            in: Data(mismatchedFlow.utf8),
            libraryID: UUID(),
            path: "mismatched.md"
        )
        XCTAssertTrue(mismatchedOutline.sections.contains(where: { $0.level == 1 && $0.title == "Visible Heading" }))
        XCTAssertGreaterThan(mismatchedOutline.sections.count, 1)

        // 3. Stray closing bracket at column 0 without an open flow collection must not be accepted as YAML frontmatter.
        let strayBracket = """
        ---
        title: Plan
        ]
        ---

        # Visible Heading
        """
        let strayOutline = try MCPReadService.outline(
            in: Data(strayBracket.utf8),
            libraryID: UUID(),
            path: "stray.md"
        )
        XCTAssertGreaterThan(strayOutline.sections.count, 1)

        // 4. Trailing non-comment prose after closing bracket (Markdown link-like wrap) must not be swallowed.
        let trailingProse = """
        ---
        Note: [link text
        wrapped] is not YAML
        ---

        # Visible Heading
        """
        let trailingOutline = try MCPReadService.outline(
            in: Data(trailingProse.utf8),
            libraryID: UUID(),
            path: "trailing.md"
        )
        XCTAssertGreaterThan(trailingOutline.sections.count, 1)

        // 5. Thematic breaks enclosing a Markdown list (no YAML mapping lines) remain thematic breaks.
        let listBetweenBreaks = """
        ---
        - first item
        - second item
        ---

        # Visible Heading
        """
        let listOutline = try MCPReadService.outline(
            in: Data(listBetweenBreaks.utf8),
            libraryID: UUID(),
            path: "list-breaks.md"
        )
        XCTAssertEqual(listOutline.sections.map { "\($0.level):\($0.title)" }, ["1:Visible Heading"])
        XCTAssertEqual(listOutline.sections[0].line, 6)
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

    func testMultilineLinkReferenceDefinitionsBeforeSetextHeadingExcludeReferenceBytes() throws {
        let source = """
        # Overview
        Read [guide][dest-next], [spec][title-next], [notes][both-next], and [deep][multi-all].

        ## Previous
        Previous body.

        [dest-next]:
        https://example.com/guide
        Setext After Next-Line Destination
        ----------------------------------
        Destination body.

        [title-next]: https://example.com/spec
        "Spec Title"
        Setext After Next-Line Title
        ----------------------------
        Title body.

        [both-next]:
          <https://example.com/notes>
            'Notes Title'
        [chained]: https://example.com/chained
        (Parenthesized Title)
        Setext After Chained Definitions
        ================================
        Chained body.

        [multi
        label]:
        https://example.com/deep
        "Title Line 1
        Title Line 2"
        Setext After Multi-Line Label And Title
        ---------------------------------------
        Deep body.
        """
        let data = Data(source.utf8)
        let outline = try MCPReadService.outline(in: data, libraryID: UUID(), path: "multiline-refs.md")

        XCTAssertEqual(
            outline.sections.map { "\($0.level):\($0.title)" },
            [
                "1:Overview",
                "2:Previous",
                "2:Setext After Next-Line Destination",
                "2:Setext After Next-Line Title",
                "1:Setext After Chained Definitions",
                "2:Setext After Multi-Line Label And Title"
            ]
        )

        // Previous section owns the reference definition that sits before the next sibling Setext heading.
        let previousSection = outline.sections[1]
        let previousSlice = String(
            decoding: data[try MCPReadService.sectionRange(in: data, sectionID: previousSection.sectionID)],
            as: UTF8.self
        )
        XCTAssertTrue(previousSlice.hasPrefix("## Previous\nPrevious body.\n\n[dest-next]:\nhttps://example.com/guide\n"))
        XCTAssertFalse(previousSlice.contains("Setext After Next-Line Destination"))

        let destNextSection = outline.sections[2]
        XCTAssertEqual(destNextSection.line, 9)
        let destNextSlice = String(
            decoding: data[try MCPReadService.sectionRange(in: data, sectionID: destNextSection.sectionID)],
            as: UTF8.self
        )
        XCTAssertTrue(destNextSlice.hasPrefix("Setext After Next-Line Destination\n----------------------------------\nDestination body."))
        XCTAssertTrue(destNextSlice.hasSuffix("[title-next]: https://example.com/spec\n\"Spec Title\"\n"))

        let titleNextSection = outline.sections[3]
        XCTAssertEqual(titleNextSection.line, 15)
        let titleNextSlice = String(
            decoding: data[try MCPReadService.sectionRange(in: data, sectionID: titleNextSection.sectionID)],
            as: UTF8.self
        )
        XCTAssertTrue(titleNextSlice.hasPrefix("Setext After Next-Line Title\n----------------------------\nTitle body."))
        XCTAssertFalse(titleNextSlice.contains("\"Spec Title\""))

        let chainedSection = outline.sections[4]
        XCTAssertEqual(chainedSection.line, 24)
        let chainedSlice = String(
            decoding: data[try MCPReadService.sectionRange(in: data, sectionID: chainedSection.sectionID)],
            as: UTF8.self
        )
        XCTAssertTrue(chainedSlice.hasPrefix("Setext After Chained Definitions\n================================\nChained body."))
        XCTAssertFalse(chainedSlice.contains("[both-next]:"))
        XCTAssertFalse(chainedSlice.contains("(Parenthesized Title)"))

        let multiAllSection = outline.sections[5]
        XCTAssertEqual(multiAllSection.line, 33)
        let multiAllSlice = String(
            decoding: data[try MCPReadService.sectionRange(in: data, sectionID: multiAllSection.sectionID)],
            as: UTF8.self
        )
        XCTAssertEqual(
            multiAllSlice,
            """
            Setext After Multi-Line Label And Title
            ---------------------------------------
            Deep body.
            """
        )
    }

    func testRealMultilineSetextHeadingsAndInvalidReferenceLinesArePreserved() throws {
        let source = """
        First Line Of Heading
        Second Line Of Heading
        ======================
        Standalone multiline body.

        [valid]:
        https://example.com/valid
        "Valid Title"
        Multiline Heading Line 1
        Multiline Heading Line 2
        ------------------------
        Body after valid ref.

        [rewind]: https://example.com/rewind
        "Not A Valid Title" trailing text
        ---------------------------------
        Rewound title becomes heading.

        [not-a-ref]: https://example.com/invalid trailing garbage
        Continuation Of Real Heading
        ----------------------------
        Invalid ref line stays in heading.
        """
        let data = Data(source.utf8)
        let outline = try MCPReadService.outline(in: data, libraryID: UUID(), path: "multiline-headings.md")

        XCTAssertEqual(
            outline.sections.map { "\($0.level):\($0.title)" },
            [
                "1:First Line Of Heading Second Line Of Heading",
                "2:Multiline Heading Line 1 Multiline Heading Line 2",
                "2:\"Not A Valid Title\" trailing text",
                "2:[not-a-ref]: https://example.com/invalid trailing garbage Continuation Of Real Heading"
            ]
        )

        // 1. Standalone multiline Setext heading starts at line 1.
        XCTAssertEqual(outline.sections[0].line, 1)
        let standaloneSlice = String(
            decoding: data[try MCPReadService.sectionRange(in: data, sectionID: outline.sections[0].sectionID)],
            as: UTF8.self
        )
        XCTAssertTrue(standaloneSlice.hasPrefix("First Line Of Heading\nSecond Line Of Heading\n======================\nStandalone multiline body."))

        // 2. Multiline Setext heading after valid multi-line link ref definition starts at line 9 and keeps both heading lines.
        XCTAssertEqual(outline.sections[1].line, 9)
        let afterValidSlice = String(
            decoding: data[try MCPReadService.sectionRange(in: data, sectionID: outline.sections[1].sectionID)],
            as: UTF8.self
        )
        XCTAssertTrue(afterValidSlice.hasPrefix("Multiline Heading Line 1\nMultiline Heading Line 2\n------------------------\nBody after valid ref."))
        XCTAssertFalse(afterValidSlice.contains("\"Valid Title\""))

        // 3. Rewound invalid title line stays as the Setext heading text while [rewind] is excluded.
        XCTAssertEqual(outline.sections[2].line, 15)
        let rewoundSlice = String(
            decoding: data[try MCPReadService.sectionRange(in: data, sectionID: outline.sections[2].sectionID)],
            as: UTF8.self
        )
        XCTAssertTrue(rewoundSlice.hasPrefix("\"Not A Valid Title\" trailing text\n---------------------------------\nRewound title becomes heading."))
        XCTAssertFalse(rewoundSlice.contains("[rewind]:"))

        // 4. Malformed reference line with trailing garbage is part of the Setext heading and must not be stripped.
        XCTAssertEqual(outline.sections[3].line, 19)
        let invalidRefSlice = String(
            decoding: data[try MCPReadService.sectionRange(in: data, sectionID: outline.sections[3].sectionID)],
            as: UTF8.self
        )
        XCTAssertEqual(
            invalidRefSlice,
            """
            [not-a-ref]: https://example.com/invalid trailing garbage
            Continuation Of Real Heading
            ----------------------------
            Invalid ref line stays in heading.
            """
        )
    }

    func testRevisionCheckedSectionReplacementPreservesMultilineReferenceBytesBeforeSetextHeading() throws {
        let workspace = try makeTempDirectory(prefix: "MCPSetextMultilineRefWrite")
        defer { try? FileManager.default.removeItem(at: workspace) }

        let libraryRoot = workspace.appendingPathComponent("Library", isDirectory: true)
        let stateDir = workspace.appendingPathComponent("AppState", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let stateURL = stateDir.appendingPathComponent("state.json", isDirectory: false)

        let original = "# Plan\r\n"
            + "See [runbook][rb] and [metrics][m].\r\n\r\n"
            + "[rb]:\r\n"
            + "https://example.com/runbook\r\n"
            + "\"Runbook Title\"\r\n"
            + "Rollout Steps\r\n"
            + "-------------\r\n"
            + "Old rollout instructions.\r\n\r\n"
            + "[m]: https://example.com/metrics\r\n"
            + "'Metrics Title'\r\n"
            + "Verification\r\n"
            + "------------\r\n"
            + "Old verification.\r\n"

        let fileURL = try writeBytes(Data(original.utf8), to: "plan.md", in: libraryRoot)
        let library = LibraryRecord(displayName: "Synthetic", rootPath: libraryRoot.path)

        let outline = try MCPReadService.outline(library: library, path: "plan.md")
        XCTAssertEqual(
            outline.sections.map { "\($0.level):\($0.title)" },
            ["1:Plan", "2:Rollout Steps", "2:Verification"]
        )

        let rolloutSection = outline.sections[1]
        XCTAssertEqual(rolloutSection.line, 7)

        let readBefore = try MCPReadService.readSection(
            library: library,
            path: "plan.md",
            sectionID: rolloutSection.sectionID
        )
        XCTAssertEqual(
            readBefore.content,
            "Rollout Steps\r\n-------------\r\nOld rollout instructions.\r\n\r\n[m]: https://example.com/metrics\r\n'Metrics Title'\r\n"
        )

        // Replace "Verification" (immediately preceded by multi-line [m] definition with title on next line).
        let verificationSection = outline.sections[2]
        XCTAssertEqual(verificationSection.line, 13)
        let verificationRead = try MCPReadService.readSection(
            library: library,
            path: "plan.md",
            sectionID: verificationSection.sectionID
        )
        XCTAssertEqual(
            verificationRead.content,
            "Verification\r\n------------\r\nOld verification.\r\n"
        )

        let writeResult = try MCPWriteService.apply(
            library: library,
            path: "plan.md",
            expectedRevision: outline.revision,
            content: "Verification\n------------\nUpdated verification checks.\n",
            sectionID: verificationSection.sectionID,
            preview: false,
            stateURL: stateURL,
            resolveSection: { data, sectionID in
                try MCPReadService.sectionRange(in: data, sectionID: sectionID)
            },
            reauthorize: { library }
        )
        XCTAssertTrue(writeResult.applied)
        XCTAssertEqual(writeResult.previousRevision, outline.revision)
        XCTAssertNotEqual(writeResult.revision, outline.revision)

        let updatedAfterFirstWrite = try Data(contentsOf: fileURL)
        let expectedAfterFirstWrite = "# Plan\r\n"
            + "See [runbook][rb] and [metrics][m].\r\n\r\n"
            + "[rb]:\r\n"
            + "https://example.com/runbook\r\n"
            + "\"Runbook Title\"\r\n"
            + "Rollout Steps\r\n"
            + "-------------\r\n"
            + "Old rollout instructions.\r\n\r\n"
            + "[m]: https://example.com/metrics\r\n"
            + "'Metrics Title'\r\n"
            + "Verification\r\n"
            + "------------\r\n"
            + "Updated verification checks.\r\n"
        XCTAssertEqual(updatedAfterFirstWrite, Data(expectedAfterFirstWrite.utf8))

        // Reusing stale revision/sectionID fails cleanly without clobbering.
        XCTAssertThrowsError(
            try MCPWriteService.apply(
                library: library,
                path: "plan.md",
                expectedRevision: outline.revision,
                content: "Verification\n------------\nStale write.\n",
                sectionID: verificationSection.sectionID,
                preview: false,
                stateURL: stateURL,
                resolveSection: { data, sectionID in
                    try MCPReadService.sectionRange(in: data, sectionID: sectionID)
                },
                reauthorize: { library }
            )
        ) { error in
            guard case let MCPWriteError.conflict(conflict) = error else {
                return XCTFail("Expected conflict error for stale revision, got \(error)")
            }
            XCTAssertEqual(conflict.reason, .revisionMismatch)
            XCTAssertEqual(conflict.expectedRevision, outline.revision)
            XCTAssertEqual(conflict.currentRevision, writeResult.revision)
        }

        // Now re-outline and replace "Rollout Steps" (immediately preceded by [rb] with next-line destination & title),
        // keeping its trailing [m] definition untouched by writing only the Rollout Steps body + [m] preservation.
        let outlineV2 = try MCPReadService.outline(library: library, path: "plan.md")
        let rolloutV2 = outlineV2.sections[1]
        let rolloutWrite = try MCPWriteService.apply(
            library: library,
            path: "plan.md",
            expectedRevision: outlineV2.revision,
            content: "Rollout Steps\n-------------\nNew rollout instructions.\n\n[m]: https://example.com/metrics\n'Metrics Title'\n",
            sectionID: rolloutV2.sectionID,
            preview: false,
            stateURL: stateURL,
            resolveSection: { data, sectionID in
                try MCPReadService.sectionRange(in: data, sectionID: sectionID)
            },
            reauthorize: { library }
        )
        XCTAssertTrue(rolloutWrite.applied)

        let finalData = try Data(contentsOf: fileURL)
        let expectedFinal = "# Plan\r\n"
            + "See [runbook][rb] and [metrics][m].\r\n\r\n"
            + "[rb]:\r\n"
            + "https://example.com/runbook\r\n"
            + "\"Runbook Title\"\r\n"
            + "Rollout Steps\r\n"
            + "-------------\r\n"
            + "New rollout instructions.\r\n\r\n"
            + "[m]: https://example.com/metrics\r\n"
            + "'Metrics Title'\r\n"
            + "Verification\r\n"
            + "------------\r\n"
            + "Updated verification checks.\r\n"
        XCTAssertEqual(finalData, Data(expectedFinal.utf8))
    }
}
