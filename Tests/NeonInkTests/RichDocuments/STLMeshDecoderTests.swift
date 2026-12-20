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

    func testASCIIWithBOMCRLFMultiSolidAndScientificNotation() throws {
        let text = "\u{FEFF}SOLID Part A\r\nfacet normal 0 0 0\r\nouter loop\r\n"
            + "vertex 0 0 0\r\nvertex 2.5e0 0 0\r\nvertex 0 1.5 0\r\nendloop\r\nendfacet\r\nendsolid Part A\r\n"
            + "solid\r\nfacet normal -1 0 0\r\nouter loop\r\n"
            + "vertex -5e-1 0 1\r\nvertex -5e-1 1 1\r\nvertex -5e-1 0 2\r\nendloop\r\nendfacet\r\nendsolid"
        let mesh = try STLMeshDecoder.decode(Data(text.utf8))
        XCTAssertEqual(mesh.format, .ascii)
        XCTAssertEqual(mesh.triangleCount, 2)
        XCTAssertEqual(mesh.bounds.min, SIMD3(-0.5, 0, 0))
        XCTAssertEqual(mesh.bounds.max, SIMD3(2.5, 1.5, 2))
        XCTAssertEqual(mesh.vertices[0].normal, SIMD3(0, 0, 1))
        XCTAssertEqual(mesh.vertices[3].normal, SIMD3(-1, 0, 0))
    }

    func testRejectsEmptyTruncatedMalformedNonFiniteAndOverBudget() {
        let unitTri = (SIMD3<Float>(0, 0, 1), SIMD3<Float>(0, 0, 0), SIMD3<Float>(1, 0, 0), SIMD3<Float>(0, 1, 0))
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data())) { XCTAssertEqual($0 as? STLMeshError, .emptyInput) }
        XCTAssertThrowsError(try STLMeshDecoder.decode(makeBinarySTL(triangles: []))) { XCTAssertEqual($0 as? STLMeshError, .emptyMesh) }
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data("solid a\nendsolid a\n".utf8))) { XCTAssertEqual($0 as? STLMeshError, .emptyMesh) }

        let bin = makeBinarySTL(header: "solid bin", pad: 0x20, triangles: [unitTri, unitTri])
        XCTAssertThrowsError(try STLMeshDecoder.decode(bin.dropLast(10))) { XCTAssertEqual($0 as? STLMeshError, .truncatedData) }
        XCTAssertThrowsError(try STLMeshDecoder.decode(makeBinarySTL(triangles: [], declaredCount: UInt32.max))) { XCTAssertEqual($0 as? STLMeshError, .truncatedData) }
        XCTAssertThrowsError(try STLMeshDecoder.decode(Data("solid cut\nfacet normal 0 0 1\n".utf8))) { XCTAssertEqual($0 as? STLMeshError, .truncatedData) }

        var trailing = bin
        trailing.append(0xFF)
        XCTAssertThrowsError(try STLMeshDecoder.decode(trailing)) { guard case .malformedData = $0 as? STLMeshError else { return XCTFail("\($0)") } }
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

    func testCancellationDuringDecodeThrowsCancellationError() async {
        let tris = (0..<2500).map { i in (SIMD3<Float>(0, 0, 1), SIMD3<Float>(Float(i), 0, 0), SIMD3<Float>(Float(i) + 1, 0, 0), SIMD3<Float>(Float(i), 1, 0)) }
        let bin = makeBinarySTL(triangles: tris)
        var checks = 0
        XCTAssertThrowsError(try STLMeshDecoder.decode(bin, limits: .default) {
            checks += 1
            if checks >= 3 { throw CancellationError() }
        }) { XCTAssertTrue($0 is CancellationError) }

        let task = Task { () throws -> STLMesh in
            withUnsafeCurrentTask { $0?.cancel() }
            return try STLMeshDecoder.decode(bin)
        }
        do { _ = try await task.value; XCTFail("Expected CancellationError") } catch is CancellationError {} catch { XCTFail("\(error)") }
    }
}
