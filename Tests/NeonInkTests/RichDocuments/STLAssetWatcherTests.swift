import Darwin
import Foundation
@testable import NeonInkCore
import XCTest

final class STLAssetWatcherTests: XCTestCase {
    private actor ChangeRecorder {
        private var count = 0
        private var waiters: [CheckedContinuation<Int, Never>] = []

        nonisolated func record() {
            Task { await self.increment() }
        }

        private func increment() {
            count += 1
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.resume(returning: count)
            }
        }

        func currentCount() -> Int {
            count
        }

        func waitForCount(atLeast target: Int, timeout: Duration = .seconds(2)) async -> Bool {
            if count >= target { return true }
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: timeout)
            while count < target {
                let remaining = clock.now.duration(to: deadline)
                guard remaining > .zero else { return false }
                let timeoutTask = Task {
                    try? await Task.sleep(for: remaining)
                    guard !Task.isCancelled else { return }
                    self.wakeWaiters()
                }
                let next = await withCheckedContinuation { continuation in
                    if count >= target {
                        continuation.resume(returning: count)
                    } else {
                        waiters.append(continuation)
                    }
                }
                timeoutTask.cancel()
                if next >= target { return true }
            }
            return count >= target
        }

        private func wakeWaiters() {
            let pending = waiters
            waiters.removeAll()
            for waiter in pending {
                waiter.resume(returning: count)
            }
        }
    }

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeonInkSTLWatcherTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func asciiSTL(scale: Int) -> Data {
        Data("""
        solid part
          facet normal 0 0 1
            outer loop
              vertex 0 0 0
              vertex \(scale) 0 0
              vertex 0 \(scale) 0
            endloop
          endfacet
        endsolid part
        """.utf8)
    }

    private func writeAtomic(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func overwriteInPlace(_ data: Data, at url: URL) throws {
        let fd = Darwin.open(url.path, O_WRONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { _ = Darwin.close(fd) }
        let written = data.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return Darwin.pwrite(fd, base, raw.count, 0)
        }
        XCTAssertEqual(written, data.count)
    }

    private func makeLibrary(at dir: URL, exclusions: [String] = LibraryRecord.defaultExclusions) throws -> LibraryRecord {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return LibraryRecord(
            displayName: "CAD",
            rootPath: dir.path,
            exclusions: exclusions,
            rootIdentity: LibraryRootIdentity.capture(at: dir)
        )
    }

    func testFallbackHashRejectsBytesBeyondBudget() throws {
        let directory = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("model.stl")
        let bytes = asciiSTL(scale: 2)
        try writeAtomic(bytes, to: url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        XCTAssertThrowsError(try DocumentRevisionHasher.sha256Hex(fileDescriptor: handle.fileDescriptor, maxBytes: bytes.count - 1)) {
            XCTAssertEqual(($0 as? POSIXError)?.code, .EFBIG)
        }
        try handle.seek(toOffset: 0)
        XCTAssertEqual(try DocumentRevisionHasher.sha256Hex(fileDescriptor: handle.fileDescriptor, maxBytes: bytes.count),
                       DocumentRevisionHasher.sha256Hex(data: bytes))
    }

    func testLoadedSTLMeshEquatablePreservesPublicSemantics() async throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let stlURL = tempRoot.appendingPathComponent("part.stl")
        try writeAtomic(asciiSTL(scale: 1), to: stlURL)

        let loaded = try await STLMeshLoader.load(standaloneURL: stlURL)
        let manual = LoadedSTLMesh(
            mesh: loaded.mesh,
            fileURL: loaded.fileURL,
            canonicalRelativePath: loaded.canonicalRelativePath,
            fileSizeBytes: loaded.fileSizeBytes,
            contentRevision: loaded.contentRevision
        )
        XCTAssertEqual(loaded, manual)
    }

    func testPreArmReconciliationCatchesSameSizeInPlaceAtomicInvalidRevisionAndIgnoresTouch() async throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let stlURL = tempRoot.appendingPathComponent("part.stl")
        let v1 = asciiSTL(scale: 1)
        let v2 = asciiSTL(scale: 2)
        let v3 = asciiSTL(scale: 3)
        XCTAssertEqual(v1.count, v2.count)
        XCTAssertEqual(v1.count, v3.count)

        try writeAtomic(v1, to: stlURL)
        let loaded1 = try await STLMeshLoader.load(standaloneURL: stlURL)
        let watcher = STLAssetWatcher()

        // Unchanged file arms cleanly via load-time stamp.
        let armUnchanged = await watcher.arm(target: .standalone(canonicalURL: loaded1.fileURL), loaded: loaded1, onChange: {})
        XCTAssertEqual(armUnchanged, .watching)

        // Metadata-only mtime touch does not trigger a reload.
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: stlURL.path)
        let armAfterTouch = await watcher.arm(target: .standalone(canonicalURL: loaded1.fileURL), loaded: loaded1, onChange: {})
        XCTAssertEqual(armAfterTouch, .watching)

        // Same-size in-place edit between load and arm must return .needsReload.
        try overwriteInPlace(v2, at: stlURL)
        let armAfterInPlace = await watcher.arm(target: .standalone(canonicalURL: loaded1.fileURL), loaded: loaded1, onChange: {})
        XCTAssertEqual(armAfterInPlace, .needsReload)

        // Fallback path (public init without internal stamp) verifies size and content revision.
        let loaded2 = try await STLMeshLoader.load(standaloneURL: stlURL)
        let manualV2 = LoadedSTLMesh(
            mesh: loaded2.mesh,
            fileURL: loaded2.fileURL,
            canonicalRelativePath: nil,
            fileSizeBytes: loaded2.fileSizeBytes,
            contentRevision: loaded2.contentRevision
        )
        let armManualMatch = await watcher.arm(target: .standalone(canonicalURL: loaded2.fileURL), loaded: manualV2, onChange: {})
        XCTAssertEqual(armManualMatch, .watching)

        let manualWrongSize = LoadedSTLMesh(
            mesh: loaded2.mesh,
            fileURL: loaded2.fileURL,
            canonicalRelativePath: nil,
            fileSizeBytes: loaded2.fileSizeBytes + 1,
            contentRevision: loaded2.contentRevision
        )
        let armManualWrongSize = await watcher.arm(target: .standalone(canonicalURL: loaded2.fileURL), loaded: manualWrongSize, onChange: {})
        XCTAssertEqual(armManualWrongSize, .needsReload)

        let manualInvalidRevision = LoadedSTLMesh(
            mesh: loaded2.mesh,
            fileURL: loaded2.fileURL,
            canonicalRelativePath: nil,
            fileSizeBytes: loaded2.fileSizeBytes,
            contentRevision: "not-a-sha256"
        )
        let armExistingInvalid = await watcher.arm(target: .standalone(canonicalURL: loaded2.fileURL), loaded: manualInvalidRevision, onChange: {})
        XCTAssertEqual(armExistingInvalid, .unarmed)

        try overwriteInPlace(v3, at: stlURL)
        let armManualInPlace = await watcher.arm(target: .standalone(canonicalURL: loaded2.fileURL), loaded: manualV2, onChange: {})
        XCTAssertEqual(armManualInPlace, .needsReload)

        // Same-size atomic replacement between load and arm must return .needsReload.
        let loaded3 = try await STLMeshLoader.load(standaloneURL: stlURL)
        try writeAtomic(v1, to: stlURL)
        let armAfterAtomic = await watcher.arm(target: .standalone(canonicalURL: loaded3.fileURL), loaded: loaded3, onChange: {})
        XCTAssertEqual(armAfterAtomic, .needsReload)

        await watcher.stop()
    }

    func testStandaloneLiveWatchingHandlesInPlaceAtomicTouchSiblingsAndStopCancellation() async throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let stlURL = tempRoot.appendingPathComponent("bracket.stl")
        let siblingURL = tempRoot.appendingPathComponent("sibling.stl")
        let v1 = asciiSTL(scale: 1)
        let v2 = asciiSTL(scale: 2)
        let v3 = asciiSTL(scale: 3)
        XCTAssertEqual(v1.count, v2.count)

        try writeAtomic(v1, to: stlURL)
        let loaded1 = try await STLMeshLoader.load(standaloneURL: stlURL)
        let watcher = STLAssetWatcher()
        let recorder = ChangeRecorder()

        let outcome1 = await watcher.arm(target: .standalone(canonicalURL: loaded1.fileURL), loaded: loaded1) {
            recorder.record()
        }
        XCTAssertEqual(outcome1, .watching)

        // Sibling churn and metadata-only touch must not trigger reload.
        try writeAtomic(v1, to: siblingURL)
        try writeAtomic(v2, to: siblingURL)
        try FileManager.default.removeItem(at: siblingURL)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: stlURL.path)
        try await Task.sleep(for: .milliseconds(150))
        let countAfterNoise = await recorder.currentCount()
        XCTAssertEqual(countAfterNoise, 0)

        // Same-size in-place edit fires onChange.
        try overwriteInPlace(v2, at: stlURL)
        let sawInPlace = await recorder.waitForCount(atLeast: 1)
        XCTAssertTrue(sawInPlace)

        // Re-arm on v2, then atomic replace triggers onChange.
        let loaded2 = try await STLMeshLoader.load(standaloneURL: stlURL)
        let countBeforeAtomic = await recorder.currentCount()
        let outcome2 = await watcher.arm(target: .standalone(canonicalURL: loaded2.fileURL), loaded: loaded2) {
            recorder.record()
        }
        XCTAssertEqual(outcome2, .watching)

        try writeAtomic(v3, to: stlURL)
        let sawAtomic = await recorder.waitForCount(atLeast: countBeforeAtomic + 1)
        XCTAssertTrue(sawAtomic)

        // Stopping immediately after an edit cancels pending debounce and suppresses further callbacks.
        let loaded3 = try await STLMeshLoader.load(standaloneURL: stlURL)
        let countBeforeStop = await recorder.currentCount()
        let outcome3 = await watcher.arm(target: .standalone(canonicalURL: loaded3.fileURL), loaded: loaded3) {
            recorder.record()
        }
        XCTAssertEqual(outcome3, .watching)
        try writeAtomic(v1, to: stlURL)
        await watcher.stop()
        try writeAtomic(v2, to: stlURL)
        try await Task.sleep(for: .milliseconds(150))
        let finalCount = await recorder.currentCount()
        XCTAssertEqual(finalCount, countBeforeStop)
    }

    func testLibraryWatchingSiblingsAtomicParentSwapAndSecurityGuards() async throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let libDir = tempRoot.appendingPathComponent("Library", isDirectory: true)
        let library = try makeLibrary(at: libDir, exclusions: ["build"])
        let modelsDir = libDir.appendingPathComponent("models", isDirectory: true)
        let nestedURL = modelsDir.appendingPathComponent("gear.stl")
        let rootURL = libDir.appendingPathComponent("root.stl")
        let siblingURL = modelsDir.appendingPathComponent("notes.md")
        let excludedURL = libDir.appendingPathComponent("build/skip.stl")
        let packageURL = libDir.appendingPathComponent("Pack.bundle/part.stl")

        try writeAtomic(asciiSTL(scale: 1), to: nestedURL)
        try writeAtomic(asciiSTL(scale: 1), to: rootURL)
        try writeAtomic(asciiSTL(scale: 1), to: excludedURL)
        try writeAtomic(asciiSTL(scale: 1), to: packageURL)

        let loadedNested = try await STLMeshLoader.load(relativePath: "models/gear.stl", in: library)
        let watcher = STLAssetWatcher()
        let recorder = ChangeRecorder()

        // Excluded path and package ancestor refuse to watch.
        let excludedOutcome = await watcher.arm(target: .library(library: library, relativePath: "build/skip.stl"), loaded: loadedNested, onChange: {})
        XCTAssertEqual(excludedOutcome, .needsReload)
        let packageOutcome = await watcher.arm(target: .library(library: library, relativePath: "Pack.bundle/part.stl"), loaded: loadedNested, onChange: {})
        XCTAssertEqual(packageOutcome, .needsReload)

        // Valid nested library STL watches cleanly, ignores siblings, and catches atomic updates.
        let armedNested = await watcher.arm(target: .library(library: library, relativePath: "models/gear.stl"), loaded: loadedNested) {
            recorder.record()
        }
        XCTAssertEqual(armedNested, .watching)

        try writeAtomic(Data("sibling note".utf8), to: siblingURL)
        try await Task.sleep(for: .milliseconds(150))
        let countAfterSibling = await recorder.currentCount()
        XCTAssertEqual(countAfterSibling, 0)

        try writeAtomic(asciiSTL(scale: 2), to: nestedURL)
        let sawNestedUpdate = await recorder.waitForCount(atLeast: 1)
        XCTAssertTrue(sawNestedUpdate)

        // Swapping the parent directory even with a hardlink to the same file inode fires onChange.
        let loadedNested2 = try await STLMeshLoader.load(relativePath: "models/gear.stl", in: library)
        let countBeforeParentSwap = await recorder.currentCount()
        let armedForParentSwap = await watcher.arm(target: .library(library: library, relativePath: "models/gear.stl"), loaded: loadedNested2) {
            recorder.record()
        }
        XCTAssertEqual(armedForParentSwap, .watching)

        let oldModelsDir = libDir.appendingPathComponent("models-old", isDirectory: true)
        try FileManager.default.moveItem(at: modelsDir, to: oldModelsDir)
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        let linkResult = Darwin.link(oldModelsDir.appendingPathComponent("gear.stl").path, nestedURL.path)
        XCTAssertEqual(linkResult, 0)
        let sawParentSwap = await recorder.waitForCount(atLeast: countBeforeParentSwap + 1)
        XCTAssertTrue(sawParentSwap)

        // Root-level library STL also watches cleanly.
        let loadedRoot = try await STLMeshLoader.load(relativePath: "root.stl", in: library)
        let countBeforeRoot = await recorder.currentCount()
        let armedRoot = await watcher.arm(target: .library(library: library, relativePath: "root.stl"), loaded: loadedRoot) {
            recorder.record()
        }
        XCTAssertEqual(armedRoot, .watching)
        try writeAtomic(asciiSTL(scale: 3), to: rootURL)
        let sawRootUpdate = await recorder.waitForCount(atLeast: countBeforeRoot + 1)
        XCTAssertTrue(sawRootUpdate)

        // Swapped library root identity is rejected on arm.
        let movedAway = tempRoot.appendingPathComponent("LibraryOld", isDirectory: true)
        let replacement = tempRoot.appendingPathComponent("LibraryNew", isDirectory: true)
        try writeAtomic(asciiSTL(scale: 1), to: replacement.appendingPathComponent("root.stl"))
        try FileManager.default.moveItem(at: libDir, to: movedAway)
        try FileManager.default.moveItem(at: replacement, to: libDir)
        let swappedOutcome = await watcher.arm(target: .library(library: library, relativePath: "root.stl"), loaded: loadedRoot, onChange: {})
        XCTAssertEqual(swappedOutcome, .needsReload)

        await watcher.stop()
    }

    func testSubsequentSymlinkDeletionCancellationAndUnboundedHashGuard() async throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let stlURL = tempRoot.appendingPathComponent("hook.stl")
        let outsideURL = tempRoot.appendingPathComponent("outside.stl")
        try writeAtomic(asciiSTL(scale: 1), to: stlURL)
        try writeAtomic(asciiSTL(scale: 1), to: outsideURL)

        let loaded = try await STLMeshLoader.load(standaloneURL: stlURL)
        let watcher = STLAssetWatcher()
        let recorder = ChangeRecorder()

        // Replacing watched file with a symlink triggers onChange conservatively.
        let armedForSymlink = await watcher.arm(target: .standalone(canonicalURL: loaded.fileURL), loaded: loaded) {
            recorder.record()
        }
        XCTAssertEqual(armedForSymlink, .watching)
        try FileManager.default.removeItem(at: stlURL)
        try FileManager.default.createSymbolicLink(at: stlURL, withDestinationURL: outsideURL)
        let sawSymlink = await recorder.waitForCount(atLeast: 1)
        XCTAssertTrue(sawSymlink)

        // Arming directly against a symlink refuses to watch.
        let armSymlink = await watcher.arm(target: .standalone(canonicalURL: loaded.fileURL), loaded: loaded, onChange: {})
        XCTAssertEqual(armSymlink, .needsReload)

        // Deleting a watched file triggers onChange conservatively and missing target refuses to watch.
        try FileManager.default.removeItem(at: stlURL)
        try writeAtomic(asciiSTL(scale: 1), to: stlURL)
        let loadedAgain = try await STLMeshLoader.load(standaloneURL: stlURL)
        let countBeforeDelete = await recorder.currentCount()
        let armedForDelete = await watcher.arm(target: .standalone(canonicalURL: loadedAgain.fileURL), loaded: loadedAgain) {
            recorder.record()
        }
        XCTAssertEqual(armedForDelete, .watching)
        try FileManager.default.removeItem(at: stlURL)
        let sawDelete = await recorder.waitForCount(atLeast: countBeforeDelete + 1)
        XCTAssertTrue(sawDelete)

        let armMissingValid = await watcher.arm(target: .standalone(canonicalURL: loadedAgain.fileURL), loaded: loadedAgain, onChange: {})
        XCTAssertEqual(armMissingValid, .needsReload)

        let syntheticInvalid = LoadedSTLMesh(
            mesh: loadedAgain.mesh,
            fileURL: loadedAgain.fileURL,
            canonicalRelativePath: nil,
            fileSizeBytes: 0,
            contentRevision: "not-a-sha256"
        )
        let armMissingInvalid = await watcher.arm(target: .standalone(canonicalURL: loadedAgain.fileURL), loaded: syntheticInvalid, onChange: {})
        XCTAssertEqual(armMissingInvalid, .unarmed)

        // Cancelled task returns .unarmed and stops any prior watch.
        try writeAtomic(asciiSTL(scale: 1), to: stlURL)
        let reloaded = try await STLMeshLoader.load(standaloneURL: stlURL)
        let countBeforeCancelledArm = await recorder.currentCount()
        let armedBeforeCancel = await watcher.arm(target: .standalone(canonicalURL: reloaded.fileURL), loaded: reloaded) {
            recorder.record()
        }
        XCTAssertEqual(armedBeforeCancel, .watching)

        let cancelledOutcome = await Task { () -> STLAssetWatcher.ArmOutcome in
            withUnsafeCurrentTask { $0?.cancel() }
            return await watcher.arm(target: .standalone(canonicalURL: reloaded.fileURL), loaded: reloaded) {
                recorder.record()
            }
        }.value
        XCTAssertEqual(cancelledOutcome, .unarmed)
        try writeAtomic(asciiSTL(scale: 2), to: stlURL)
        try await Task.sleep(for: .milliseconds(150))
        let countAfterCancelledArm = await recorder.currentCount()
        XCTAssertEqual(countAfterCancelledArm, countBeforeCancelledArm)

        // Unbounded content hashing guard: file above default 64 MiB limit without load stamp stays unarmed,
        // while a small loaded file that grew above 64 MiB still reports .needsReload.
        let largeURL = tempRoot.appendingPathComponent("oversized.stl")
        let oversizedBytes = Int64(STLMeshLimits.defaultMaxFileBytes) + 4096
        let fd = Darwin.open(largeURL.path, O_CREAT | O_RDWR | O_TRUNC, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(Darwin.ftruncate(fd, off_t(oversizedBytes)), 0)
        _ = Darwin.close(fd)

        let oversizedManual = LoadedSTLMesh(
            mesh: reloaded.mesh,
            fileURL: largeURL,
            canonicalRelativePath: nil,
            fileSizeBytes: oversizedBytes,
            contentRevision: reloaded.contentRevision
        )
        let oversizedOutcome = await watcher.arm(target: .standalone(canonicalURL: largeURL), loaded: oversizedManual, onChange: {})
        XCTAssertEqual(oversizedOutcome, .unarmed)

        let smallLoadedGrewLarge = LoadedSTLMesh(
            mesh: reloaded.mesh,
            fileURL: largeURL,
            canonicalRelativePath: nil,
            fileSizeBytes: reloaded.fileSizeBytes,
            contentRevision: reloaded.contentRevision
        )
        let grewLargeOutcome = await watcher.arm(target: .standalone(canonicalURL: largeURL), loaded: smallLoadedGrewLarge, onChange: {})
        XCTAssertEqual(grewLargeOutcome, .needsReload)

        await watcher.stop()
    }
}
