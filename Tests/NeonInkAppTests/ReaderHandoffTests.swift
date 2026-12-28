import AppKit
@testable import NeonInk
import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class ReaderHandoffTests: XCTestCase, AppStoreFactoryTestSupport, BoolWaitUntilTestSupport {
    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        (view as? T).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    private func picture(_ view: NSView) throws -> NSBitmapImageRep {
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
    }

    /// Opt in to keep the frames with NEONINK_HANDOFF_FRAMES=<directory>.
    private func keep(_ bitmap: NSBitmapImageRep, _ name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["NEONINK_HANDOFF_FRAMES"] else { return }
        try bitmap.representation(using: .png, properties: [:])?
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
    }

    private func png(_ color: NSColor) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 140, bitsPerSample: 8,
                                                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        color.setFill()
        NSRect(x: 0, y: 0, width: 400, height: 140).fill()
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    private func withWorkspace(
        check: @MainActor (AppStore, NSView, @MainActor (String) -> DocumentID) async throws -> Void
    ) async throws {
        let workspace = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: workspace) }
        let root = workspace.appendingPathComponent("Notes", isDirectory: true)
        let library = LibraryRecord(displayName: "Notes", rootPath: root.path)
        _ = try writeData(png(.systemGreen), to: "aurora.png", in: root)
        _ = try writeData(png(.systemOrange), to: "lagoon.png", in: root)
        _ = try writeUTF8("# Aurora\n\n![Sky](aurora.png)\n\nGreen light over the ridge.\n", to: "Aurora.md", in: root)
        _ = try writeUTF8("# Lagoon\n\n![Water](lagoon.png)\n\nSteam at sunrise.\n", to: "Lagoon.md", in: root)
        let (store, _, _) = try makeStore(appSupportDir: workspace, libraries: [library])
        let host = NSHostingView(rootView: ReaderContainerView(store: store, reviewDraftSession: ReviewInspectorDraftSession())
            .environment(AppSceneCoordinator()))
        let panel = NSPanel(contentRect: NSRect(x: -4000, y: -4000, width: 900, height: 640),
                            styleMask: .borderless, backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderBack(nil)
        defer {
            panel.orderOut(nil)
            panel.contentView = nil
        }
        try await check(store, host) { DocumentID(libraryID: library.id, relativePath: $0) }
        store.sourceEditor.selectMode(.read)
        _ = await store.sourceEditor.flushPendingDraft()
        await shutdownAppStore(store)
    }

    private func isShowing(_ text: String, in host: NSView, store: AppStore) -> Bool {
        guard let editor = views(MarkdownSourceTextView.self, in: host).first else { return false }
        return editor.string.contains(text) && editor.livePreview?.isLoadingImages == false && store.isReaderSettled
    }

    func testSwitchingNotesHoldsTheOldNoteUntilLiveAndItsImagesAreReady() async throws {
        try await withWorkspace { store, host, id in
            store.selectInspector(.review, pin: true)
            store.openDocument(id("Aurora.md"))
            let opened = await waitUntil {
                host.layoutSubtreeIfNeeded()
                return isShowing("# Aurora", in: host, store: store)
            }
            XCTAssertTrue(opened)
            // Wait for the picture itself. A failed image also counts as settled.
            let showsAurora = await waitUntil {
                host.layoutSubtreeIfNeeded()
                return (try? paints(.green, in: picture(host))) == true
            }
            XCTAssertTrue(showsAurora, "The first note never showed its image.")
            try await Task.sleep(for: .milliseconds(100))
            let before = try picture(host)
            try keep(before, "0-before")

            store.openDocument(id("Lagoon.md"))
            var held = 0
            var sawUnfinishedPage = false
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if store.currentDocumentID == id("Lagoon.md") {
                    let ready = isShowing("# Lagoon", in: host, store: store)
                    if store.readerHandoff.isHolding {
                        if held == 0 {
                            XCTAssertEqual(store.openingMode, .live, "The mode picker must not pass through Read.")
                            let during = try picture(host)
                            try keep(during, "1-held")
                            XCTAssertTrue(try matches(before, during), "The held picture must look like the outgoing note.")
                        }
                        held += 1
                    } else if ready {
                        break
                    } else {
                        sawUnfinishedPage = true
                    }
                    XCTAssertTrue(views(NeonInkTextView.self, in: host).isEmpty, "Read must never stand in for Live.")
                }
                try await Task.sleep(for: .milliseconds(2))
            }
            XCTAssertGreaterThan(held, 0)
            XCTAssertFalse(sawUnfinishedPage)
            XCTAssertFalse(store.readerHandoff.isHolding)
            XCTAssertEqual(store.currentDocumentID, id("Lagoon.md"))
            XCTAssertTrue(isShowing("# Lagoon", in: host, store: store))
            XCTAssertTrue(views(NeonInkTextView.self, in: host).isEmpty, "The handoff must end on Live.")
            host.layoutSubtreeIfNeeded()
            let after = try picture(host)
            try keep(after, "2-after")
            XCTAssertTrue(try paints(.orange, in: after), "The new note appeared without its image.")
            XCTAssertFalse(try paints(.green, in: after))
            XCTAssertFalse(try matches(before, after))
        }
    }

    func testMissingNoteLeavesTheCurrentOneInPlace() async throws {
        try await withWorkspace { store, host, id in
            store.openDocument(id("Aurora.md"))
            let opened = await waitUntil {
                host.layoutSubtreeIfNeeded()
                return isShowing("# Aurora", in: host, store: store)
            }
            XCTAssertTrue(opened)
            store.openDocument(id("Missing.md"))
            let refused = await waitUntil {
                store.statusBanner?.kind == .warning && store.statusBanner?.message.contains("Missing.md") == true
            }
            XCTAssertTrue(refused, "No warning named the missing note.")
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(isShowing("# Aurora", in: host, store: store))
            XCTAssertEqual(store.currentDocumentID, id("Aurora.md"))
            XCTAssertFalse(store.readerHandoff.isHolding)
            XCTAssertNil(store.openingMode)
        }
    }

    func testUnsettledNoteReleasesAtTheLimitAndBlocksClicksUntilThen() async throws {
        let stage = ReaderHandoffView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        let panel = NSPanel(contentRect: NSRect(x: -4000, y: -4000, width: 200, height: 100),
                            styleMask: .borderless, backing: .buffered, defer: false)
        let content = NSView(frame: stage.frame)
        panel.contentView = content
        content.addSubview(stage)
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }
        let handoff = ReaderHandoff()
        handoff.stage = stage
        let point = NSPoint(x: 50, y: 50)
        XCTAssertNil(stage.hitTest(point))

        let started = ContinuousClock.now
        handoff.begin { false }
        XCTAssertTrue(handoff.isHolding)
        XCTAssertTrue(stage.hitTest(point) === stage)
        // Moving quickly through a list must not extend the first hold.
        while handoff.isHolding, started.duration(to: .now) < .seconds(2) {
            try await Task.sleep(for: .milliseconds(50))
            if handoff.isHolding { handoff.begin { false } }
        }
        XCTAssertFalse(handoff.isHolding, "Opening more notes extended the hold.")
        XCTAssertGreaterThanOrEqual(started.duration(to: .now), ReaderHandoff.limit)
        XCTAssertNil(stage.hitTest(point))

        handoff.begin { false }
        XCTAssertTrue(handoff.isHolding, "A later open must hold again.")
        stage.setFrameSize(NSSize(width: 180, height: 100))
        XCTAssertFalse(handoff.isHolding, "A picture at the old size must not stay up.")
        XCTAssertNil(stage.hitTest(point))
    }

    private enum Swatch { case green, orange }

    /// Whether one sample image covers a sizable part of the window.
    private func paints(_ swatch: Swatch, in bitmap: NSBitmapImageRep) throws -> Bool {
        var found = 0, total = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 8) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 8) {
                let color = try XCTUnwrap(bitmap.colorAt(x: x, y: y))
                let (red, green, blue) = (color.redComponent, color.greenComponent, color.blueComponent)
                total += 1
                let matches = switch swatch {
                case .green: green > red + 0.25 && green > blue + 0.2
                case .orange: red > green + 0.2 && green > blue + 0.15
                }
                if matches { found += 1 }
            }
        }
        return found * 50 > total
    }

    /// Compare coarse samples. Caret blink and text smoothing can differ.
    private func matches(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) throws -> Bool {
        guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return false }
        var different = 0, total = 0
        for y in stride(from: 0, to: a.pixelsHigh, by: 8) {
            for x in stride(from: 0, to: a.pixelsWide, by: 8) {
                let first = try XCTUnwrap(a.colorAt(x: x, y: y)), second = try XCTUnwrap(b.colorAt(x: x, y: y))
                total += 1
                if abs(first.redComponent - second.redComponent) + abs(first.greenComponent - second.greenComponent)
                    + abs(first.blueComponent - second.blueComponent) > 0.15 { different += 1 }
            }
        }
        return different * 100 < total
    }
}
