import AppKit
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

@MainActor
final class EditorPaneLayoutTests: XCTestCase {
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

    func testEditorPaneLaysOutCleanlyAcrossResponsiveBreakpoints() throws {
        var draft = "# Migration Rollout Plan\n\nVerify **Rollback** instructions.\n"
        var selection = EditorSelection(location: 35, length: 8)
        let actions = EditorPaneActions(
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

            let textView = try XCTUnwrap(sourceView(host))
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
            statusMessage: "Recovery storage is unavailable. Keep the editor open or copy your changes before closing."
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
            let editor = try XCTUnwrap(sourceView(host)?.enclosingScrollView)
            let frame = editor.convert(editor.bounds, to: host)
            XCTAssertGreaterThan(frame.height, 180)
            XCTAssertTrue(host.bounds.contains(frame), "Visible editor frame at \(width) points: \(frame)")
        }

        func viewport(failure: String?, status: String?, width: CGFloat) throws -> CGFloat {
            var changed = state
            changed.saveState = failure.map { .failed($0) } ?? .dirty
            changed.statusMessage = status
            let host = NSHostingView(rootView: EditorPane(
                text: .constant("# Rollout"),
                selection: .constant(EditorSelection(location: 0, length: 0)),
                state: changed,
                themeSnapshot: lightTheme,
                actions: EditorPaneActions(onSave: {}, onReturnToReader: { _ in })
            ))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 600)
            host.layoutSubtreeIfNeeded()
            return try XCTUnwrap(sourceView(host)?.enclosingScrollView).frame.height
        }
        // Both messages take height from the editor, so a missing one leaves the editor too tall.
        let failure = try XCTUnwrap(state.saveState.failureMessage)
        let status = try XCTUnwrap(state.statusMessage)
        for width in [CGFloat(820), 360, 540] {
            let both = try viewport(failure: failure, status: status, width: width)
            XCTAssertGreaterThanOrEqual(try viewport(failure: nil, status: status, width: width) - both, 20, "\(width)")
            XCTAssertGreaterThanOrEqual(try viewport(failure: failure, status: nil, width: width) - both, 20, "\(width)")
        }
        // At this width each message wraps, so its text must be the one shown.
        let both = try viewport(failure: failure, status: status, width: 360)
        XCTAssertGreaterThanOrEqual(try viewport(failure: "A", status: status, width: 360) - both, 10)
        XCTAssertGreaterThanOrEqual(try viewport(failure: failure, status: "A", width: 360) - both, 10)
    }
}
