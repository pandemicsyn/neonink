import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class EditorPaneLayoutTests: XCTestCase {
    private var lightTheme: ResolvedThemeSnapshot {
        AppearancePreferences.default.snapshot(for: .light)
    }

    func testToolbarLayoutTransitionsAcrossWideCompactAndUltraCompactWidths() {
        XCTAssertEqual(EditorPaneLayout.toolbarLayout(for: 960), .wide)
        XCTAssertEqual(EditorPaneLayout.toolbarLayout(for: 690), .wide)
        XCTAssertEqual(EditorPaneLayout.toolbarLayout(for: EditorPaneLayout.wideToolbarThreshold), .wide)

        XCTAssertEqual(EditorPaneLayout.toolbarLayout(for: EditorPaneLayout.wideToolbarThreshold - 1), .compactTwoRow)
        XCTAssertEqual(EditorPaneLayout.toolbarLayout(for: 460), .compactTwoRow)
        XCTAssertEqual(EditorPaneLayout.toolbarLayout(for: 360), .compactTwoRow)
        XCTAssertEqual(EditorPaneLayout.toolbarLayout(for: EditorPaneLayout.ultraCompactToolbarThreshold), .compactTwoRow)

        XCTAssertEqual(
            EditorPaneLayout.toolbarLayout(for: EditorPaneLayout.ultraCompactToolbarThreshold - 1),
            .ultraCompactStacked
        )
        XCTAssertEqual(EditorPaneLayout.toolbarLayout(for: 240), .ultraCompactStacked)

        XCTAssertEqual(EditorPaneLayout.toolbarLayout(for: 0), .wide)
        XCTAssertEqual(EditorPaneLayout.toolbarLayout(for: .infinity), .wide)
    }

    func testRecoveryBannerLayoutTransitionsAtCompactWidths() {
        XCTAssertEqual(EditorPaneLayout.recoveryBannerLayout(for: 960), .inline)
        XCTAssertEqual(EditorPaneLayout.recoveryBannerLayout(for: 690), .inline)
        XCTAssertEqual(EditorPaneLayout.recoveryBannerLayout(for: EditorPaneLayout.inlineRecoveryBannerThreshold), .inline)

        XCTAssertEqual(
            EditorPaneLayout.recoveryBannerLayout(for: EditorPaneLayout.inlineRecoveryBannerThreshold - 1),
            .stacked
        )
        XCTAssertEqual(EditorPaneLayout.recoveryBannerLayout(for: 460), .stacked)
        XCTAssertEqual(EditorPaneLayout.recoveryBannerLayout(for: 360), .stacked)
        XCTAssertEqual(EditorPaneLayout.recoveryBannerLayout(for: 240), .stacked)

        XCTAssertEqual(EditorPaneLayout.recoveryBannerLayout(for: 0), .inline)
        XCTAssertEqual(EditorPaneLayout.recoveryBannerLayout(for: .infinity), .inline)
    }

    func testTitleAndPillInlinePolicyPreservesPillWithoutCrushingTitle() {
        XCTAssertTrue(EditorPaneLayout.shouldKeepTitleAndPillInline(availableWidth: 336, pillWidth: 110))
        XCTAssertTrue(EditorPaneLayout.shouldKeepTitleAndPillInline(availableWidth: 220, pillWidth: 110))
        XCTAssertFalse(EditorPaneLayout.shouldKeepTitleAndPillInline(availableWidth: 160, pillWidth: 110))
        XCTAssertTrue(EditorPaneLayout.shouldKeepTitleAndPillInline(availableWidth: 0, pillWidth: 110))
    }

    func testEditorPaneLaysOutCleanlyAcrossResponsiveBreakpoints() throws {
        var draft = "# Migration Rollout Plan\n\nVerify **Rollback** instructions.\n"
        var selection = EditorSelection(location: 35, length: 8)
        let actions = EditorPaneActions(
            onSave: {},
            onReturnToReader: { _ in },
            onRecoverDraft: {},
            onDiscardDraft: {}
        )
        let state = EditorPaneState(
            documentID: "migration-rollout-plan.md",
            documentTitle: "Migration Rollout Plan",
            relativePath: "plans/migration-rollout-plan.md",
            saveState: .dirty,
            canSave: true,
            draftRecovery: EditorDraftRecoveryState(
                summary: "An unsaved draft from an earlier edit was kept safely.",
                draftSavedAt: Date().addingTimeInterval(-180)
            ),
            lineEndingDisplayLabel: "LF"
        )

        let pane = EditorPane(
            text: Binding(get: { draft }, set: { draft = $0 }),
            selection: Binding(get: { selection }, set: { selection = $0 }),
            state: state,
            themeSnapshot: lightTheme,
            actions: actions
        )

        let host = NSHostingView(rootView: pane)
        XCTAssertTrue(host.sizingOptions.contains(.minSize))

        var viewportHeights: [CGFloat] = []
        for width in [CGFloat(960), 690, 460, 360, 260, 960] {
            host.frame = NSRect(x: 0, y: 0, width: width, height: 700)
            host.layoutSubtreeIfNeeded()

            let fitting = host.fittingSize
            XCTAssertGreaterThan(fitting.height, 0)
            XCTAssertLessThan(
                fitting.height,
                450,
                "EditorPane minimum fitting height exceeded practical bounds at width \(width)"
            )

            let textView = try XCTUnwrap(firstSourceTextView(in: host))
            let scrollView = try XCTUnwrap(textView.enclosingScrollView)
            XCTAssertNotNil(textView.textLayoutManager)
            XCTAssertEqual(textView.string, draft)
            XCTAssertEqual(scrollView.frame.width, width, accuracy: 1.0)
            XCTAssertGreaterThan(scrollView.frame.height, 200)
            XCTAssertLessThan(scrollView.frame.height, 700)
            viewportHeights.append(scrollView.frame.height)
        }

        // Ultra-compact stacked chrome (260pt) takes more height than wide chrome (960pt),
        // and resizing back to 960pt restores the original viewport height without feedback drift.
        XCTAssertLessThan(viewportHeights[4], viewportHeights[0])
        XCTAssertEqual(viewportHeights[5], viewportHeights[0], accuracy: 1.0)
    }

    func testSaveFailureAndDraftWarningFitInsideTheEditorWindow() throws {
        let state = EditorPaneState(
            documentID: "rollout.md",
            documentTitle: "Rollout",
            saveState: .failed("Your edits are still in the editor. Check write permissions for this file and its folder, then try saving again."),
            canSave: true,
            statusMessage: "Draft storage is unavailable. Keep the editor open or copy your changes before closing."
        )
        let host = NSHostingView(rootView: EditorPane(
            text: .constant("# Rollout"),
            selection: .constant(EditorSelection(location: 0, length: 0)),
            state: state,
            themeSnapshot: lightTheme,
            actions: EditorPaneActions(onSave: {}, onReturnToReader: { _ in })
        ))

        // The split view asks for a minimum size before it provides the actual width.
        // An unconstrained banner used to force the whole window past 1,500 points.
        for width in [CGFloat(820), 360, 540] {
            host.frame = NSRect(x: 0, y: 0, width: width, height: 600)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThan(host.fittingSize.height, 450)
            let editor = try XCTUnwrap(firstSourceTextView(in: host)?.enclosingScrollView)
            let frame = editor.convert(editor.bounds, to: host)
            XCTAssertGreaterThan(frame.height, 180)
            XCTAssertTrue(host.bounds.contains(frame), "Visible editor frame at \(width) points: \(frame)")
        }
    }

    private func firstSourceTextView(in root: NSView) -> MarkdownSourceTextView? {
        if let textView = root as? MarkdownSourceTextView {
            return textView
        }
        for subview in root.subviews {
            if let found = firstSourceTextView(in: subview) {
                return found
            }
        }
        return nil
    }
}
