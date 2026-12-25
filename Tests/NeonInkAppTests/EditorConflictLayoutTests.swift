import AppKit
import CoreGraphics
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import NeonInkKit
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

    func testNarrowLayoutAt360UsesCompactChromeAndBoundedChips() {
        let layout = EditorConflictLayout(containerWidth: 360)

        XCTAssertTrue(layout.usesTwoRowHeader)
        XCTAssertTrue(layout.usesCompactModePickerLabels)
        XCTAssertFalse(layout.showsPaneRoleBadges)
        XCTAssertFalse(layout.showsPaneLineMetrics)
        XCTAssertTrue(layout.usesIconOnlyPaneCopyButtons)
        XCTAssertTrue(layout.usesTwoRowDiffCardHeader)
        XCTAssertEqual(layout.diffCardCopyButtonTitle, "")
        XCTAssertEqual(layout.diffCardMergeButtonTitle, "Use Saved Change")
        XCTAssertTrue(layout.stacksIncompleteDiffBanner)
        XCTAssertEqual(layout.incompleteDiffBannerLineLimit, 4)
        XCTAssertTrue(layout.usesTwoRowFooter)
        XCTAssertEqual(layout.reviewConfirmationLineLimit, 3)
        XCTAssertEqual(layout.useDiskButtonTitle, "Discard Draft and Use Saved File…")
        XCTAssertEqual(layout.saveReviewedButtonTitle, "Save Draft to File")
    }

    func testCompactLayoutAt460KeepsFullRecoveryLabelsAndCompactMetrics() {
        let layout = EditorConflictLayout(containerWidth: 460)

        XCTAssertTrue(layout.usesTwoRowHeader)
        XCTAssertTrue(layout.usesCompactModePickerLabels)
        XCTAssertFalse(layout.showsPaneRoleBadges)
        XCTAssertTrue(layout.showsPaneLineMetrics)
        XCTAssertTrue(layout.usesCompactCursorMetric)
        XCTAssertTrue(layout.usesIconOnlyPaneCopyButtons)
        XCTAssertTrue(layout.usesTwoRowDiffCardHeader)
        XCTAssertEqual(layout.diffCardCopyButtonTitle, "Copy")
        XCTAssertEqual(layout.diffCardMergeButtonTitle, "Use Saved Change")
        XCTAssertEqual(layout.incompleteDiffBannerLineLimit, 4)
        XCTAssertTrue(layout.usesTwoRowFooter)
        XCTAssertEqual(layout.reviewConfirmationLineLimit, 2)
        XCTAssertEqual(layout.useDiskButtonTitle, "Discard Draft and Use Saved File…")
        XCTAssertEqual(layout.saveReviewedButtonTitle, "Save Draft to File")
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
        XCTAssertFalse(layout.usesTwoRowDiffCardHeader)
        XCTAssertEqual(layout.diffCardCopyButtonTitle, "Copy")
        XCTAssertEqual(layout.diffCardMergeButtonTitle, "Use Saved Change")
        XCTAssertFalse(layout.stacksIncompleteDiffBanner)
        XCTAssertEqual(layout.incompleteDiffBannerLineLimit, 3)
        XCTAssertTrue(layout.usesTwoRowFooter)
        XCTAssertEqual(layout.reviewConfirmationLineLimit, 2)
        XCTAssertEqual(layout.useDiskButtonTitle, "Discard Draft and Use Saved File…")
        XCTAssertEqual(layout.saveReviewedButtonTitle, "Save Draft to File")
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
        XCTAssertEqual(layout.diskCopyButtonTitle, "Copy Saved Text")
        XCTAssertFalse(layout.usesTwoRowDiffCardHeader)
        XCTAssertEqual(layout.diffCardCopyButtonTitle, "Copy Saved Text")
        XCTAssertEqual(layout.diffCardMergeButtonTitle, "Use Saved Change")
        XCTAssertFalse(layout.stacksIncompleteDiffBanner)
        XCTAssertEqual(layout.incompleteDiffBannerLineLimit, 3)
        XCTAssertFalse(layout.usesTwoRowFooter)
        XCTAssertEqual(layout.reviewConfirmationLineLimit, 2)
        XCTAssertEqual(layout.useDiskButtonTitle, "Discard Draft and Use Saved File…")
        XCTAssertEqual(layout.saveReviewedButtonTitle, "Save Draft to File")
    }

    func testChangeCursorWrapsAndClampsAfterMerge() {
        var cursor = ChangeCursor()
        for expected in [1, 2, 0] {
            cursor.index = cursor.stepping(1, count: 3)
            XCTAssertEqual(cursor.index, expected)
        }
        cursor.index = cursor.stepping(-1, count: 3)
        XCTAssertEqual(cursor.index, 2)
        XCTAssertEqual(cursor.clamped(to: 2), 1)
        XCTAssertEqual(cursor.stepping(-1, count: 0), 0)
    }

    func testDisplayModePreservesFullTitlesAndProvidesCompactLabels() {
        XCTAssertEqual(EditorConflictDisplayMode.sideBySideMerge.title, "Edit Draft")
        XCTAssertEqual(EditorConflictDisplayMode.sideBySideDiff.title, "Diff")
        XCTAssertEqual(EditorConflictDisplayMode.sideBySideMerge.compactTitle, "Edit Draft")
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
            fileName: "migration-plan.md",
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

    func testSavedVersionBadgeUsesLocalTimeOrNeutralLabelAndKeepsVersionInDetails() throws {
        let timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let locale = Locale(identifier: "en_US_POSIX")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let reference = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 15, minute: 0)))
        let sameDay = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 14, minute: 30)))

        XCTAssertEqual(
            EditorConflictView.savedVersionBadgeTitle(
                modifiedAt: nil,
                now: reference,
                calendar: calendar,
                locale: locale,
                timeZone: timeZone
            ),
            "Saved version"
        )
        let sameDayTitle = EditorConflictView.savedVersionBadgeTitle(
            modifiedAt: sameDay,
            now: reference,
            calendar: calendar,
            locale: locale,
            timeZone: timeZone
        )
        XCTAssertTrue(sameDayTitle.hasPrefix("Saved "), sameDayTitle)
        XCTAssertFalse(sameDayTitle.contains("14b68686"), sameDayTitle)

        let unknownTimeDetails = EditorConflictView.savedVersionDetails(
            modifiedAt: nil,
            revisionLabel: "14b68686",
            locale: locale,
            timeZone: timeZone
        )
        XCTAssertEqual(unknownTimeDetails, "Version 14b68686")

        let fullDetails = EditorConflictView.savedVersionDetails(
            modifiedAt: sameDay,
            revisionLabel: "14b68686",
            locale: locale,
            timeZone: timeZone
        )
        XCTAssertTrue(fullDetails?.contains("Version 14b68686") == true)

        let defaultConflict = EditorConflictState(diskText: "Updated")
        XCTAssertEqual(
            defaultConflict.reason,
            "The saved file changed while you were editing. Compare it with your draft before saving."
        )
    }
}
