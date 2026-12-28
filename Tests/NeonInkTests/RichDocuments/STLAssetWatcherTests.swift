import Darwin
import Foundation
@testable import NeonInkCore
import Synchronization
import XCTest

final class STLAssetWatcherTests: XCTestCase {
    private static let testTimings = STLAssetWatcher.Timings(
        parentQuietPeriod: .milliseconds(15),
        fileWriteQuietPeriod: .milliseconds(35),
        settleDelay: .milliseconds(10)
    )
    private static let quietWait: Duration = .milliseconds(75)

    private actor ChangeRecorder {
        private var count = 0
        private var waiters: [CheckedContinuation<Int, Never>] = []

        nonisolated func record() {
            Task { await self.increment() }
        }

        private func increment() {
            count += 1
            wakeWaiters()
        }

        func currentCount() -> Int {
            count
        }

        func waitForCount(atLeast target: Int, timeout: Duration = .seconds(2)) async -> Bool {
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
        // Equality ignores the load stamp and nothing else.
        XCTAssertNotNil(loaded.fileStamp)
        XCTAssertNil(manual.fileStamp)
        XCTAssertEqual(loaded, manual)
        let edited = LoadedSTLMesh(
            mesh: loaded.mesh,
            fileURL: loaded.fileURL,
            canonicalRelativePath: loaded.canonicalRelativePath,
            fileSizeBytes: loaded.fileSizeBytes,
            contentRevision: sha256("edited")
        )
        XCTAssertNotEqual(loaded, edited)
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
        let watcher = STLAssetWatcher(timings: Self.testTimings)

        // Unchanged file arms cleanly via load-time stamp.
        let armUnchanged = await watcher.arm(target: .standalone(canonicalURL: loaded1.fileURL), loaded: loaded1, onChange: {})
        XCTAssertEqual(armUnchanged, .watching)

        // On case-insensitive volumes, standalone load normalizes fileURL to on-disk F_GETPATH casing.
        let dirFD = Darwin.open(tempRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        let isCaseSensitive = dirFD >= 0 && Darwin.fpathconf(dirFD, _PC_CASE_SENSITIVE) == 1
        if dirFD >= 0 { _ = Darwin.close(dirFD) }
        if !isCaseSensitive {
            let upperURL = tempRoot.appendingPathComponent("PART.STL")
            let loadedUpper = try await STLMeshLoader.load(standaloneURL: upperURL)
            XCTAssertEqual(loadedUpper.fileURL.lastPathComponent, "part.stl")
            let armUpper = await watcher.arm(target: .standalone(canonicalURL: loadedUpper.fileURL), loaded: loadedUpper, onChange: {})
            XCTAssertEqual(armUpper, .watching)
        }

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

    func testWatchSetupFailureReturnsUnarmedWhenUnchangedAndNeedsReloadWhenStale() async throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let restrictedDir = tempRoot.appendingPathComponent("exec-only", isDirectory: true)
        try FileManager.default.createDirectory(at: restrictedDir, withIntermediateDirectories: true)
        defer { _ = Darwin.chmod(restrictedDir.path, 0o700) }

        let stlURL = restrictedDir.appendingPathComponent("part.stl")
        let v1 = asciiSTL(scale: 1)
        let v2 = asciiSTL(scale: 2)
        XCTAssertEqual(v1.count, v2.count)
        try writeAtomic(v1, to: stlURL)

        // Execute-only parent allows opening the file by path, while O_EVTONLY on the parent fails with EACCES.
        XCTAssertEqual(Darwin.chmod(restrictedDir.path, 0o111), 0)

        let loaded = try await STLMeshLoader.load(standaloneURL: stlURL)
        let watcher = STLAssetWatcher(timings: Self.testTimings)

        let unchangedOutcome = await watcher.arm(target: .standalone(canonicalURL: loaded.fileURL), loaded: loaded, onChange: {})
        XCTAssertEqual(unchangedOutcome, .unarmed)

        // Same-size edit under the unwatched parent must still report .needsReload so stale data is never shown.
        try overwriteInPlace(v2, at: stlURL)
        let staleOutcome = await watcher.arm(target: .standalone(canonicalURL: loaded.fileURL), loaded: loaded, onChange: {})
        XCTAssertEqual(staleOutcome, .needsReload)

        await watcher.stop()
    }

    func testSiblingChurnDoesNotPostponeSettledFileWrite() async throws {
        let root = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("part.stl")
        try writeAtomic(asciiSTL(scale: 1), to: url)
        let loaded = try await STLMeshLoader.load(standaloneURL: url)
        let watcher = STLAssetWatcher()
        let recorder = ChangeRecorder()
        let outcome = await watcher.arm(target: .standalone(canonicalURL: loaded.fileURL), loaded: loaded) { recorder.record() }
        XCTAssertEqual(outcome, .watching)
        try overwriteInPlace(asciiSTL(scale: 2), at: url)
        // Keep creating siblings faster than either quiet period until delivery.
        for index in 0..<40 {
            try Data([1]).write(to: root.appendingPathComponent("sibling-\(index)"))
            if await recorder.waitForCount(atLeast: 1, timeout: .milliseconds(25)) { break }
        }
        let count = await recorder.currentCount()
        XCTAssertEqual(count, 1)
        await watcher.stop()
    }

    func testStandaloneLiveWatchingHandlesBaselineRefreshSlowWritesTruncateAndNoWriteGen() async throws {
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
        let watcher = STLAssetWatcher(timings: Self.testTimings)
        let recorder = ChangeRecorder()

        // Read the file as a reload would, at the moment of the callback.
        let delivered = Mutex<Data?>(nil)
        let outcome1 = await watcher.arm(target: .standalone(canonicalURL: loaded1.fileURL), loaded: loaded1) {
            let bytes = try? Data(contentsOf: stlURL)
            delivered.withLock { $0 = bytes }
            recorder.record()
        }
        XCTAssertEqual(outcome1, .watching)

        // Sibling churn and metadata-only touch must not trigger reload.
        try writeAtomic(v1, to: siblingURL)
        try writeAtomic(v2, to: siblingURL)
        try FileManager.default.removeItem(at: siblingURL)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: stlURL.path)
        try await Task.sleep(for: Self.quietWait)
        let countAfterNoise = await recorder.currentCount()
        XCTAssertEqual(countAfterNoise, 0)

        // Same-size in-place edit fires onChange once; exact count proves prior noise did not fire late.
        try overwriteInPlace(v2, at: stlURL)
        let sawInPlace = await recorder.waitForCount(atLeast: 1)
        XCTAssertTrue(sawInPlace)
        let countAfterInPlace = await recorder.currentCount()
        XCTAssertEqual(countAfterInPlace, 1)

        // Sibling saves after a callback without re-arming must stay silent (baseline refreshed).
        try writeAtomic(v1, to: siblingURL)
        try writeAtomic(v2, to: siblingURL)
        try await Task.sleep(for: Self.quietWait)
        let countAfterPostCallbackSibling = await recorder.currentCount()
        XCTAssertEqual(countAfterPostCallbackSibling, 1)

        // Slow truncate-and-write with a mid-write pause coalesces into a single settled callback on the full mesh.
        do {
            let slowFD = Darwin.open(stlURL.path, O_WRONLY | O_TRUNC)
            XCTAssertGreaterThanOrEqual(slowFD, 0)
            defer { _ = Darwin.close(slowFD) }
            let split = v3.count / 2
            v3.prefix(split).withUnsafeBytes { raw in
                XCTAssertEqual(Darwin.write(slowFD, raw.baseAddress, raw.count), split)
            }
            try await Task.sleep(for: .milliseconds(15))
            v3.suffix(v3.count - split).withUnsafeBytes { raw in
                XCTAssertEqual(Darwin.write(slowFD, raw.baseAddress, raw.count), v3.count - split)
            }
        }

        let sawSlowWrite = await recorder.waitForCount(atLeast: 2)
        XCTAssertTrue(sawSlowWrite)
        try await Task.sleep(for: Self.quietWait)
        let countAfterSlowWrite = await recorder.currentCount()
        XCTAssertEqual(countAfterSlowWrite, 2)
        XCTAssertEqual(delivered.withLock { $0 }, v3, "The callback must wait for the complete file")
        let loadedSlow = try await STLMeshLoader.load(standaloneURL: stlURL)
        XCTAssertEqual(loadedSlow.contentRevision, DocumentRevisionHasher.sha256Hex(data: v3))

        // Non-atomic truncate to 0 bytes (Data().write without .atomic emits only Darwin .attrib)
        // fires once, ignores siblings while truncated, and recovers on a later valid write.
        try Data().write(to: stlURL)
        let sawTruncate = await recorder.waitForCount(atLeast: 3)
        XCTAssertTrue(sawTruncate)
        try writeAtomic(v1, to: siblingURL)
        try await Task.sleep(for: Self.quietWait)
        let countWhileTruncated = await recorder.currentCount()
        XCTAssertEqual(countWhileTruncated, 3)

        try overwriteInPlace(v1, at: stlURL)
        let sawTruncateRecovery = await recorder.waitForCount(atLeast: 4)
        XCTAssertTrue(sawTruncateRecovery)
        let countAfterRecovery = await recorder.currentCount()
        XCTAssertEqual(countAfterRecovery, 4)

        // No-writeGen fallback path: a writable MAP_SHARED mmap forces ATTR_CMN_GEN_COUNT == 0 on APFS.
        do {
            let mapFD = Darwin.open(stlURL.path, O_RDWR)
            XCTAssertGreaterThanOrEqual(mapFD, 0)
            defer { _ = Darwin.close(mapFD) }
            let mapped = Darwin.mmap(nil, v1.count, PROT_READ | PROT_WRITE, MAP_SHARED, mapFD, 0)
            XCTAssertNotEqual(mapped, MAP_FAILED)
            defer { _ = Darwin.munmap(mapped, v1.count) }
            XCTAssertNil(PinnedFileAccess.dataWriteGenerationCount(forFD: mapFD))

            let loadedForMap = try await STLMeshLoader.load(standaloneURL: stlURL)
            let countBeforeMmap = await recorder.currentCount()
            let armedMmap = await watcher.arm(target: .standalone(canonicalURL: loadedForMap.fileURL), loaded: loadedForMap) {
                recorder.record()
            }
            XCTAssertEqual(armedMmap, .watching)

            // Without writeGen, sibling save + metadata-only mtime touch must not fire.
            try writeAtomic(v2, to: siblingURL)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(120)], ofItemAtPath: stlURL.path)
            try await Task.sleep(for: Self.quietWait)
            let countAfterMmapNoise = await recorder.currentCount()
            XCTAssertEqual(countAfterMmapNoise, countBeforeMmap)

            // Without writeGen, same-size in-place pwrite still fires and refreshes baseline against later siblings.
            try overwriteInPlace(v2, at: stlURL)
            let sawMmapWrite = await recorder.waitForCount(atLeast: countBeforeMmap + 1)
            XCTAssertTrue(sawMmapWrite)
            try writeAtomic(v3, to: siblingURL)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(180)], ofItemAtPath: stlURL.path)
            try await Task.sleep(for: Self.quietWait)
            let countAfterMmapPostSibling = await recorder.currentCount()
            XCTAssertEqual(countAfterMmapPostSibling, countBeforeMmap + 1)
        }
        await watcher.stop()
    }

    func testStopCancelsAPendingEvaluationWithoutACallback() async throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let stlURL = tempRoot.appendingPathComponent("bracket.stl")
        try writeAtomic(asciiSTL(scale: 1), to: stlURL)
        let loaded = try await STLMeshLoader.load(standaloneURL: stlURL)

        // Quiet periods this long hold the evaluation until the watcher stops.
        let watcher = STLAssetWatcher(timings: .init(
            parentQuietPeriod: .seconds(3600), fileWriteQuietPeriod: .seconds(3600), settleDelay: .seconds(3600)
        ))
        let callbacks = Mutex(0)
        let outcome = await watcher.arm(target: .standalone(canonicalURL: loaded.fileURL), loaded: loaded) {
            callbacks.withLock { $0 += 1 }
        }
        XCTAssertEqual(outcome, .watching)

        try overwriteInPlace(asciiSTL(scale: 2), at: stlURL)
        let deadline = ContinuousClock.now + .seconds(10)
        while await watcher.debounceTask == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(1))
        }
        let stopped = await Self.stopTakingPendingEvaluation(watcher)
        let pending = try XCTUnwrap(stopped, "The edit never scheduled an evaluation")

        let finished = expectation(description: "The pending evaluation finished")
        let waiter = Task {
            await pending.value
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 10)
        // Let the waiter finish even if stopping left the evaluation asleep.
        pending.cancel()
        await waiter.value
        XCTAssertEqual(callbacks.withLock { $0 }, 0)

        try writeAtomic(asciiSTL(scale: 3), to: stlURL)
        try await Task.sleep(for: Self.quietWait)
        let rescheduled = await watcher.debounceTask
        XCTAssertNil(rescheduled, "A stopped watcher must ignore later edits")
        XCTAssertEqual(callbacks.withLock { $0 }, 0)
    }

    /// Reads the pending work and stops in one actor turn, so no event can replace it in between.
    private static func stopTakingPendingEvaluation(_ watcher: isolated STLAssetWatcher) -> Task<Void, Never>? {
        let pending = watcher.debounceTask
        watcher.stop()
        return pending
    }

    func testStandaloneRecoversAfterEmptyParentReplacementUsingVolumeCaseRules() async throws {
        let root = try makeTempDirectory()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let models = root.appendingPathComponent("Models", isDirectory: true)
        let lowercase = root.appendingPathComponent("models", isDirectory: true)
        let original = models.appendingPathComponent("gear.stl")
        try writeAtomic(asciiSTL(scale: 1), to: original)
        let loaded = try await STLMeshLoader.load(standaloneURL: original)
        let replacement = fm.fileExists(atPath: lowercase.path) ? lowercase : models
        let watcher = STLAssetWatcher(timings: Self.testTimings)
        let recorder = ChangeRecorder()
        let outcome = await watcher.arm(target: .standalone(canonicalURL: loaded.fileURL), loaded: loaded) { recorder.record() }
        XCTAssertEqual(outcome, .watching)
        try fm.moveItem(at: models, to: root.appendingPathComponent("Models-old"))
        try fm.createDirectory(at: replacement, withIntermediateDirectories: false)
        let unavailable = await recorder.waitForCount(atLeast: 1)
        XCTAssertTrue(unavailable)
        try writeAtomic(asciiSTL(scale: 2), to: replacement.appendingPathComponent("gear.stl"))
        let recovered = await recorder.waitForCount(atLeast: 2)
        await watcher.stop()
        XCTAssertTrue(recovered)
        let updated = try await STLMeshLoader.load(standaloneURL: loaded.fileURL)
        XCTAssertNotEqual(updated.contentRevision, loaded.contentRevision)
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
        let watcher = STLAssetWatcher(timings: Self.testTimings)
        let recorder = ChangeRecorder()

        // Excluded path and package ancestor refuse to watch. Every file holds these bytes and an unstamped
        // mesh is compared by content, so only the location can refuse them.
        func unstamped(_ path: String) -> LoadedSTLMesh {
            LoadedSTLMesh(
                mesh: loadedNested.mesh,
                fileURL: libDir.appendingPathComponent(path),
                canonicalRelativePath: path,
                fileSizeBytes: loadedNested.fileSizeBytes,
                contentRevision: loadedNested.contentRevision
            )
        }
        let allowedOutcome = await watcher.arm(target: .library(library: library, relativePath: "root.stl"), loaded: unstamped("root.stl"), onChange: {})
        XCTAssertEqual(allowedOutcome, .watching)
        for path in ["build/skip.stl", "Pack.bundle/part.stl"] {
            let outcome = await watcher.arm(target: .library(library: library, relativePath: path), loaded: unstamped(path), onChange: {})
            XCTAssertEqual(outcome, .needsReload, path)
        }

        // Valid nested library STL watches cleanly, ignores siblings, and catches atomic updates.
        let armedNested = await watcher.arm(target: .library(library: library, relativePath: "models/gear.stl"), loaded: loadedNested) {
            recorder.record()
        }
        XCTAssertEqual(armedNested, .watching)

        try writeAtomic(Data("sibling note".utf8), to: siblingURL)
        try await Task.sleep(for: Self.quietWait)
        let countAfterSibling = await recorder.currentCount()
        XCTAssertEqual(countAfterSibling, 0)

        try writeAtomic(asciiSTL(scale: 2), to: nestedURL)
        let sawNestedUpdate = await recorder.waitForCount(atLeast: 1)
        XCTAssertTrue(sawNestedUpdate)
        let countAfterNestedUpdate = await recorder.currentCount()
        XCTAssertEqual(countAfterNestedUpdate, 1)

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

        // The parent arrives first. A later create must wake the replacement source.
        let beforeGap = await recorder.currentCount()
        try FileManager.default.moveItem(at: modelsDir, to: libDir.appendingPathComponent("models-away"))
        try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
        let unavailable = await recorder.waitForCount(atLeast: beforeGap + 1)
        XCTAssertTrue(unavailable)
        try writeAtomic(asciiSTL(scale: 4), to: nestedURL)
        let recovered = await recorder.waitForCount(atLeast: beforeGap + 2)
        XCTAssertTrue(recovered)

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
        let swappedOutcome = await watcher.arm(target: .library(library: library, relativePath: "root.stl"), loaded: unstamped("root.stl"), onChange: {})
        XCTAssertEqual(swappedOutcome, .needsReload)
        // The same file is fine once the new folder is the registered one.
        let reconnected = try makeLibrary(at: libDir, exclusions: ["build"])
        let reconnectedOutcome = await watcher.arm(target: .library(library: reconnected, relativePath: "root.stl"), loaded: unstamped("root.stl"), onChange: {})
        XCTAssertEqual(reconnectedOutcome, .watching)

        await watcher.stop()
    }

    func testSubsequentSymlinkDeletionRenameAwayRecoveryCancellationAndUnboundedHashGuard() async throws {
        let tempRoot = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let stlURL = tempRoot.appendingPathComponent("hook.stl")
        let outsideURL = tempRoot.appendingPathComponent("outside.stl")
        let siblingURL = tempRoot.appendingPathComponent("sibling.stl")
        let tempLinkURL = tempRoot.appendingPathComponent("hook-link.tmp")
        let movedURL = tempRoot.appendingPathComponent("hook-moved.stl")
        try writeAtomic(asciiSTL(scale: 1), to: stlURL)
        try writeAtomic(asciiSTL(scale: 1), to: outsideURL)

        let loaded = try await STLMeshLoader.load(standaloneURL: stlURL)
        let watcher = STLAssetWatcher(timings: Self.testTimings)
        let recorder = ChangeRecorder()

        // Atomically swapping a symlink over the watched file via rename(2) triggers the event-path symlink guard.
        let armedForSymlink = await watcher.arm(target: .standalone(canonicalURL: loaded.fileURL), loaded: loaded) {
            recorder.record()
        }
        XCTAssertEqual(armedForSymlink, .watching)
        try FileManager.default.createSymbolicLink(at: tempLinkURL, withDestinationURL: outsideURL)
        XCTAssertEqual(Darwin.rename(tempLinkURL.path, stlURL.path), 0)
        let sawSymlink = await recorder.waitForCount(atLeast: 1)
        XCTAssertTrue(sawSymlink)
        let countAfterSymlink = await recorder.currentCount()
        XCTAssertEqual(countAfterSymlink, 1)

        // The watcher must treat the link as unavailable, not follow it to the outside file.
        try overwriteInPlace(asciiSTL(scale: 2), at: outsideURL)
        try await Task.sleep(for: Self.quietWait)
        let countAfterTargetEdit = await recorder.currentCount()
        XCTAssertEqual(countAfterTargetEdit, 1)
        try overwriteInPlace(asciiSTL(scale: 1), at: outsideURL)

        // Arming directly against a symlink refuses to watch, even though its target has the expected bytes.
        let unstamped = LoadedSTLMesh(
            mesh: loaded.mesh,
            fileURL: loaded.fileURL,
            canonicalRelativePath: nil,
            fileSizeBytes: loaded.fileSizeBytes,
            contentRevision: loaded.contentRevision
        )
        let armSymlink = await watcher.arm(target: .standalone(canonicalURL: loaded.fileURL), loaded: unstamped, onChange: {})
        XCTAssertEqual(armSymlink, .needsReload)
        let canonicalOutside = loaded.fileURL.deletingLastPathComponent().appendingPathComponent("outside.stl")
        let armOrdinary = await watcher.arm(target: .standalone(canonicalURL: canonicalOutside), loaded: unstamped, onChange: {})
        XCTAssertEqual(armOrdinary, .watching)

        // Delete -> ignore sibling while missing -> recreate while armed -> ignore sibling -> in-place edit recovers.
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

        try writeAtomic(asciiSTL(scale: 2), to: siblingURL)
        try await Task.sleep(for: Self.quietWait)
        let countWhileDeleted = await recorder.currentCount()
        XCTAssertEqual(countWhileDeleted, countBeforeDelete + 1)

        try writeAtomic(asciiSTL(scale: 2), to: stlURL)
        let sawRecreate = await recorder.waitForCount(atLeast: countBeforeDelete + 2)
        XCTAssertTrue(sawRecreate)
        try writeAtomic(asciiSTL(scale: 3), to: siblingURL)
        try await Task.sleep(for: Self.quietWait)
        let countAfterRecreateSibling = await recorder.currentCount()
        XCTAssertEqual(countAfterRecreateSibling, countBeforeDelete + 2)

        // In-place edit on the recreated file proves the file vnode source re-attached to the new inode.
        try overwriteInPlace(asciiSTL(scale: 3), at: stlURL)
        let sawPostRecreateEdit = await recorder.waitForCount(atLeast: countBeforeDelete + 3)
        XCTAssertTrue(sawPostRecreateEdit)
        let countAfterPostRecreateEdit = await recorder.currentCount()
        XCTAssertEqual(countAfterPostRecreateEdit, countBeforeDelete + 3)

        // Renaming the watched file away fires once, ignores edits to the moved file, and recovers when renamed back.
        let countBeforeRename = await recorder.currentCount()
        try FileManager.default.moveItem(at: stlURL, to: movedURL)
        let sawRenameAway = await recorder.waitForCount(atLeast: countBeforeRename + 1)
        XCTAssertTrue(sawRenameAway)
        try overwriteInPlace(asciiSTL(scale: 4), at: movedURL)
        try await Task.sleep(for: Self.quietWait)
        let countWhileMovedAway = await recorder.currentCount()
        XCTAssertEqual(countWhileMovedAway, countBeforeRename + 1)

        try FileManager.default.moveItem(at: movedURL, to: stlURL)
        let sawRenameBack = await recorder.waitForCount(atLeast: countBeforeRename + 2)
        XCTAssertTrue(sawRenameBack)
        let countAfterRenameBack = await recorder.currentCount()
        XCTAssertEqual(countAfterRenameBack, countBeforeRename + 2)

        // Missing target refuses to watch when revision is valid, and stays unarmed when revision is invalid.
        try FileManager.default.removeItem(at: stlURL)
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
        try await Task.sleep(for: Self.quietWait)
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
