import AppKit
import CoreGraphics
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import SwiftUI
import XCTest

@MainActor
final class EditorConflictLayoutTests: XCTestCase {
    func testWidthTiersCoverTargetBreakpointsAndBoundaries() {
        XCTAssertEqual(EditorConflictLayout(containerWidth: 360).tier, .narrow)
        XCTAssertEqual(EditorConflictLayout(containerWidth: 419).tier, .narrow)
        XCTAssertEqual(EditorConflictLayout(containerWidth: 420).tier, .compact)
        XCTAssertEqual(EditorConflictLayout(containerWidth: 460).tier, .compact)
        XCTAssertEqual(EditorConflictLayout(containerWidth: 639).tier, .compact)
        XCTAssertEqual(EditorConflictLayout(containerWidth: 640).tier, .medium)
        XCTAssertEqual(EditorConflictLayout(containerWidth: 690).tier, .medium)
        XCTAssertEqual(EditorConflictLayout(containerWidth: 839).tier, .medium)
        XCTAssertEqual(EditorConflictLayout(containerWidth: 840).tier, .regular)
        XCTAssertEqual(EditorConflictLayout(containerWidth: 960).tier, .regular)
        XCTAssertEqual(EditorConflictLayout(containerWidth: 0).tier, .regular)
    }

    func testNarrowLayoutAt360UsesCompactChromeAndBoundedChips() throws {
        let layout = EditorConflictLayout(containerWidth: 360)

        XCTAssertTrue(layout.usesTwoRowHeader)
        XCTAssertTrue(layout.usesCompactModePickerLabels)
        XCTAssertFalse(layout.showsPaneRoleBadges)
        XCTAssertFalse(layout.showsPaneLineMetrics)
        XCTAssertTrue(layout.usesIconOnlyPaneCopyButtons)
        XCTAssertFalse(layout.showsHunkStripGuidance)
        XCTAssertTrue(layout.usesTwoRowHunkChip)
        XCTAssertTrue(layout.usesIconOnlyHunkCopyButton)
        XCTAssertEqual(layout.hunkMergeButtonTitle, "Merge")
        XCTAssertTrue(layout.usesTwoRowDiffCardHeader)
        XCTAssertEqual(layout.diffCardCopyButtonTitle, "")
        XCTAssertEqual(layout.diffCardMergeButtonTitle, "Merge")
        XCTAssertTrue(layout.stacksIncompleteDiffBanner)
        XCTAssertEqual(layout.incompleteDiffBannerLineLimit, 4)
        XCTAssertTrue(layout.usesTwoRowFooter)
        XCTAssertEqual(layout.reviewConfirmationLineLimit, 3)
        XCTAssertEqual(layout.useDiskButtonTitle, "Use Disk…")
        XCTAssertEqual(layout.saveReviewedButtonTitle, "Save Reviewed")

        let singleChipWidth = try XCTUnwrap(layout.compactHunkChipWidth(hunkCount: 1))
        XCTAssertEqual(singleChipWidth, 340)
        XCTAssertLessThanOrEqual(singleChipWidth + layout.hunkStripHorizontalPadding * 2, 360)

        let multiChipWidth = try XCTUnwrap(layout.compactHunkChipWidth(hunkCount: 3))
        XCTAssertLessThan(multiChipWidth, singleChipWidth)
        XCTAssertGreaterThanOrEqual(multiChipWidth, 220)
    }

    func testCompactLayoutAt460KeepsFullRecoveryLabelsAndCompactMetrics() throws {
        let layout = EditorConflictLayout(containerWidth: 460)

        XCTAssertTrue(layout.usesTwoRowHeader)
        XCTAssertTrue(layout.usesCompactModePickerLabels)
        XCTAssertFalse(layout.showsPaneRoleBadges)
        XCTAssertTrue(layout.showsPaneLineMetrics)
        XCTAssertTrue(layout.usesCompactCursorMetric)
        XCTAssertTrue(layout.usesIconOnlyPaneCopyButtons)
        XCTAssertFalse(layout.showsHunkStripGuidance)
        XCTAssertTrue(layout.usesTwoRowHunkChip)
        XCTAssertFalse(layout.usesIconOnlyHunkCopyButton)
        XCTAssertEqual(layout.hunkMergeButtonTitle, "Merge into Draft")
        XCTAssertTrue(layout.usesTwoRowDiffCardHeader)
        XCTAssertEqual(layout.diffCardCopyButtonTitle, "Copy")
        XCTAssertEqual(layout.diffCardMergeButtonTitle, "Merge into Draft")
        XCTAssertEqual(layout.incompleteDiffBannerLineLimit, 4)
        XCTAssertTrue(layout.usesTwoRowFooter)
        XCTAssertEqual(layout.reviewConfirmationLineLimit, 2)
        XCTAssertEqual(layout.useDiskButtonTitle, "Use Disk Version…")
        XCTAssertEqual(layout.saveReviewedButtonTitle, "Save Reviewed Draft")

        let singleChipWidth = try XCTUnwrap(layout.compactHunkChipWidth(hunkCount: 1))
        XCTAssertEqual(singleChipWidth, 436)
        XCTAssertLessThanOrEqual(singleChipWidth + layout.hunkStripHorizontalPadding * 2, 460)
    }

    func testMediumLayoutAt690PreventsPaneCopyWrapAndFooterClip() {
        let layout = EditorConflictLayout(containerWidth: 690)

        XCTAssertFalse(layout.usesTwoRowHeader)
        XCTAssertTrue(layout.usesCompactModePickerLabels)
        XCTAssertTrue(layout.showsPaneRoleBadges)
        XCTAssertTrue(layout.showsPaneLineMetrics)
        XCTAssertFalse(layout.usesCompactCursorMetric)
        XCTAssertFalse(layout.usesIconOnlyPaneCopyButtons)
        XCTAssertEqual(layout.draftCopyButtonTitle, "Copy")
        XCTAssertEqual(layout.diskCopyButtonTitle, "Copy")
        XCTAssertTrue(layout.showsHunkStripGuidance)
        XCTAssertFalse(layout.usesTwoRowHunkChip)
        XCTAssertNil(layout.compactHunkChipWidth(hunkCount: 1))
        XCTAssertFalse(layout.usesTwoRowDiffCardHeader)
        XCTAssertEqual(layout.diffCardCopyButtonTitle, "Copy")
        XCTAssertEqual(layout.diffCardMergeButtonTitle, "Merge into Draft")
        XCTAssertFalse(layout.stacksIncompleteDiffBanner)
        XCTAssertEqual(layout.incompleteDiffBannerLineLimit, 3)
        XCTAssertTrue(layout.usesTwoRowFooter)
        XCTAssertEqual(layout.reviewConfirmationLineLimit, 2)
        XCTAssertEqual(layout.useDiskButtonTitle, "Use Disk Version…")
        XCTAssertEqual(layout.saveReviewedButtonTitle, "Save Reviewed Draft")
    }

    func testRegularLayoutAt960PreservesFullDesign() {
        let layout = EditorConflictLayout(containerWidth: 960)

        XCTAssertFalse(layout.usesTwoRowHeader)
        XCTAssertFalse(layout.usesCompactModePickerLabels)
        XCTAssertTrue(layout.showsPaneRoleBadges)
        XCTAssertTrue(layout.showsPaneLineMetrics)
        XCTAssertFalse(layout.usesCompactCursorMetric)
        XCTAssertFalse(layout.usesIconOnlyPaneCopyButtons)
        XCTAssertEqual(layout.draftCopyButtonTitle, "Copy Draft")
        XCTAssertEqual(layout.diskCopyButtonTitle, "Copy On Disk")
        XCTAssertTrue(layout.showsHunkStripGuidance)
        XCTAssertFalse(layout.usesTwoRowHunkChip)
        XCTAssertNil(layout.compactHunkChipWidth(hunkCount: 1))
        XCTAssertFalse(layout.usesTwoRowDiffCardHeader)
        XCTAssertEqual(layout.diffCardCopyButtonTitle, "Copy On Disk")
        XCTAssertEqual(layout.diffCardMergeButtonTitle, "Merge into Draft")
        XCTAssertFalse(layout.stacksIncompleteDiffBanner)
        XCTAssertEqual(layout.incompleteDiffBannerLineLimit, 3)
        XCTAssertFalse(layout.usesTwoRowFooter)
        XCTAssertEqual(layout.reviewConfirmationLineLimit, 2)
        XCTAssertEqual(layout.useDiskButtonTitle, "Use Disk Version…")
        XCTAssertEqual(layout.saveReviewedButtonTitle, "Save Reviewed Draft")
    }

    func testDisplayModePreservesFullTitlesAndProvidesCompactLabels() {
        XCTAssertEqual(EditorConflictDisplayMode.sideBySideMerge.title, "Side-by-Side Merge")
        XCTAssertEqual(EditorConflictDisplayMode.sideBySideDiff.title, "Side-by-Side Diff")
        XCTAssertEqual(EditorConflictDisplayMode.sideBySideMerge.compactTitle, "Merge")
        XCTAssertEqual(EditorConflictDisplayMode.sideBySideDiff.compactTitle, "Diff")
    }

    func testConflictViewDefaultHostingSizingKeepsPracticalMinimumHeight() {
        let draft = """
        # Storage Engine Migration Plan

        Local draft edits awaiting review.
        """
        let conflict = EditorConflictState(
            diskText: """
            # Storage Engine Migration Plan

            External revision saved to disk.
            """,
            diskRevisionLabel: "14b68686"
        )
        let conflictView = EditorConflictView(
            draftText: .constant(draft),
            selection: .constant(EditorSelection(location: 0, length: 0)),
            documentID: "plans/migration-plan.md",
            conflict: conflict,
            themeSnapshot: AppearancePreferences.default.snapshot(for: .light),
            onSaveAfterReview: {},
            onUseDiskVersion: {}
        )

        let windowHost = NSHostingView(rootView: conflictView)
        XCTAssertTrue(windowHost.sizingOptions.contains(.minSize))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        windowHost.frame = NSRect(x: 0, y: 0, width: 960, height: 640)
        window.contentView = windowHost
        windowHost.layoutSubtreeIfNeeded()

        let windowedFitting = windowHost.fittingSize
        XCTAssertGreaterThan(windowedFitting.height, 0)
        XCTAssertLessThan(
            windowedFitting.height,
            450,
            "Bounded conflict labels must not inflate NSHostingView minimum height"
        )
        XCTAssertEqual(windowHost.bounds.height, 640, accuracy: 1.0)

        let responsiveHost = NSHostingView(rootView: conflictView)
        XCTAssertTrue(responsiveHost.sizingOptions.contains(.minSize))
        for width in [CGFloat(960), 690, 460, 360] {
            responsiveHost.frame = NSRect(x: 0, y: 0, width: width, height: 640)
            responsiveHost.layoutSubtreeIfNeeded()
            let fitting = responsiveHost.fittingSize
            XCTAssertGreaterThan(fitting.height, 0)
            XCTAssertLessThan(
                fitting.height,
                450,
                "Conflict view minimum fitting height exceeded practical bounds at width \(width)"
            )
        }
    }
}
