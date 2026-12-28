import Foundation
@testable import NeonInkCore
import XCTest

final class LibraryItemOperationTests: XCTestCase {
    private let base = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
    private var root: URL { base.appendingPathComponent("Library") }
    private var state: URL { base.appendingPathComponent("state.json") }
    private var trash: URL { base.appendingPathComponent("Trash") }
    private var library: LibraryRecord {
        LibraryRecord(displayName: "Library", rootPath: root.path, exclusions: ["Private"], rootIdentity: LibraryRootIdentity.capture(at: root))
    }

    override func setUpWithError() throws {
        for dir in [trash, root.appendingPathComponent("Field/Day"), root.appendingPathComponent("Archive")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        for path in ["Field/Day/A.md", "Field/Day/B.md", "Field/.DS_Store", "Field/photo.jpg"] {
            try Data("same".utf8).write(to: root.appendingPathComponent(path))
        }
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: base) }

    func testExistingFinderNamesAllowOperationsButNewNamesRejectColons() throws {
        let folder = root.appendingPathComponent("A:B")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let bytes = Data("June".utf8)
        try bytes.write(to: folder.appendingPathComponent("Plan:June.md"))
        let path = "A:B/Plan:June.md"
        XCTAssertNoThrow(try LibraryItemPlan(library: library, source: path, action: .trash))
        XCTAssertThrowsError(try LibraryItemPlan(library: library, source: path, action: .move, destination: "A:B/New:Name.md")) {
            guard case ItemOperationError.invalid(.forbiddenCharacters) = $0 else { return XCTFail(String(describing: $0)) }
        }
        _ = try LibraryItemPlan(library: library, source: "A:B", action: .copy, destination: "Trips").execute(stateURL: state)
        _ = try LibraryItemPlan(library: library, source: path, action: .move, destination: "A:B/Plan June.md").execute(stateURL: state)
        for result in ["Trips/Plan:June.md", "A:B/Plan June.md"] {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(result)), bytes)
        }
    }

    func testCopyThenMoveCarriesOnlyOriginalIDs() async throws {
        let scanner = LibrarySnapshotScanner()
        let record = library
        let before = try await scanner.scanSnapshot(for: record).get()
        let copy = try LibraryItemPlan(library: record, source: "Field", action: .copy, destination: "Trip")
        _ = try copy.execute(stateURL: state)
        let move = try LibraryItemPlan(library: record, source: "Field", action: .move, destination: "Archive/Field")
        XCTAssertEqual(move.mapping["Field/Day/A.md"], "Archive/Field/Day/A.md")
        _ = try move.execute(stateURL: state)
        let after = try await scanner.scanAndReconcile(record, against: before).get()
        XCTAssertEqual(after.reconciliation?.renamed.count, 2)
        XCTAssertEqual(after.reconciliation?.added.map(\.relativePath), ["Trip/Day/A.md", "Trip/Day/B.md"])
        for path in ["Trip/.DS_Store", "Trip/photo.jpg", "Archive/Field/Day/A.md"] {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(path)), Data("same".utf8))
        }
    }

    func testTrashInventoryAndUndoRefuseConflicts() throws {
        let hidden = root.appendingPathComponent("Field/Private/Hidden.md")
        try FileManager.default.createDirectory(at: hidden.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: hidden)
        try Data().write(to: trash.appendingPathComponent("Field"))
        XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Field", action: .copy, destination: "Copy"))
        let plan = try LibraryItemPlan(library: library, source: "Field", action: .trash)
        XCTAssertTrue(plan.paths.contains("Field/Private/Hidden.md"))
        XCTAssertTrue(plan.paths.contains("Field/.DS_Store"))
        XCTAssertThrowsError(try plan.commit(stateURL: state, trashDirectory: base.appendingPathComponent("Missing")))
        XCTAssertTrue(FileManager.default.fileExists(atPath: hidden.path))
        let receipt = try XCTUnwrap(plan.commit(stateURL: state, trashDirectory: trash))
        let occupied = root.appendingPathComponent("Field")
        try Data().write(to: occupied)
        XCTAssertThrowsError(try receipt.restore(stateURL: state))
        try FileManager.default.removeItem(at: occupied)
        try receipt.restore(stateURL: state)
        XCTAssertTrue(FileManager.default.fileExists(atPath: hidden.path))
    }

    func testRejectsTraversalLinksRootReplacementAndLateCollisions() throws {
        let record = library
        for target in ["../Other", "Field/Day/More", ".hidden", "Private", "/Other", "Archive", "A//B"] {
            XCTAssertThrowsError(try LibraryItemPlan(library: record, source: "Field", action: .move, destination: target), target)
        }
        let plan = try LibraryItemPlan(library: record, source: "Field", action: .move, destination: "New")
        let new = root.appendingPathComponent("New")
        try Data().write(to: new)
        XCTAssertThrowsError(try plan.execute(stateURL: state))
        XCTAssertEqual(try Data(contentsOf: new), Data())
        try FileManager.default.removeItem(at: new)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Field/escape"), withDestinationURL: trash)
        XCTAssertThrowsError(try plan.execute(stateURL: state))
        XCTAssertThrowsError(try LibraryItemPlan(library: record, source: "Field", action: .trash))
        try FileManager.default.moveItem(at: root, to: base.appendingPathComponent("Old"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Field"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try LibraryItemPlan(library: record, source: "Field", action: .trash))
    }

    func testDescendantCheckRespectsPinnedVolumeCaseSensitivity() throws {
        XCTAssertFalse(LibraryItemPlan.isDescendant("a/A", of: "A", caseSensitive: true))
        XCTAssertTrue(LibraryItemPlan.isDescendant("a/A", of: "A", caseSensitive: false))
        for sensitive in [true, false] {
            XCTAssertTrue(LibraryItemPlan.isDescendant("Cafe\u{0301}/\u{0301}Photos", of: "Café", caseSensitive: sensitive))
            XCTAssertTrue(LibraryItemPlan.isDescendant("A/Child/A", of: "A", caseSensitive: sensitive))
            XCTAssertFalse(LibraryItemPlan.isDescendant("Archive/A", of: "A", caseSensitive: sensitive))
        }
        for action in [LibraryItemPlan.Action.copy, .move] {
            for path in ["Field/\u{0301}Photos", "Archive//\u{0301}Photos", "./\u{0301}Photos", "Archive/../\u{0301}Photos", "/\u{0301}Photos"] {
                XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Field", action: action, destination: path)) { error in
                    guard case ItemOperationError.invalid = error else { return XCTFail("Expected invalid path, got \(error)") }
                }
            }
            XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Field", action: action, destination: "Field/Day/Field"))
            XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Field", action: action, destination: "field/Day/Field"))
        }
    }

    func testCombiningMarkCannotBypassFolderExclusions() throws {
        let name = "\u{0301}Photos"
        try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: false)
        for (directory, pattern) in [("Private", "Private"), ("Archive/Private", "Archive/Private"), ("Archive/Private", "Archive/Private/**")] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(directory), withIntermediateDirectories: true)
            var record = library
            record.exclusions = [pattern]
            let destination = directory + "/" + name
            for action in [LibraryItemPlan.Action.copy, .move] {
                XCTAssertThrowsError(try LibraryItemPlan(library: record, source: name, action: action, destination: destination)) { error in
                    guard case ItemOperationError.unsafeItem(let detail) = error, detail.reason == .excludedPath else {
                        return XCTFail("Expected excluded destination, got \(error)")
                    }
                }
            }
            XCTAssertThrowsError(try PinnedFileAccess.validateDocumentPath(destination + ".md", exclusions: [pattern]))
        }
        XCTAssertThrowsError(try PinnedFileAccess.validateDocumentPath("Archive/../" + name + ".md", exclusions: []))
    }

    func testCopyPreservesLeadingCombiningMarkInChildName() throws {
        let name = "\u{0301}Photos"
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Field/" + name), withIntermediateDirectories: false)
        let plan = try LibraryItemPlan(library: library, source: "Field", action: .copy, destination: "Archive/Field")
        XCTAssertEqual(plan.mapping["Field/" + name], "Archive/Field/" + name)
        _ = try plan.execute(stateURL: state)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Archive/Field/" + name).path))
    }

    func testLargeTreeAndCaseOnlyRename() throws {
        for n in 0..<320 {
            try Data().write(to: root.appendingPathComponent("Field/Day/Item-\(n).md"))
        }
        let copy = try LibraryItemPlan(library: library, source: "Field", action: .copy, destination: "Duplicate")
        _ = try copy.execute(stateURL: state)
        let rename = try LibraryItemPlan(library: library, source: "Field/Day/A.md", action: .move, destination: "Field/Day/a.md")
        _ = try rename.execute(stateURL: state)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Field/Day").path)
        XCTAssertTrue(names.contains("a.md"))
        XCTAssertFalse(names.contains("A.md"))
        let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Duplicate/Day").path)
        XCTAssertEqual(files.count, 322)
    }

    func testTreeLockExcludesDocumentWrites() throws {
        let identity = try XCTUnwrap(library.rootIdentity?.filesystemIdentity)
        let writer = try LibraryMutationLock.acquire(root: identity, stateURL: state, exclusive: false, timeout: 0)
        defer { close(writer) }
        XCTAssertThrowsError(try LibraryMutationLock.acquire(root: identity, stateURL: state, exclusive: true, timeout: 0))
    }

    func testVolumeUUIDSurvivesDeviceNumberChange() async throws {
        var record = library
        let actual = try XCTUnwrap(record.rootIdentity)
        let uuid = try XCTUnwrap(actual.volumeUUID)
        record.rootIdentity = LibraryRootIdentity(systemNumber: actual.systemNumber + 1, fileNumber: actual.fileNumber, volumeUUID: uuid)
        let plan = try LibraryItemPlan(library: record, source: "Field", action: .move, destination: "Trip")
        // The app reviews a move against a fresh scan, which records the device number in use now.
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: record).get()
        XCTAssertEqual(snapshot.scannedRootIdentity, actual.filesystemIdentity)
        XCTAssertNotEqual(snapshot.scannedRootIdentity, record.rootIdentity?.filesystemIdentity)
        XCTAssertTrue(plan.matchesSnapshot(snapshot))
        _ = try plan.execute(stateURL: state)
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("Trip/Day/A.md")), Data("same".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("Field").path))
    }

    func testFolderOnlyMoveAndCopy() async throws {
        let folder = root.appendingPathComponent("Empty/Nested")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let record = library
        let copy = try LibraryItemPlan(library: record, source: "Empty", action: .copy, destination: "Spare")
        _ = try copy.execute(stateURL: state)
        let move = try LibraryItemPlan(library: record, source: "Empty", action: .move, destination: "Archive/Empty")
        _ = try move.execute(stateURL: state)
        let snapshot = try await LibrarySnapshotScanner().scanSnapshot(for: record).get()
        XCTAssertTrue(snapshot.folders.contains("Spare/Nested"))
        XCTAssertTrue(snapshot.folders.contains("Archive/Empty/Nested"))
        XCTAssertFalse(snapshot.folders.contains("Empty"))
    }

    func testLockedFileAndReadOnlyFolderFailBeforeStaging() throws {
        let note = root.appendingPathComponent("Field/Day/A.md")
        let directory = note.deletingLastPathComponent()
        XCTAssertEqual(chflags(note.path, UInt32(UF_IMMUTABLE)), 0)
        defer { chflags(note.path, 0) }
        XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Field/Day/A.md", action: .copy, destination: "Copy.md"))
        XCTAssertEqual(chflags(note.path, 0), 0)
        XCTAssertEqual(chmod(directory.path, 0o555), 0)
        defer { chmod(directory.path, 0o755) }
        XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Field/Day", action: .copy, destination: "Copy"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["Archive", "Field"])
    }

    func testInterruptedCopyReportsRemainingAndCleanedUpStagingFolders() throws {
        struct SimulatedStop: LocalizedError {
            var errorDescription: String? { "Disk write interrupted" }
        }
        let cleanedPlan = try LibraryItemPlan(library: library, source: "Field", action: .copy, destination: "Archive/Field")
        XCTAssertThrowsError(try cleanedPlan.commit(stateURL: state, trashDirectory: nil, beforeCopyStep: { _ in
            throw SimulatedStop()
        })) { error in
            guard case ItemOperationError.partial(let detail) = error else {
                return XCTFail("Expected partial copy detail, got \(error)")
            }
            XCTAssertEqual(detail.destinationFolder, "Archive")
            XCTAssertFalse(detail.stagingMayRemain)
            XCTAssertNil(detail.verifiedStagingURL)
            XCTAssertEqual(detail.underlyingDescription, "Disk write interrupted")
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent(detail.stagingRelativePath).path))
        }

        let remainingPlan = try LibraryItemPlan(library: library, source: "Field", action: .copy, destination: "Archive/Field")
        XCTAssertThrowsError(try remainingPlan.commit(stateURL: state, trashDirectory: nil, afterCopyFile: { _ in
            throw SimulatedStop()
        })) { error in
            guard case ItemOperationError.partial(let detail) = error else {
                return XCTFail("Expected partial copy detail, got \(error)")
            }
            XCTAssertEqual(detail.destinationFolder, "Archive")
            XCTAssertTrue(detail.stagingMayRemain)
            let expected = root.appendingPathComponent(detail.stagingRelativePath)
            guard let url = detail.verifiedStagingURL else { return XCTFail("Expected the original staging folder") }
            XCTAssertEqual(url.lastPathComponent, expected.lastPathComponent)
            XCTAssertEqual(LibraryRootIdentity.capture(at: url), LibraryRootIdentity.capture(at: expected))
            XCTAssertEqual(detail.underlyingDescription, "Disk write interrupted")
            XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent(detail.stagingRelativePath).path))
        }
    }

    func testMarkdownLinkAllowedWhileSymbolicLinkTriggersUnsafeDetail() throws {
        try Data("See [Other](B.md) for notes.".utf8).write(to: root.appendingPathComponent("Field/Day/A.md"))
        let cleanCopy = try LibraryItemPlan(library: library, source: "Field", action: .copy, destination: "Archive/Clean")
        _ = try cleanCopy.execute(stateURL: state)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("Archive/Clean/Day/A.md").path))

        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("Field/Shortcut.md"),
            withDestinationURL: root.appendingPathComponent("Field/Day/A.md")
        )
        XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Field", action: .copy, destination: "Archive/WithLink")) { error in
            guard case ItemOperationError.unsafeItem(let detail) = error else {
                return XCTFail("Expected unsafe detail, got \(error)")
            }
            XCTAssertEqual(detail.sourcePath, "Field")
            XCTAssertEqual(detail.offendingPath, "Field/Shortcut.md")
            XCTAssertTrue(detail.isSourceFolder)
            XCTAssertEqual(detail.reason, .symbolicLink)
        }

        XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Field/Shortcut.md", action: .copy, destination: "Archive/Shortcut.md")) { error in
            guard case ItemOperationError.unsafeItem(let detail) = error else {
                return XCTFail("Expected unsafe detail for single symlink, got \(error)")
            }
            XCTAssertEqual(detail.sourcePath, "Field/Shortcut.md")
            XCTAssertFalse(detail.isSourceFolder)
            XCTAssertEqual(detail.reason, .symbolicLink)
        }
    }

    func testInvalidPathReasonsAreSpecific() throws {
        XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Field", action: .move, destination: "Field/Day/Sub")) { error in
            guard case ItemOperationError.invalid(.insideSelf("Field")) = error else {
                return XCTFail("Expected insideSelf, got \(error)")
            }
        }
        XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Field/Day/A.md", action: .move, destination: "Field/Day/.Hidden.md")) { error in
            guard case ItemOperationError.invalid(.leadingDot) = error else {
                return XCTFail("Expected leadingDot, got \(error)")
            }
        }
        let longName = String(repeating: "a", count: 260) + ".md"
        XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Field/Day/A.md", action: .move, destination: "Field/Day/\(longName)")) { error in
            guard case ItemOperationError.invalid(.nameTooLong) = error else {
                return XCTFail("Expected nameTooLong, got \(error)")
            }
        }
        XCTAssertThrowsError(try LibraryItemPlan(library: library, source: "Field/Day/A.md", action: .move, destination: "Field/Day/A.txt")) { error in
            guard case ItemOperationError.invalid(.extensionChanged("md")) = error else {
                return XCTFail("Expected extensionChanged, got \(error)")
            }
        }
    }
}
