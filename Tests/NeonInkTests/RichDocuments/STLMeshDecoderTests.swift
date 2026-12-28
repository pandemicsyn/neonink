import Foundation
@testable import NeonInkCore
import simd
import XCTest

final class STLMeshDecoderTests: XCTestCase {
    private func makeBinarySTL(
        header: String = "Synthetic binary STL",
        pad: UInt8 = 0,
        triangles: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)],
        declaredCount: UInt32? = nil
    ) -> Data {
        var data = Data()
        var hdr = Array(header.utf8.prefix(80))
        hdr.append(contentsOf: repeatElement(pad, count: 80 - hdr.count))
        data.append(contentsOf: hdr)
        var count = (declaredCount ?? UInt32(triangles.count)).littleEndian
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        func put(_ f: Float) {
            var bits = f.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
        }
        for (n, a, b, c) in triangles {
            put(n.x); put(n.y); put(n.z)
            put(a.x); put(a.y); put(a.z)
            put(b.x); put(b.y); put(b.z)
            put(c.x); put(c.y); put(c.z)
            data.append(contentsOf: [0, 0])
        }
        return data
    }

    func testVertexMetalLayoutBinaryDecodeAndSolidHeaderBinary() throws {
        XCTAssertEqual(MemoryLayout<STLVertex>.size, 24)
        XCTAssertEqual(MemoryLayout<STLVertex>.stride, 24)
        XCTAssertEqual(MemoryLayout<STLVertex>.alignment, 4)
        XCTAssertEqual(MemoryLayout<STLVertex>.offset(of: \.px), STLVertex.positionByteOffset)
        XCTAssertEqual(MemoryLayout<STLVertex>.offset(of: \.nx), STLVertex.normalByteOffset)

        let tris: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
            (SIMD3(0, 0, 5), SIMD3(-2, 0, 0), SIMD3(4, 0, 0), SIMD3(0, 6, 0)),
            (.zero, SIMD3(0, 0, 2), SIMD3(1, 0, 2), SIMD3(0, 1, 2)),
            (.zero, SIMD3(1, 1, -4), SIMD3(1, 1, -4), SIMD3(1, 1, -4))
        ]
        for (hdr, pad) in [("Binary mesh", UInt8(0)), ("solid Exported", UInt8(0)), ("solid Spaces", UInt8(0x20))] {
            let mesh = try STLMeshDecoder.decode(makeBinarySTL(header: hdr, pad: pad, triangles: tris))
            XCTAssertEqual(mesh.format, .binary)
            XCTAssertEqual(mesh.triangleCount, 3)
            XCTAssertEqual(mesh.vertexBufferByteCount, 9 * 24)
            XCTAssertEqual(mesh.bounds.min, SIMD3(-2, 0, -4))
            XCTAssertEqual(mesh.bounds.max, SIMD3(4, 6, 2))
            XCTAssertEqual(mesh.bounds.size, SIMD3(6, 6, 6))
            XCTAssertEqual(mesh.bounds.center, SIMD3(1, 3, -1))
            XCTAssertEqual(mesh.bounds.maxExtent, 6, accuracy: 1e-5)
            for v in mesh.vertices { XCTAssertEqual(simd_length(v.normal), 1, accuracy: 1e-5) }
        }
    }

    func testVerySmallAndLargeTrianglesKeepTheirOrientation() throws {
        for scale: Float in [1e-15, 1e30] {
            let triangle = (SIMD3<Float>.zero, SIMD3<Float>.zero, SIMD3(0, scale, 0), SIMD3(0, 0, scale))
            let mesh = try STLMeshDecoder.decode(makeBinarySTL(triangles: [triangle]))
            XCTAssertEqual(mesh.vertices[0].normal, SIMD3(1, 0, 0))
        }
    }

    private func makeASCIISTL(
        facets: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)],
        solidName: String = "part"
    ) -> Data {
        var text = "solid \(solidName)\n"
        for (n, a, b, c) in facets {
            text += "facet normal \(n.x) \(n.y) \(n.z)\nouter loop\n"
            text += "vertex \(a.x) \(a.y) \(a.z)\nvertex \(b.x) \(b.y) \(b.z)\nvertex \(c.x) \(c.y) \(c.z)\n"
            text += "endloop\nendfacet\n"
        }
        text += "endsolid \(solidName)\n"
        return Data(text.utf8)
    }

    func testASCIIWithBOMCRLFMultiSolidAndScientificNotation() throws {
        let text = "\u{FEFF}SOLID Part A\r\nfacet normal 0 0 0\r\nouter loop\r\n"
            + "vertex 0 0 0\r\nvertex 2.5e0 0 0\r\nvertex 0 1.5 0\r\nendloop\r\nendfacet\r\nendsolid Part A\r\n"
            + "solid\r\nfacet normal -1 0 0\r\nouter loop\r\n"
            + "vertex -5e-1 0 1\r\nvertex -5e-1 0 2\r\nvertex -5e-1 1 1\r\nendloop\r\nendfacet\r\nendsolid"
        let mesh = try STLMeshDecoder.decode(Data(text.utf8))
        XCTAssertEqual(mesh.format, .ascii)
        XCTAssertEqual(mesh.triangleCount, 2)
        XCTAssertEqual(mesh.bounds.min, SIMD3(-0.5, 0, 0))
        XCTAssertEqual(mesh.bounds.max, SIMD3(2.5, 1.5, 2))
        XCTAssertEqual(mesh.vertices[0].normal, SIMD3(0, 0, 1))
        XCTAssertEqual(mesh.vertices[3].normal, SIMD3(-1, 0, 0))
    }

    func testNormalResolutionPreservesReasonableAuthoredAndFavorsGeometryWhenInconsistent() throws {
        let a = SIMD3<Float>(0, 0, 0)
        let b = SIMD3<Float>(1, 0, 0)
        let c = SIMD3<Float>(0, 1, 0)
        let slightlyTilted = SIMD3<Float>(0.2, 0, 1) // ~11.3 degrees from +Z
        let expectedTilted = simd_normalize(slightlyTilted)
        let triangles: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
            (slightlyTilted, a, b, c), // reasonable authored normal preserved
            (SIMD3(0, 0, -1), a, b, c), // flipped normal overridden by geometry (+Z)
            (SIMD3(1, 0, 0), a, b, c), // orthogonal stale normal overridden by geometry (+Z)
            (SIMD3(1, 0, 0.25), a, b, c), // severely misaligned (~76 deg) overridden by geometry (+Z)
            (.zero, a, b, c), // zero authored normal uses geometry (+Z)
            (SIMD3(0, 3, 0), a, a, a), // degenerate triangle keeps normalized authored normal
            (.zero, a, a, a) // degenerate triangle with zero normal falls back to +Z
        ]

        for data in [makeBinarySTL(triangles: triangles), makeASCIISTL(facets: triangles)] {
            let mesh = try STLMeshDecoder.decode(data)
            XCTAssertEqual(mesh.triangleCount, triangles.count)
            XCTAssertEqual(mesh.vertices[0].normal.x, expectedTilted.x, accuracy: 1e-5)
            XCTAssertEqual(mesh.vertices[0].normal.y, expectedTilted.y, accuracy: 1e-5)
            XCTAssertEqual(mesh.vertices[0].normal.z, expectedTilted.z, accuracy: 1e-5)
            XCTAssertEqual(mesh.vertices[3].normal, SIMD3(0, 0, 1))
            XCTAssertEqual(mesh.vertices[6].normal, SIMD3(0, 0, 1))
            XCTAssertEqual(mesh.vertices[9].normal, SIMD3(0, 0, 1))
            XCTAssertEqual(mesh.vertices[12].normal, SIMD3(0, 0, 1))
            XCTAssertEqual(mesh.vertices[15].normal, SIMD3(0, 1, 0))
            XCTAssertEqual(mesh.vertices[18].normal, SIMD3(0, 0, 1))
        }
    }

    func testBothEncodingsKeepVertexPositionsInOrder() throws {
        let corners = [SIMD3<Float>(-2, 0.5, 1), SIMD3<Float>(4, 1, 0), SIMD3<Float>(0, 6, 3)]
        let triangle = (SIMD3<Float>.zero, corners[0], corners[1], corners[2])
        for data in [makeBinarySTL(triangles: [triangle]), makeASCIISTL(facets: [triangle])] {
            XCTAssertEqual(try STLMeshDecoder.decode(data).vertices.map { SIMD3($0.px, $0.py, $0.pz) }, corners)
        }
    }

    func testRejectsEmptyTruncatedMalformedNonFiniteAndOverBudget() {
        let unitTri = (SIMD3<Float>(0, 0, 1), SIMD3<Float>(0, 0, 0), SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 1, 0))
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data())) { XCTAssertEqual($0 as? STLMeshError, .emptyInput) }
        XCTAssertThrowsError(try STLMeshDecoder.decode(makeBinarySTL(triangles: []))) { XCTAssertEqual($0 as? STLMeshError, .emptyMesh) }
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data("solid a\nendsolid a\n".utf8))) { XCTAssertEqual($0 as? STLMeshError, .emptyMesh) }

        // Strict binary length rejection: truncated, trailing bytes, zero/stale/mismatched counts, and corrupt count
        let bin = makeBinarySTL(header: "solid bin", pad: 0x20, triangles: [unitTri, unitTri])
        let nonSolidBin = makeBinarySTL(header: "Binary mesh", pad: 0, triangles: [unitTri, unitTri])
        XCTAssertThrowsError(try STLMeshDecoder.decode(bin.dropLast(10))) { XCTAssertEqual($0 as? STLMeshError, .truncatedData) }
        XCTAssertThrowsError(try STLMeshDecoder.decode(nonSolidBin.dropLast(10))) { XCTAssertEqual($0 as? STLMeshError, .truncatedData) }
        XCTAssertThrowsError(try STLMeshDecoder.decode(makeBinarySTL(triangles: [unitTri], declaredCount: 2))) {
            XCTAssertEqual($0 as? STLMeshError, .truncatedData)
        }
        XCTAssertThrowsError(try STLMeshDecoder.decode(makeBinarySTL(triangles: [], declaredCount: UInt32.max))) {
            guard case .malformedData(let detail) = $0 as? STLMeshError else { return XCTFail("\($0)") }
            XCTAssertTrue(detail.contains("not a recognized binary or ASCII STL"))
        }
        for badBinary in [
            bin + Data([0xFF]),
            nonSolidBin + Data([0x0A]),
            makeBinarySTL(header: "Zero count", triangles: [unitTri], declaredCount: 0),
            makeBinarySTL(header: "Stale count", triangles: [unitTri, unitTri], declaredCount: 1)
        ] {
            XCTAssertThrowsError(try STLMeshDecoder.decode(badBinary)) {
                guard case .malformedData = $0 as? STLMeshError else { return XCTFail("\($0)") }
            }
        }
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data("solid cut\nfacet normal 0 0 1\n".utf8))) { XCTAssertEqual($0 as? STLMeshError, .truncatedData) }

        // Unrecognized non-STL inputs (short/long text, "solidarity", PNG/random binary) report malformedData rather than truncatedData
        let pngPrefix = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        let longPNG = pngPrefix + Data(repeating: 0xAB, count: 160)
        for nonSTL in [
            Data("Hello, not an STL file.".utf8),
            Data(String(repeating: "Not an STL document. ", count: 10).utf8),
            Data("solidarity is not an STL solid header\n".utf8),
            Data([0x00, 0x01, 0x02, 0x03]),
            pngPrefix,
            longPNG
        ] {
            XCTAssertThrowsError(try STLMeshDecoder.decode(nonSTL)) {
                guard case .malformedData(let detail) = $0 as? STLMeshError else { return XCTFail("\($0)") }
                XCTAssertTrue(detail.contains("not a recognized binary or ASCII STL"), detail)
            }
        }

        let quad = "solid q\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 1 1 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid q\n"
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data(quad.utf8))) { guard case .malformedData = $0 as? STLMeshError else { return XCTFail("\($0)") } }
        let hexFloat = "solid h\nfacet normal 0 0 1\nouter loop\nvertex 0x1p0 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid h\n"
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data(hexFloat.utf8))) { guard case .malformedData = $0 as? STLMeshError else { return XCTFail("\($0)") } }

        let nanBin = makeBinarySTL(triangles: [(SIMD3(.nan, 0, 1), .zero, SIMD3(1, 0, 0), SIMD3(0, 1, 0))])
        XCTAssertThrowsError(try STLMeshDecoder.decode(nanBin)) { XCTAssertEqual($0 as? STLMeshError, .nonFiniteValue) }
        let overflowBin = makeBinarySTL(triangles: [(SIMD3(0, 0, 1), SIMD3(-3e38, 0, 0), SIMD3(3e38, 0, 0), SIMD3(0, 1, 0))])
        XCTAssertThrowsError(try STLMeshDecoder.decode(overflowBin)) { XCTAssertEqual($0 as? STLMeshError, .nonFiniteValue) }
        let infASCII = "solid i\nfacet normal 0 0 1\nouter loop\nvertex inf 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid i\n"
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data(infASCII.utf8))) { XCTAssertEqual($0 as? STLMeshError, .nonFiniteValue) }

        XCTAssertThrowsError(try STLMeshDecoder.decode(bin, limits: STLMeshLimits(maxFileBytes: 100))) {
            XCTAssertEqual($0 as? STLMeshError, .fileTooLarge(actualBytes: Int64(bin.count), limitBytes: 100))
        }
        XCTAssertThrowsError(try STLMeshDecoder.decode(bin, limits: STLMeshLimits(maxTriangleCount: 1))) {
            XCTAssertEqual($0 as? STLMeshError, .triangleLimitExceeded(actualCount: 2, limitCount: 1))
        }
    }

    func testASCIIRegressionEdgeCasesBoundariesAndErrorCopy() throws {
        let unitTri = (SIMD3<Float>(0, 0, 1), SIMD3<Float>(0, 0, 0), SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 1, 0))
        let asciiTwo = makeASCIISTL(facets: [unitTri, unitTri])

        // ASCII triangle limit
        XCTAssertThrowsError(try STLMeshDecoder.decode(asciiTwo, limits: STLMeshLimits(maxTriangleCount: 1))) { error in
            XCTAssertEqual(error as? STLMeshError, .triangleLimitExceeded(actualCount: 2, limitCount: 1))
            XCTAssertEqual(
                (error as? STLMeshError)?.errorDescription,
                "This 3D model has too many triangles to preview. It has at least 2 triangles. The limit is 1."
            )
        }

        // Exact file-size and triangle-count boundaries succeed for both binary and ASCII
        let binTwo = makeBinarySTL(triangles: [unitTri, unitTri])
        let exactBin = try STLMeshDecoder.decode(binTwo, limits: STLMeshLimits(maxFileBytes: binTwo.count, maxTriangleCount: 2))
        XCTAssertEqual(exactBin.triangleCount, 2)
        let exactASCII = try STLMeshDecoder.decode(asciiTwo, limits: STLMeshLimits(maxFileBytes: asciiTwo.count, maxTriangleCount: 2))
        XCTAssertEqual(exactASCII.triangleCount, 2)

        // ASCII keeps little spare capacity, even when a long name makes the size estimate far too high.
        for name in ["part", String(repeating: "x", count: 220_000)] {
            let mesh = try STLMeshDecoder.decode(makeASCIISTL(facets: Array(repeating: unitTri, count: 600), solidName: name))
            XCTAssertEqual(mesh.vertices.count, 1800)
            XCTAssertLessThanOrEqual(mesh.vertices.capacity, 2250)
        }

        // Control bytes in first 84 bytes, skipSpace, skipLine, token, and NUL-padded ASCII
        let validOne = String(decoding: makeASCIISTL(facets: [unitTri]), as: UTF8.self)
        let controlInHeaderShort = "solid a\u{00}\nendsolid a\n"
        let controlInHeaderLong = "solid a\u{00}\n" + validOne
        let controlInSkipSpace = validOne.replacingOccurrences(of: "endfacet", with: "\u{01}endfacet")
        let controlInSkipLine = validOne + "solid second\u{07}\nendsolid second\n"
        let controlInToken = validOne.replacingOccurrences(of: "endloop", with: "end\u{02}loop")
        let nulPadded = validOne + "\u{00}\u{00}\u{00}\u{00}"
        for bad in [controlInHeaderShort, controlInHeaderLong, controlInSkipSpace, controlInSkipLine, controlInToken, nulPadded] {
            XCTAssertThrowsError(try STLMeshDecoder.decode(Data(bad.utf8))) {
                guard case .malformedData = $0 as? STLMeshError else { return XCTFail("\($0)") }
            }
        }

        // Token cap: 256-byte numeric token succeeds, 257-byte token fails
        let tok256 = "0." + String(repeating: "0", count: 254)
        let tok257 = "0." + String(repeating: "0", count: 255)
        let ok256 = "solid t\nfacet normal 0 0 1\nouter loop\nvertex \(tok256) 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid t\n"
        XCTAssertEqual(try STLMeshDecoder.decode(Data(ok256.utf8)).triangleCount, 1)
        let bad257 = "solid t\nfacet normal 0 0 1\nouter loop\nvertex \(tok257) 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid t\n"
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data(bad257.utf8))) {
            XCTAssertEqual($0 as? STLMeshError, .malformedData("Token exceeds max length."))
        }

        // Line-structure violations and trailing garbage after endsolid
        let splitFacetNormal = "solid s\nfacet\nnormal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid s\n"
        let wrappedVertex = "solid w\nfacet normal 0 0 1\nouter loop\nvertex 0 0\n0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid w\n"
        let trailingGarbage = validOne + "garbage trailing tokens\n"
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data(splitFacetNormal.utf8))) {
            XCTAssertEqual($0 as? STLMeshError, .malformedData("Unexpected end of line."))
        }
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data(wrappedVertex.utf8))) {
            XCTAssertEqual($0 as? STLMeshError, .malformedData("Unexpected end of line."))
        }
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data(trailingGarbage.utf8))) {
            guard case .malformedData = $0 as? STLMeshError else { return XCTFail("\($0)") }
        }

        // Shared STLMeshError user-facing copy
        XCTAssertEqual(
            STLMeshError.fileTooLarge(actualBytes: 200, limitBytes: 100).errorDescription,
            "STL file exceeds the 100-byte limit (at least 200 bytes)."
        )
    }

    func testCancellationDuringDecodeThrowsCancellationError() async {
        let tris = (0..<2500).map { i in (SIMD3<Float>(0, 0, 1), SIMD3<Float>(Float(i), 0, 0), SIMD3<Float>(Float(i) + 1, 0, 0), SIMD3<Float>(Float(i), 1, 0)) }
        let bin = makeBinarySTL(triangles: tris)
        var checks = 0
        XCTAssertThrowsError(try STLMeshDecoder.decode(bin, limits: .default) {
            checks += 1
            if checks >= 3 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }

        let ascii = makeASCIISTL(facets: Array(tris.prefix(1200)))
        for payload in [bin, ascii] {
            let task = Task { () throws -> STLMesh in
                withUnsafeCurrentTask { $0?.cancel() }
                return try STLMeshDecoder.decode(payload)
            }
            do { _ = try await task.value; XCTFail("Expected CancellationError") } catch is CancellationError {} catch { XCTFail("\(error)") }
        }
    }

    func testASCIICancellationReachesEachLongScan() throws {
        let facet = "facet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\n"
        func model(indent: Int = 0, name: Int = 1, facets: Int = 1) -> Data {
            Data((String(repeating: " ", count: indent) + "solid " + String(repeating: "x", count: name) + "\n"
                    + String(repeating: facet, count: facets) + "endsolid\n").utf8)
        }
        func checks(_ data: Data, cancelAt target: Int? = nil) throws -> Int {
            var count = 0
            _ = try STLMeshDecoder.decode(data, limits: .default) {
                count += 1
                if count == target { throw CancellationError() }
            }
            return count
        }
        // Each pair differs by one check, reached only by the longer scan. `target` is its position.
        for (scan, shorter, longer, target) in [
            ("leading spaces", model(indent: 30_000), model(indent: 40_000), 2),
            ("solid name", model(name: 30_000), model(name: 40_000), 5),
            ("facets", model(facets: 511), model(facets: 512), 6)
        ] {
            XCTAssertEqual(try checks(longer), try checks(shorter) + 1, scan)
            XCTAssertThrowsError(try checks(longer, cancelAt: target), scan) { XCTAssertTrue($0 is CancellationError, scan) }
        }
    }
}
