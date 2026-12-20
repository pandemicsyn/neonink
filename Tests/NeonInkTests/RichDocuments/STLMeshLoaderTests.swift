import Darwin
import Foundation
import NeonInkCore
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

    private func makeLibrary(at dir: URL, exclusions: [String] = LibraryRecord.defaultExclusions) throws -> LibraryRecord {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return LibraryRecord(
            displayName: "CAD",
            rootPath: dir.path,
            exclusions: exclusions,
            rootIdentity: LibraryRootIdentity.capture(at: dir)
        )
    }

    func testOnlyDecodeIndividualPathComponentsAndIgnoreSuffixes() throws {
        func resolve(_ path: String) throws -> String {
            try STLMeshLoader.resolveRelativePath(reference: path, relativeToDocumentPath: "docs/spec.md")
        }
        XCTAssertTrue(STLMeshLoader.isLocalSTLReference("part%20A.STL?src=https://example.com"))
        XCTAssertFalse(STLMeshLoader.isLocalSTLReference("https://example.com/model.stl"))
        XCTAssertFalse(STLMeshLoader.isLocalSTLReference("model.md#part.stl"))
        XCTAssertEqual(try resolve("part%20A.stl?src=https://example.com"), "docs/part A.stl")
        XCTAssertEqual(try resolve("../models/part.stl#src=https://example.com"), "models/part.stl")
        XCTAssertEqual(try resolve("gear%23two.STL"), "docs/gear#two.STL")
        for invalid in ["%2Fpart.stl", "a%2Fb.stl", "a%5Cb.stl", "%2E%2E/../outside.stl",
                        "bad%00name.stl", "//example.com/part.stl", "file:/part.stl", "bad%zz.stl"] {
            XCTAssertThrowsError(try resolve(invalid), invalid)
        }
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
        try write(modelBytes, to: libDir.appendingPathComponent("build/excluded.stl"))
        try write(modelBytes, to: libDir.appendingPathComponent("private/secret.stl"))
        try write(modelBytes, to: libDir.appendingPathComponent(".hidden/part.stl"))
        try write(modelBytes, to: libDir.appendingPathComponent("Pack.bundle/part.stl"))
        let outsideFile = outsideDir.appendingPathComponent("escape.stl")
        try write(modelBytes, to: outsideFile)
        try FileManager.default.createSymbolicLink(at: libDir.appendingPathComponent("models/leafLink.stl"), withDestinationURL: outsideFile)
        try FileManager.default.createSymbolicLink(at: libDir.appendingPathComponent("dirLink"), withDestinationURL: outsideDir)

        // Relative link resolution from nested doc + library-root-relative + escapes
        XCTAssertEqual(try STLMeshLoader.resolveRelativePath(reference: "../models/hook.stl#view", relativeToDocumentPath: "docs/spec.md"), "models/hook.stl")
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

        // Exclusions, hidden paths, package ancestors, symlinks, traversal, limits
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "build/excluded.stl", in: library) }, expected: .excludedPath("build/excluded.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "private/secret.stl", in: library) }, expected: .excludedPath("private/secret.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: ".hidden/part.stl", in: library) }, expected: .excludedPath(".hidden/part.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "Pack.bundle/part.stl", in: library) }, expected: .excludedPath("Pack.bundle/part.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "models/leafLink.stl", in: library) }, expected: .symlinkNotAllowed("models/leafLink.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "dirLink/escape.stl", in: library) }, expected: .symlinkNotAllowed("dirLink/escape.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "../Outside/escape.stl", in: library) }, expected: .pathTraversal("../Outside/escape.stl"))
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "models/hook.stl", in: library, limits: STLMeshLimits(maxFileBytes: 10)) }, expected: .fileTooLarge(actualBytes: Int64(modelBytes.count), limitBytes: 10))

        // Root identity mismatch when folder at rootPath is swapped
        let movedAway = tempRoot.appendingPathComponent("LibraryOld", isDirectory: true)
        let replacement = tempRoot.appendingPathComponent("LibraryNew", isDirectory: true)
        try write(modelBytes, to: replacement.appendingPathComponent("models/hook.stl"))
        try FileManager.default.moveItem(at: libDir, to: movedAway)
        try FileManager.default.moveItem(at: replacement, to: libDir)
        await assertThrowsSTL({ _ = try await STLMeshLoader.load(relativePath: "models/hook.stl", in: library) }, expected: .rootIdentityMismatch(libraryID: library.id))

        // Task cancellation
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
