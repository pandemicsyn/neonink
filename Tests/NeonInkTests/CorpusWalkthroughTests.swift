import AppKit
import Foundation
@testable import NeonInkCore
@testable import NeonInkRendering
import WebKit
import XCTest

/// Opt-in integration verification against an external synthetic two-library corpus
/// (expected layout: `<NEONINK_CORPUS_DIR>/Harbor` and `<NEONINK_CORPUS_DIR>/Ridge`).
/// Skipped automatically during normal `swift test` runs unless `NEONINK_CORPUS_DIR` is set.
final class CorpusWalkthroughTests: XCTestCase {
    private func corpusRootURL() throws -> URL {
        guard let raw = ProcessInfo.processInfo.environment["NEONINK_CORPUS_DIR"],
              !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw XCTSkip("Set NEONINK_CORPUS_DIR to run the external two-library corpus walkthrough.")
        }
        let url = URL(fileURLWithPath: raw, isDirectory: true).standardizedFileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("NEONINK_CORPUS_DIR does not exist: \(url.path)")
            throw XCTSkip("Corpus path unavailable")
        }
        return url
    }

    @MainActor
    func testFullM1WalkthroughAgainstExternalCorpus() async throws {
        let corpusRoot = try corpusRootURL()
        let harborURL = corpusRoot.appendingPathComponent("Harbor", isDirectory: true)
        let ridgeURL = corpusRoot.appendingPathComponent("Ridge", isDirectory: true)

        var harbor = LibraryRecord(displayName: "Harbor", rootPath: harborURL.path)
        var ridge = LibraryRecord(displayName: "Ridge", rootPath: ridgeURL.path)

        // 1. Scan both libraries & verify Quick Open distinguishes duplicate Index.md and survey/Guide.md
        let harborDocs = try LibraryFileSystem.scanLibrary(harbor).get()
        let ridgeDocs = try LibraryFileSystem.scanLibrary(ridge).get()
        XCTAssertEqual(harborDocs.count, 8, "Harbor should contain 8 supported Markdown/HTML documents")
        XCTAssertEqual(ridgeDocs.count, 4, "Ridge should contain 4 supported Markdown/HTML documents")

        let docsByLib: [UUID: [DocumentItem]] = [harbor.id: harborDocs, ridge.id: ridgeDocs]

        let indexMatches = QuickOpenEngine.search(
            query: "Index.md",
            libraries: [harbor, ridge],
            documentsByLibrary: docsByLib,
            scopeLibraryID: nil
        )
        XCTAssertEqual(indexMatches.count, 2)
        XCTAssertTrue(indexMatches.allSatisfy(\.isDuplicateFileName))
        XCTAssertEqual(Set(indexMatches.map(\.libraryName)), ["Harbor", "Ridge"])

        let guideMatches = QuickOpenEngine.search(
            query: "Guide.md",
            libraries: [harbor, ridge],
            documentsByLibrary: docsByLib,
            scopeLibraryID: nil
        )
        XCTAssertEqual(guideMatches.count, 2)
        XCTAssertTrue(guideMatches.allSatisfy(\.isDuplicateFileName))
        XCTAssertTrue(guideMatches.allSatisfy { $0.item.relativePath == "survey/Guide.md" })

        // Scoped Quick Open returns only the chosen library
        let harborOnlyGuide = QuickOpenEngine.search(
            query: "Guide.md",
            libraries: [harbor, ridge],
            documentsByLibrary: docsByLib,
            scopeLibraryID: harbor.id
        )
        XCTAssertEqual(harborOnlyGuide.count, 1)
        XCTAssertEqual(harborOnlyGuide.first?.libraryName, "Harbor")

        // Follow Index.md -> survey/Guide.md -> ../Index.md in both libraries
        let harborIndexID = DocumentID(libraryID: harbor.id, relativePath: "Index.md")
        let ridgeIndexID = DocumentID(libraryID: ridge.id, relativePath: "Index.md")
        guard case .libraryDocument(let harborGuideID, _) = LibraryFileSystem.resolveLink(
            href: "survey/Guide.md",
            from: harborIndexID,
            in: harbor
        ) else {
            return XCTFail("Expected Harbor Index -> survey/Guide.md to resolve")
        }
        XCTAssertEqual(harborGuideID.relativePath, "survey/Guide.md")
        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "../Index.md", from: harborGuideID, in: harbor),
            .libraryDocument(harborIndexID, fragment: nil)
        )

        guard case .libraryDocument(let ridgeGuideID, _) = LibraryFileSystem.resolveLink(
            href: "survey/Guide.md",
            from: ridgeIndexID,
            in: ridge
        ) else {
            return XCTFail("Expected Ridge Index -> survey/Guide.md to resolve")
        }
        XCTAssertEqual(
            LibraryFileSystem.resolveLink(href: "../Index.md", from: ridgeGuideID, in: ridge),
            .libraryDocument(ridgeIndexID, fragment: nil)
        )

        // Render both Guide.md documents and verify distinct local flag images (blue at Harbor, orange at Ridge)
        let snapshot = AppearancePreferences.default.snapshot(for: .light)
        let harborGuideLoaded = try DocumentLoader.load(documentID: harborGuideID, in: harbor)
        let ridgeGuideLoaded = try DocumentLoader.load(documentID: ridgeGuideID, in: ridge)
        let harborGuideAST = try XCTUnwrap(harborGuideLoaded.parsedDocument)
        let ridgeGuideAST = try XCTUnwrap(ridgeGuideLoaded.parsedDocument)

        let harborRendered = await MarkdownDocumentRenderer.render(
            document: harborGuideAST,
            outline: harborGuideLoaded.outline,
            snapshot: snapshot,
            contentWidth: 720
        )
        let ridgeRendered = await MarkdownDocumentRenderer.render(
            document: ridgeGuideAST,
            outline: ridgeGuideLoaded.outline,
            snapshot: snapshot,
            contentWidth: 720
        )

        let harborFlagColor = try XCTUnwrap(firstAttachmentCenterColor(in: harborRendered.attributedString))
        let ridgeFlagColor = try XCTUnwrap(firstAttachmentCenterColor(in: ridgeRendered.attributedString))
        XCTAssertGreaterThan(harborFlagColor.blueComponent, harborFlagColor.redComponent, "Harbor flag should be blue")
        XCTAssertGreaterThan(ridgeFlagColor.redComponent, ridgeFlagColor.blueComponent, "Ridge flag should be orange")

        // 2. Cross-block copy across list, table, python code, and mermaid source in NSTextView
        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 720, height: 600))
        textView.isEditable = false
        textView.isSelectable = true
        textView.textStorage?.setAttributedString(harborRendered.attributedString)
        let fullText = textView.string as NSString
        let listRange = fullText.range(of: "Check the gauge.")
        let mermaidRange = fullText.range(of: "flowchart LR")
        XCTAssertNotEqual(listRange.location, NSNotFound)
        XCTAssertNotEqual(mermaidRange.location, NSNotFound)
        let spanRange = NSRange(location: listRange.location, length: NSMaxRange(mermaidRange) - listRange.location)
        textView.setSelectedRange(spanRange)
        let selected = fullText.substring(with: textView.selectedRange())
        XCTAssertTrue(selected.contains("Check the gauge."))
        XCTAssertTrue(selected.contains("Dawn"))
        XCTAssertTrue(selected.contains("print(sum(samples))"))
        XCTAssertTrue(selected.contains("flowchart LR"))

        // Jump via outline to Round 24 at Harbor and Round 38 at Ridge, persist, reload, and verify independent recovery
        let round24 = try XCTUnwrap(harborRendered.heading(forSlug: "round-24"))
        let round38 = try XCTUnwrap(ridgeRendered.heading(forSlug: "round-38"))
        let harborAnchor = harborRendered.makeReadingAnchor(atCharacterOffset: round24.range.location, scrollFraction: 0.48)
        let ridgeAnchor = ridgeRendered.makeReadingAnchor(atCharacterOffset: round38.range.location, scrollFraction: 0.76)

        harbor.lastDocumentPath = harborGuideID.relativePath
        ridge.lastDocumentPath = ridgeGuideID.relativePath

        let support = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: support) }

        let store = PersistenceStore(fileURL: support.appendingPathComponent("state.json"))
        try store.save(AppStateSnapshot(libraries: [harbor, ridge], selectedSidebar: .library(harbor.id), currentDocument: harborGuideID))
        try await ReadingPositionStore(databaseURL: store.positionsDatabaseURL).save([harborGuideID: harborAnchor, ridgeGuideID: ridgeAnchor])

        let reloaded = store.load()
        let restoredHarbor = try XCTUnwrap(reloaded.libraries.first { $0.id == harbor.id })
        let restoredRidge = try XCTUnwrap(reloaded.libraries.first { $0.id == ridge.id })
        let positions = ReadingPositionStore(databaseURL: store.positionsDatabaseURL)
        let harborPosition = try await positions.anchor(for: XCTUnwrap(restoredHarbor.lastDocumentID))
        let ridgePosition = try await positions.anchor(for: XCTUnwrap(restoredRidge.lastDocumentID))
        let restoredHarborOffset = harborRendered.resolveCharacterOffset(for: try XCTUnwrap(harborPosition))
        let restoredRidgeOffset = ridgeRendered.resolveCharacterOffset(for: try XCTUnwrap(ridgePosition))
        XCTAssertEqual(harborRendered.activeHeading(atCharacterOffset: restoredHarborOffset)?.outline.title, "Round 24")
        XCTAssertEqual(ridgeRendered.activeHeading(atCharacterOffset: restoredRidgeOffset)?.outline.title, "Round 38")

        // 3. Standalone HTML reports: Static.html and Scripted.html in isolated WKWebView
        for (lib, name) in [(harbor, "Harbor"), (ridge, "Ridge")] {
            for htmlFile in ["Static.html", "Scripted.html"] {
                let docID = DocumentID(libraryID: lib.id, relativePath: htmlFile)
                let loaded = try DocumentLoader.load(documentID: docID, in: lib)
                XCTAssertEqual(loaded.format, .html)
                XCTAssertNil(loaded.fallbackReason)

                let bodyText = try await loadIsolatedHTMLBodyText(fileURL: loaded.fileURL, libraryRoot: lib.rootURL)
                XCTAssertTrue(bodyText.contains("Six markers recovered."), "\(name)/\(htmlFile) should show six markers")
                if htmlFile == "Scripted.html" {
                    XCTAssertTrue(bodyText.contains("Script inactive"), "\(name)/Scripted.html must keep Script inactive")
                    XCTAssertFalse(bodyText.contains("Script ran"), "\(name)/Scripted.html must NEVER run page scripts")
                }
            }
        }

        // 4. Harbor archive boundary files: 1048576, 1048577, 2097152, 2097153
        for expectedBytes in [1_048_576, 1_048_577, 2_097_152] {
            let relPath = "archive/\(expectedBytes).md"
            let docID = DocumentID(libraryID: harbor.id, relativePath: relPath)
            let loadStart = CFAbsoluteTimeGetCurrent()
            let loaded = try DocumentLoader.load(documentID: docID, in: harbor)
            let loadElapsed = CFAbsoluteTimeGetCurrent() - loadStart

            XCTAssertEqual(loaded.fileSizeBytes, Int64(expectedBytes))
            XCTAssertNil(loaded.fallbackReason, "\(relPath) should render within 2 MiB budget")
            XCTAssertEqual(loaded.outline.last?.title, "End of survey \(expectedBytes)")

            let ast = try XCTUnwrap(loaded.parsedDocument)
            let renderStart = CFAbsoluteTimeGetCurrent()
            let rendered = await MarkdownDocumentRenderer.render(
                document: ast,
                outline: loaded.outline,
                snapshot: snapshot,
                contentWidth: 720
            )
            let renderElapsed = CFAbsoluteTimeGetCurrent() - renderStart

            let finalHeading = "End of survey \(expectedBytes)"
            XCTAssertTrue(rendered.attributedString.string.contains(finalHeading), "\(relPath) rendered text must contain final heading")
            XCTAssertEqual(rendered.headings.last?.outline.title, finalHeading)

            if expectedBytes == 2_097_152 {
                // Measure programmatic scroll steps in a real NSTextView with non-contiguous layout
                let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 780, height: 700))
                let storage = NSTextStorage()
                let lm = NSLayoutManager()
                lm.allowsNonContiguousLayout = true
                storage.addLayoutManager(lm)
                let tc = NSTextContainer(size: NSSize(width: 720, height: CGFloat.greatestFiniteMagnitude))
                tc.widthTracksTextView = true
                lm.addTextContainer(tc)
                let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 720, height: 700), textContainer: tc)
                tv.isVerticallyResizable = true
                tv.isHorizontallyResizable = false
                scrollView.documentView = tv
                storage.setAttributedString(rendered.attributedString)
                lm.ensureLayout(forCharacterRange: NSRange(location: 0, length: min(2000, storage.length)))

                var stepTimesMs: [Double] = []
                let maxChar = max(1, storage.length - 1)
                for step in 1...20 {
                    let targetChar = (maxChar * step) / 20
                    let t0 = CFAbsoluteTimeGetCurrent()
                    let r = NSRange(location: min(targetChar, maxChar), length: 1)
                    let gr = lm.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
                    let rect = lm.boundingRect(forGlyphRange: gr, in: tc)
                    scrollView.contentView.scroll(to: NSPoint(x: 0, y: max(0, rect.origin.y)))
                    scrollView.reflectScrolledClipView(scrollView.contentView)
                    let dtMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                    stepTimesMs.append(dtMs)
                }
                let sorted = stepTimesMs.sorted()
                let medianMs = sorted[sorted.count / 2]
                print(String(format: "[CorpusWalkthrough] 2097152.md load=%.3fs render=%.3fs medianScrollStep=%.2fms headings=%d", loadElapsed, renderElapsed, medianMs, rendered.headings.count))
            } else {
                print(String(format: "[CorpusWalkthrough] %d.md load=%.3fs render=%.3fs headings=%d", expectedBytes, loadElapsed, renderElapsed, rendered.headings.count))
            }
        }

        // Over-limit file: 2097153.md -> bounded source fallback
        let overLimitID = DocumentID(libraryID: harbor.id, relativePath: "archive/2097153.md")
        let overLimitLoaded = try DocumentLoader.load(documentID: overLimitID, in: harbor)
        XCTAssertEqual(overLimitLoaded.fileSizeBytes, 2_097_153)
        XCTAssertEqual(overLimitLoaded.fallbackReason, .fileTooLarge(actualBytes: 2_097_153, limitBytes: 2_097_152))
        XCTAssertTrue(overLimitLoaded.isTruncatedExcerpt)
        XCTAssertLessThanOrEqual(overLimitLoaded.sourceText.utf8.count, DocumentLoader.fallbackExcerptBytes)
        XCTAssertNil(overLimitLoaded.parsedDocument)
    }

    private func firstAttachmentCenterColor(in attributed: NSAttributedString) -> NSColor? {
        var found: NSImage?
        attributed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: attributed.length)) { value, _, stop in
            if let attachment = value as? NSTextAttachment, let image = attachment.image {
                found = image
                stop.pointee = true
            }
        }
        guard let image = found,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else {
            return nil
        }
        // Sample near top-left quarter (avoiding white center stripe on flag)
        let x = max(0, rep.pixelsWide / 4)
        let y = max(0, rep.pixelsHigh / 4)
        return rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)
    }

    @MainActor
    private func loadIsolatedHTMLBodyText(fileURL: URL, libraryRoot: URL) async throws -> String {
        let config = HTMLIsolation.makeIsolatedWebViewConfiguration()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), configuration: config)
        let navDelegate = IsolatedNavDelegate(documentURL: fileURL, libraryRootURL: libraryRoot)
        webView.navigationDelegate = navDelegate

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            navDelegate.onFinish = { continuation.resume() }
            navDelegate.onFail = { continuation.resume(throwing: $0) }
            webView.loadFileURL(fileURL, allowingReadAccessTo: libraryRoot)
        }

        let result = try await webView.callAsyncJavaScript(
            "return document.body.innerText;",
            arguments: [:],
            in: nil,
            contentWorld: .defaultClient
        )
        return (result as? String) ?? ""
    }
}

private final class IsolatedNavDelegate: NSObject, WKNavigationDelegate {
    let documentURL: URL
    let libraryRootURL: URL
    var onFinish: (() -> Void)?
    var onFail: ((Error) -> Void)?

    init(documentURL: URL, libraryRootURL: URL) {
        self.documentURL = documentURL
        self.libraryRootURL = libraryRootURL
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        preferences: WKWebpagePreferences,
        decisionHandler: @MainActor @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void
    ) {
        preferences.allowsContentJavaScript = false
        guard let url = navigationAction.request.url,
              HTMLIsolation.isAllowedNavigation(url: url, documentURL: documentURL, libraryRootURL: libraryRootURL) else {
            decisionHandler(.cancel, preferences)
            return
        }
        decisionHandler(.allow, preferences)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        onFinish?()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        onFail?(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        onFail?(error)
    }
}
