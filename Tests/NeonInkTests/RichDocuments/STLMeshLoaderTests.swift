import Darwin
import Foundation
@testable import NeonInkCore
import XCTest

final class STLMeshLoaderTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NeonInkSTLLoaderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot { try? FileManager.default.removeItem(at: tempRoot) }
        try super.tearDownWithError()
    }

    private func asciiSTL(scale: Float = 1) -> Data {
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

    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
    }

    private func markAsPackageDirectory(_ url: URL, isPackage: Bool = true) throws {
        var mutableURL = url
        var values = URLResourceValues()
        values.isPackage = isPackage
        try mutableURL.setResourceValues(values)
    }

    private func createUnixSocket(at url: URL) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(url.path.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            _ = Darwin.close(fd)
            throw XCTSkip("Temporary path exceeds UNIX socket path limit.")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            pathBytes.withUnsafeBytes { src in
                raw.copyMemory(from: src)
            }
        }
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let code = errno
            _ = Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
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

    func testLeadingCombiningMarksPreserveModelLinkBoundaries() throws {
        let model = "\u{0301}model.stl"
        let document = "docs/\u{0301}spec.md"
        for path in ["/" + model, "/%CC%81model.stl"] {
            XCTAssertEqual(try STLMeshLoader.resolveRelativePath(reference: path, relativeToDocumentPath: document), model)
        }
        XCTAssertEqual(try STLMeshLoader.resolveRelativePath(reference: model, relativeToDocumentPath: document), "docs/" + model)
        XCTAssertThrowsError(try STLMeshLoader.resolveRelativePath(reference: "dir%2F%CC%81model.stl", relativeToDocumentPath: document))
    }

    func testOnlyDecodeIndividualPathComponentsAndIgnoreSuffixes() throws {
        func resolve(_ path: String) throws -> String {
            try STLMeshLoader.resolveRelativePath(reference: path, relativeToDocumentPath: "docs/spec.md")
        }
        XCTAssertTrue(STLMeshLoader.isLocalSTLReference("part%20A.STL?src=https://example.com"))
        XCTAssertTrue(STLMeshLoader.isLocalSTLReference("50%-scale.stl"))
        XCTAssertTrue(STLMeshLoader.isLocalSTLReference("50%-scale.STL?src=https://example.com"))
        XCTAssertTrue(STLMeshLoader.isLocalSTLReference("50%-dir/part%20A.stl#view"))
        XCTAssertTrue(STLMeshLoader.isLocalSTLReference("50%25-scale.stl"))
        XCTAssertFalse(STLMeshLoader.isLocalSTLReference("https://example.com/model.stl"))
        XCTAssertFalse(STLMeshLoader.isLocalSTLReference("https://example.com/50%-scale.stl"))
        XCTAssertFalse(STLMeshLoader.isLocalSTLReference("model.md#part.stl"))
        XCTAssertEqual(try resolve("part%20A.stl?src=https://example.com"), "docs/part A.stl")
        XCTAssertEqual(try resolve("../models/part.stl#src=https://example.com"), "models/part.stl")
        XCTAssertEqual(try resolve("gear%23two.STL"), "docs/gear#two.STL")
        XCTAssertEqual(try resolve("50%-scale.stl"), "docs/50%-scale.stl")
        XCTAssertEqual(try resolve("50%25-scale.stl"), "docs/50%-scale.stl")
        XCTAssertEqual(try resolve("my%20dir/50%-scale.stl"), "docs/my dir/50%-scale.stl")
        XCTAssertEqual(try resolve("50%-dir/part%20A.stl"), "docs/50%-dir/part A.stl")
        XCTAssertEqual(try resolve("bad%zz.stl"), "docs/bad%zz.stl")
        for invalid in ["%2Fpart.stl", "a%2Fb.stl", "a%5Cb.stl", "%2E%2E/../outside.stl",
                        "bad%00name.stl", "//example.com/part.stl", "file:/part.stl",
                        "50%-dir/%2Fescape.stl", "50%-dir/%2E%2E/../../outside.stl", "50%-dir/bad%00name.stl"] {
            XCTAssertThrowsError(try resolve(invalid), invalid)
        }
    }

    @MainActor
    func testStandaloneSocketIsRejected() async throws {
        let sockURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ni-\(UUID().uuidString.prefix(8)).stl")
        let sockFD = try createUnixSocket(at: sockURL)
        defer {
            _ = Darwin.close(sockFD)
            try? FileManager.default.removeItem(at: sockURL)
        }
        await assertThrowsSTL(
            { _ = try await STLMeshLoader.load(standaloneURL: sockURL) },
            expected: .notRegularFile(sockURL.lastPathComponent)
        )
    }

    @MainActor
    func testStandaloneLoadRevisionInvalidationAndRejections() async throws {
        let stlURL = tempRoot.appendingPathComponent("hook.stl")
        let v1 = asciiSTL(scale: 1)
        try write(v1, to: stlURL)

        let loaded1 = try await STLMeshLoader.load(standaloneURL: stlURL)
        XCTAssertEqual(loaded1.mesh.triangleCount, 1)
        XCTAssertNil(loaded1.canonicalRelativePath)
        XCTAssertEqual(loaded1.fileSizeBytes, Int64(v1.count))
        XCTAssertEqual(loaded1.contentRevision, DocumentRevisionHasher.sha256Hex(data: v1))
        XCTAssertTrue(DocumentRevisionHasher.isValidRevision(loaded1.contentRevision))

        // Revision invalidates when file bytes change
        let v2 = asciiSTL(scale: 2)
        try write(v2, to: stlURL)
        let loaded2 = try await STLMeshLoader.load(standaloneURL: stlURL)
        XCTAssertNotEqual(loaded1.contentRevision, loaded2.contentRevision)
        XCTAssertEqual(loaded2.contentRevision, DocumentRevisionHasher.sha256Hex(data: v2))

        // Reject symlink, non-STL, traversal, directory, and over-budget file
        let linkURL = tempRoot.appendingPathComponent("link.stl")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: stlURL)
        XCTAssertEqual(
            STLMeshError.symlinkNotAllowed("models/link.stl").errorDescription,
            "Symbolic links are not allowed in the file or folder path: models/link.stl"
        )
        let alias = tempRoot.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: tempRoot)
        let viaAlias = alias.appendingPathComponent(stlURL.lastPathComponent)
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(standaloneURL: viaAlias) }, expected: .symlinkNotAllowed(stlURL.lastPathComponent))
        let remote = try XCTUnwrap(URL(string: "file://remote-host" + stlURL.path))
        do {
            _ = try await STLMeshLoader.load(standaloneURL: remote)
            XCTFail("A remote file URL must not resolve to a local document")
        } catch STLMeshError.invalidPath {}

        let pipe = tempRoot.appendingPathComponent("stream.stl")
        XCTAssertEqual(Darwin.mkfifo(pipe.path, 0o600), 0)
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(standaloneURL: pipe) }, expected: .notRegularFile("stream.stl"))

        let objURL = tempRoot.appendingPathComponent("hook.obj")
        try write(v1, to: objURL)
        let dirSTL = tempRoot.appendingPathComponent("dir.stl", isDirectory: true)
        try FileManager.default.createDirectory(at: dirSTL, withIntermediateDirectories: true)

        await assertThrowsSTL({ _ = try await STLMeshLoader.load(standaloneURL: linkURL) }, expected: .symlinkNotAllowed("link.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(standaloneURL: objURL) }, expected: .unsupportedFileType("hook.obj"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(standaloneURL: dirSTL) }, expected: .notRegularFile("dir.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(standaloneURL: URL(fileURLWithPath: tempRoot.path + "/../hook.stl")) }, expected: .pathTraversal("hook.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(standaloneURL: stlURL, limits: STLMeshLimits(maxFileBytes: 16)) }, expected: .fileTooLarge(actualBytes: Int64(v2.count), limitBytes: 16))
    }

    @MainActor
    func testLibraryLoadRelativeResolutionExclusionsSymlinksAndRootIdentity() async throws {
        let libDir = tempRoot.appendingPathComponent("Library", isDirectory: true)
        let outsideDir = tempRoot.appendingPathComponent("Outside", isDirectory: true)
        let library = try makeLibrary(at: libDir, exclusions: ["build", "private/*.stl"])

        let modelBytes = asciiSTL(scale: 3)
        try write(modelBytes, to: libDir.appendingPathComponent("models/hook.stl"))
        try write(modelBytes, to: libDir.appendingPathComponent("models/50%-scale.stl"))
        try write(modelBytes, to: libDir.appendingPathComponent("build/excluded.stl"))
        try write(modelBytes, to: libDir.appendingPathComponent("private/secret.stl"))
        try write(modelBytes, to: libDir.appendingPathComponent(".hidden/part.stl"))
        try write(modelBytes, to: libDir.appendingPathComponent("Pack.bundle/part.stl"))
        let outsideFile = outsideDir.appendingPathComponent("escape.stl")
        try write(modelBytes, to: outsideFile)
        try FileManager.default.createSymbolicLink(at: libDir.appendingPathComponent("models/leafLink.stl"), withDestinationURL: outsideFile)
        try FileManager.default.createSymbolicLink(at: libDir.appendingPathComponent("dirLink"), withDestinationURL: outsideDir)
        try FileManager.default.createSymbolicLink(
            at: libDir.appendingPathComponent("models/inLibraryLink.stl"),
            withDestinationURL: libDir.appendingPathComponent("models/hook.stl")
        )
        try FileManager.default.createSymbolicLink(
            at: libDir.appendingPathComponent("inLibraryDirLink"),
            withDestinationURL: libDir.appendingPathComponent("models")
        )

        // Relative link resolution from nested doc + library-root-relative + escapes
        XCTAssertEqual(try STLMeshLoader.resolveRelativePath(reference: "../models/hook.stl#view", relativeToDocumentPath: "docs/spec.md"), "models/hook.stl")
        XCTAssertEqual(try STLMeshLoader.resolveRelativePath(reference: "../models/50%-scale.stl#view", relativeToDocumentPath: "docs/spec.md"), "models/50%-scale.stl")
        XCTAssertEqual(try STLMeshLoader.resolveRelativePath(reference: "/models/hook.stl", relativeToDocumentPath: "docs/spec.md"), "models/hook.stl")
        XCTAssertThrowsError(try STLMeshLoader.resolveRelativePath(reference: "../../escape.stl", relativeToDocumentPath: "docs/spec.md")) {
            XCTAssertEqual($0 as? STLMeshError, .pathTraversal("../../escape.stl"))
        }
        XCTAssertThrowsError(try STLMeshLoader.resolveRelativePath(reference: "https://example.com/a.stl", relativeToDocumentPath: "docs/spec.md")) {
            guard case .invalidPath = $0 as? STLMeshError else { return XCTFail("\($0)") }
        }

        let loaded = try await STLMeshLoader.load(relativePath: "models/hook.stl", in: library)
        XCTAssertEqual(loaded.canonicalRelativePath, "models/hook.stl")
        XCTAssertEqual(loaded.contentRevision, DocumentRevisionHasher.sha256Hex(data: modelBytes))

        let percentPath = try STLMeshLoader.resolveRelativePath(reference: "../models/50%-scale.stl", relativeToDocumentPath: "docs/spec.md")
        let loadedPercent = try await STLMeshLoader.load(relativePath: percentPath, in: library)
        XCTAssertEqual(loadedPercent.canonicalRelativePath, "models/50%-scale.stl")

        // Exclusions, hidden paths, package ancestors, symlinks (including in-library), traversal, limits
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "build/excluded.stl", in: library) }, expected: .excludedPath("build/excluded.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "private/secret.stl", in: library) }, expected: .excludedPath("private/secret.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: ".hidden/part.stl", in: library) }, expected: .excludedPath(".hidden/part.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "Pack.bundle/part.stl", in: library) }, expected: .excludedPath("Pack.bundle/part.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "models/leafLink.stl", in: library) }, expected: .symlinkNotAllowed("models/leafLink.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "dirLink/escape.stl", in: library) }, expected: .symlinkNotAllowed("dirLink/escape.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "models/inLibraryLink.stl", in: library) }, expected: .symlinkNotAllowed("models/inLibraryLink.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "inLibraryDirLink/hook.stl", in: library) }, expected: .symlinkNotAllowed("inLibraryDirLink/hook.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "../Outside/escape.stl", in: library) }, expected: .pathTraversal("../Outside/escape.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "models/hook.stl", in: library, limits: STLMeshLimits(maxFileBytes: 10)) }, expected: .fileTooLarge(actualBytes: Int64(modelBytes.count), limitBytes: 10))

        // Root identity mismatch when folder at rootPath is swapped
        let movedAway = tempRoot.appendingPathComponent("LibraryOld", isDirectory: true)
        let replacement = tempRoot.appendingPathComponent("LibraryNew", isDirectory: true)
        try write(modelBytes, to: replacement.appendingPathComponent("models/hook.stl"))
        try FileManager.default.moveItem(at: libDir, to: movedAway)
        try FileManager.default.moveItem(at: replacement, to: libDir)
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "models/hook.stl", in: library) }, expected: .rootIdentityMismatch(libraryID: library.id))

        // Task cancellation at entry
        let cancelled = Task { () throws -> LoadedSTLMesh in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await STLMeshLoader.load(standaloneURL: outsideFile)
        }
        do {
            _ = try await cancelled.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {}
    }

    @MainActor
    func testCaseSensitiveCaseFoldAndPackageExclusions() async throws {
        let exclusions = ["build", "private/*.stl"]

        // Deterministic unit checks for both case-folding and case-sensitive policy branches
        for folded in ["BUILD/excluded.stl", "Private/secret.stl", "private/SECRET.STL", "Pack.BUNDLE/part.stl"] {
            let comps = folded.split(separator: "/").map(String.init)
            XCTAssertThrowsError(
                try STLMeshLoader.enforceExclusions(relativePath: folded, components: comps, exclusions: exclusions, isCaseSensitive: false),
                folded
            ) {
                XCTAssertEqual($0 as? STLMeshError, .excludedPath(folded))
            }
        }
        for distinctCase in ["BUILD/excluded.stl", "Private/secret.stl", "private/SECRET.STL"] {
            let comps = distinctCase.split(separator: "/").map(String.init)
            XCTAssertNoThrow(
                try STLMeshLoader.enforceExclusions(relativePath: distinctCase, components: comps, exclusions: exclusions, isCaseSensitive: true),
                distinctCase
            )
        }
        for exactOrPackage in ["build/excluded.stl", "private/secret.stl", "Pack.BUNDLE/part.stl"] {
            let comps = exactOrPackage.split(separator: "/").map(String.init)
            XCTAssertThrowsError(
                try STLMeshLoader.enforceExclusions(relativePath: exactOrPackage, components: comps, exclusions: exclusions, isCaseSensitive: true),
                exactOrPackage
            ) {
                XCTAssertEqual($0 as? STLMeshError, .excludedPath(exactOrPackage))
            }
        }

        // End-to-end filesystem checks (case-variant exclusions, canonical casing, and package bits)
        let libDir = tempRoot.appendingPathComponent("CaseAndPackageLibrary", isDirectory: true)
        let library = try makeLibrary(at: libDir, exclusions: exclusions)
        let modelBytes = asciiSTL(scale: 4)
        try write(modelBytes, to: libDir.appendingPathComponent("models/hook.stl"))
        try write(modelBytes, to: libDir.appendingPathComponent("build/excluded.stl"))
        try write(modelBytes, to: libDir.appendingPathComponent("private/secret.stl"))
        try write(modelBytes, to: libDir.appendingPathComponent("Pack.BUNDLE/part.stl"))

        let customPackageDir = libDir.appendingPathComponent("CustomPackage", isDirectory: true)
        try write(modelBytes, to: customPackageDir.appendingPathComponent("part.stl"))
        try markAsPackageDirectory(customPackageDir, isPackage: true)
        defer { try? markAsPackageDirectory(customPackageDir, isPackage: false) }

        let nestedPackageDir = libDir.appendingPathComponent("models/NestedPackage", isDirectory: true)
        try write(modelBytes, to: nestedPackageDir.appendingPathComponent("sub/part.stl"))
        try markAsPackageDirectory(nestedPackageDir, isPackage: true)
        defer { try? markAsPackageDirectory(nestedPackageDir, isPackage: false) }

        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "Pack.BUNDLE/part.stl", in: library) }, expected: .excludedPath("Pack.BUNDLE/part.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "CustomPackage/part.stl", in: library) }, expected: .excludedPath("CustomPackage/part.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "models/NestedPackage/sub/part.stl", in: library) }, expected: .excludedPath("models/NestedPackage/sub/part.stl"))

        let pinnedRoot = try PinnedFileAccess.openPinnedRoot(for: library)
        let isCaseSensitive = pinnedRoot.isCaseSensitiveVolume && !DocumentWritePathGuard.isRootCaseInsensitive(rootFD: pinnedRoot.fd)
        pinnedRoot.close()

        if !isCaseSensitive {
            await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "BUILD/excluded.stl", in: library) }, expected: .excludedPath("BUILD/excluded.stl"))
            await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "Private/secret.stl", in: library) }, expected: .excludedPath("Private/secret.stl"))
            await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "private/SECRET.STL", in: library) }, expected: .excludedPath("private/SECRET.STL"))
            await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "CUSTOMPACKAGE/part.stl", in: library) }, expected: .excludedPath("CustomPackage/part.stl"))

            let canonicalLoaded = try await STLMeshLoader.load(relativePath: "MODELS/HOOK.STL", in: library)
            XCTAssertEqual(canonicalLoaded.canonicalRelativePath, "models/hook.stl")
        } else {
            try write(modelBytes, to: libDir.appendingPathComponent("BUILD/allowed.stl"))
            try write(modelBytes, to: libDir.appendingPathComponent("Private/allowed.stl"))
            let loadedBuild = try await STLMeshLoader.load(relativePath: "BUILD/allowed.stl", in: library)
            let loadedPrivate = try await STLMeshLoader.load(relativePath: "Private/allowed.stl", in: library)
            XCTAssertEqual(loadedBuild.canonicalRelativePath, "BUILD/allowed.stl")
            XCTAssertEqual(loadedPrivate.canonicalRelativePath, "Private/allowed.stl")
        }
    }

    func testClearsNonBlockingFlagAfterRegularFileCheck() throws {
        let stlURL = tempRoot.appendingPathComponent("nonblock.stl")
        let expected = asciiSTL(scale: 1)
        try write(expected, to: stlURL)

        let fd = Darwin.open(stlURL.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { _ = Darwin.close(fd) }

        XCTAssertNotEqual(Darwin.fcntl(fd, F_GETFL) & O_NONBLOCK, 0)
        let data = try STLMeshLoader.readBoundedData(fromFD: fd, label: "nonblock.stl", maxBytes: 4096)
        XCTAssertEqual(data, expected)
        XCTAssertEqual(Darwin.fcntl(fd, F_GETFL) & O_NONBLOCK, 0)
    }

    func testFileGrowthExceedsLimitAndMidReadCancellation() async throws {
        // Both the standalone and library loader use this exact read loop.
        let url = tempRoot.appendingPathComponent("growing.stl")
        let size = STLMeshLoader.readChunkBytes + 4096
        try write(Data(repeating: 0x20, count: size), to: url)

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var chunksRead = 0
        XCTAssertThrowsError(try STLMeshLoader.readBoundedData(fromFD: handle.fileDescriptor, label: url.lastPathComponent, maxBytes: size) {
            chunksRead += 1
            if chunksRead == 1 {
                let writer = try FileHandle(forWritingTo: url)
                defer { try? writer.close() }
                try writer.seekToEnd()
                try writer.write(contentsOf: Data([0x20]))
            }
        }) {
            XCTAssertEqual($0 as? STLMeshError, .fileTooLarge(actualBytes: Int64(size + 1), limitBytes: size))
        }
        XCTAssertEqual(chunksRead, 1)

        let task = Task {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var completed = 0
            do {
                _ = try STLMeshLoader.readBoundedData(fromFD: handle.fileDescriptor, label: url.lastPathComponent, maxBytes: size + 1) {
                    completed += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                XCTFail("A cancelled read returned bytes")
            } catch is CancellationError {}
            return completed
        }
        let completed = try await task.value
        XCTAssertEqual(completed, 1)
    }

    @MainActor
    private func assertThrowsSTL(
        _ operation: () async throws -> Void,
        expected: STLMeshError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        do {
            try await operation()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? STLMeshError, expected, file: file, line: line)
        }
    }
}
