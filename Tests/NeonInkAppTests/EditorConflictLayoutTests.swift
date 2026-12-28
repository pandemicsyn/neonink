import AppKit
import CoreGraphics
import Foundation
@testable import NeonInk
@testable import NeonInkCore
import NeonInkKit
import SwiftUI
import XCTest

@MainActor
final class EditorConflictLayoutTests: XCTestCase, BoolWaitUntilTestSupport {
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
        XCTAssertEqual(layout.diffCardCopyButtonTitle, "")
        XCTAssertTrue(layout.stacksIncompleteDiffBanner)
        XCTAssertEqual(layout.incompleteDiffBannerLineLimit, 4)
        XCTAssertEqual(layout.reviewConfirmationLineLimit, 3)
    }

    func testCompactLayoutAt460KeepsFullRecoveryLabelsAndCompactMetrics() {
        let layout = EditorConflictLayout(containerWidth: 460)

        XCTAssertTrue(layout.usesTwoRowHeader)
        XCTAssertTrue(layout.usesCompactModePickerLabels)
        XCTAssertFalse(layout.showsPaneRoleBadges)
        XCTAssertTrue(layout.showsPaneLineMetrics)
        XCTAssertTrue(layout.usesCompactCursorMetric)
        XCTAssertTrue(layout.usesIconOnlyPaneCopyButtons)
        XCTAssertEqual(layout.diffCardCopyButtonTitle, "Copy")
        XCTAssertTrue(layout.stacksIncompleteDiffBanner)
        XCTAssertEqual(layout.incompleteDiffBannerLineLimit, 4)
        XCTAssertEqual(layout.reviewConfirmationLineLimit, 2)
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
        XCTAssertEqual(layout.diffCardCopyButtonTitle, "Copy")
        XCTAssertFalse(layout.stacksIncompleteDiffBanner)
        XCTAssertEqual(layout.incompleteDiffBannerLineLimit, 3)
        XCTAssertEqual(layout.reviewConfirmationLineLimit, 2)
    }

    func testRegularLayoutAt960PreservesFullDesign() {
        let layout = EditorConflictLayout(containerWidth: 960)

        XCTAssertFalse(layout.usesTwoRowHeader)
        XCTAssertFalse(layout.usesCompactModePickerLabels)
        XCTAssertTrue(layout.showsPaneRoleBadges)
        XCTAssertTrue(layout.showsPaneLineMetrics)
        XCTAssertFalse(layout.usesCompactCursorMetric)
        XCTAssertFalse(layout.usesIconOnlyPaneCopyButtons)
        XCTAssertEqual(layout.draftCopyButtonTitle, "Copy My Text")
        XCTAssertEqual(layout.diskCopyButtonTitle, "Copy Saved Text")
        XCTAssertEqual(layout.diffCardCopyButtonTitle, "Copy Saved Text")
        XCTAssertFalse(layout.stacksIncompleteDiffBanner)
        XCTAssertEqual(layout.incompleteDiffBannerLineLimit, 3)
        XCTAssertEqual(layout.reviewConfirmationLineLimit, 2)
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

    func testDisplayModePreservesFullTitles() {
        XCTAssertEqual(EditorConflictDisplayMode.sideBySideMerge.title, "Edit Text")
        XCTAssertEqual(EditorConflictDisplayMode.sideBySideDiff.title, "Diff")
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

    func testResolutionAndCopyControlsStayVisibleAtNarrowAndMediumWidths() async throws {
        for width in [CGFloat(360), 690] {
            var saves = 0
            let hosted = HostedAccessibilityView(EditorConflictView(
                draftText: .constant("# Plan\n\nMy edit.\n"),
                selection: .constant(EditorSelection(location: 0, length: 0)),
                documentID: "plan.md", fileName: "plan.md",
                conflict: EditorConflictState(diskText: "# Plan\n\nSaved edit.\n", diskRevisionLabel: "14b68686"),
                themeSnapshot: AppearancePreferences.default.snapshot(for: .light),
                onSaveAfterReview: { saves += 1 },
                onUseDiskVersion: {}
            ), size: NSSize(width: width, height: 640))
            defer { hosted.close() }
            let bounds = hosted.window.frame
            let footer: [(NSAccessibility.Role, String)] = [
                (.checkBox, "I reviewed these changes"),
                (.button, "Discard Changes and Use Saved File"),
                (.button, "Save Changes to File")
            ]
            func frames(_ controls: [(NSAccessibility.Role, String)]) -> [NSRect] {
                controls.compactMap { hosted.element($0.0, $0.1)?.accessibilityFrame?() }
            }
            // Waits for every control to appear and fit, then checks that none overlap.
            func assertVisible(_ controls: [(NSAccessibility.Role, String)], line: UInt = #line) async {
                let fits = await waitUntil {
                    let found = frames(controls)
                    return found.count == controls.count && found.allSatisfy { !$0.isEmpty && bounds.contains($0) }
                }
                let found = frames(controls)
                XCTAssertTrue(fits, "Missing or clipped at \(width) in \(bounds): \(found)", line: line)
                for (index, frame) in found.enumerated() {
                    for other in found.dropFirst(index + 1) {
                        XCTAssertFalse(frame.intersects(other), "Overlap at \(width): \(found)", line: line)
                    }
                }
            }

            await assertVisible(footer)

            // Saving stays unavailable until the reader confirms the current comparison.
            XCTAssertEqual(hosted.element(.button, "Save Changes to File")?.isAccessibilityEnabled?(), false)
            let comparisonReady = await waitUntil { hosted.element(.checkBox, "I reviewed")?.isAccessibilityEnabled?() == true }
            XCTAssertTrue(comparisonReady)
            XCTAssertEqual(hosted.element(.checkBox, "I reviewed")?.accessibilityPerformPress?(), true)
            let canSave = await waitUntil { hosted.element(.button, "Save Changes to File")?.isAccessibilityEnabled?() == true }
            XCTAssertTrue(canSave)
            XCTAssertEqual(hosted.element(.button, "Save Changes to File")?.accessibilityPerformPress?(), true)
            let saved = await waitUntil { saves > 0 }
            XCTAssertTrue(saved)
            XCTAssertEqual(saves, 1)

            // Copying writes to the shared clipboard, so check the buttons without pressing them.
            let copies: [(NSAccessibility.Role, String)] = [(.button, "Copy your full text"), (.button, "Copy saved version")]
            XCTAssertTrue(frames(copies).isEmpty)
            // AppKit's segments return false even when a press selects them. The Copy buttons prove that it did.
            _ = try XCTUnwrap(hosted.element(.radioButton, "Edit Text")).accessibilityPerformPress?()
            await assertVisible(copies + footer)
            let copyFrames = frames(copies)
            XCTAssertEqual(copyFrames.count, 2)
            XCTAssertLessThanOrEqual(try XCTUnwrap(copyFrames.first).maxX, bounds.midX)
            XCTAssertGreaterThanOrEqual(try XCTUnwrap(copyFrames.last).minX, bounds.midX)
            for (role, name) in copies {
                XCTAssertEqual(hosted.element(role, name)?.isAccessibilityEnabled?(), true)
            }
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
        // DateFormatter can put a narrow no-break space before AM or PM.
        func plain(_ text: String) -> String { text.replacingOccurrences(of: "\u{202F}", with: " ") }
        XCTAssertEqual(plain(sameDayTitle), "Saved 2:30 PM")
        let nextDayTitle = EditorConflictView.savedVersionBadgeTitle(
            modifiedAt: sameDay,
            now: reference.addingTimeInterval(86400),
            calendar: calendar,
            locale: locale,
            timeZone: timeZone
        )
        XCTAssertTrue(nextDayTitle.contains("12/24/26"), nextDayTitle)
        XCTAssertTrue(plain(nextDayTitle).contains("2:30 PM"), nextDayTitle)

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
        let details = try plain(XCTUnwrap(fullDetails))
        for part in ["Dec 24, 2026", "2:30 PM", "Version 14b68686"] { XCTAssertTrue(details.contains(part), details) }

        let defaultConflict = EditorConflictState(diskText: "Updated")
        XCTAssertEqual(
            defaultConflict.reason,
            "The saved file changed while you were editing. Compare it with your changes before saving."
        )
    }
}
