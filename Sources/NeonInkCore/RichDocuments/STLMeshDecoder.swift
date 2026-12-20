import Foundation
import simd

/// Bounded decoder for binary and ASCII STL payloads with cooperative cancellation.
public enum STLMeshDecoder {
    private static let binaryHeaderBytes = 80
    private static let binaryPreambleBytes = 84
    private static let binaryTriangleBytes = 50
    private static let maxTokenBytes = 256

    /// Decodes binary or ASCII STL bytes directly without copying the input buffer.
    public static func decode(_ data: Data, limits: STLMeshLimits = .default) throws -> STLMesh {
        try decode(data, limits: limits, checkCancellation: { try Task.checkCancellation() })
    }

    static func decode(_ data: Data, limits: STLMeshLimits, checkCancellation: () throws -> Void) throws -> STLMesh {
        try data.withUnsafeBytes { bytes in
            try checkCancellation()
            guard !bytes.isEmpty else { throw STLMeshError.emptyInput }
            if bytes.count > limits.maxFileBytes {
                throw STLMeshError.fileTooLarge(actualBytes: Int64(bytes.count), limitBytes: limits.maxFileBytes)
            }

            // Binary exports can also start with "solid". Only trust their count
            // when the complete triangle payload fits the input exactly.
            var expectedLength: UInt64?
            if bytes.count >= binaryPreambleBytes {
                let count = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: binaryHeaderBytes, as: UInt32.self))
                let length = UInt64(binaryPreambleBytes) + UInt64(count) * UInt64(binaryTriangleBytes)
                if length == UInt64(bytes.count) {
                    return try decodeBinary(bytes, triangleCount: Int(count), limits: limits, checkCancellation: checkCancellation)
                }
                expectedLength = length
            }

            var scanner = Scanner(bytes: bytes)
            if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { scanner.i = 3 }
            if !bytes.prefix(binaryPreambleBytes).contains(where: isControl) {
                try scanner.skipSpace(sameLine: false)
                if scanner.i + 5 <= bytes.count, scanner.matches(scanner.i..<scanner.i + 5, "solid") {
                    return try decodeASCII(&scanner, limits: limits, checkCancellation: checkCancellation)
                }
            }
            guard let expectedLength, expectedLength < UInt64(bytes.count) else { throw STLMeshError.truncatedData }
            throw STLMeshError.malformedData("Unexpected bytes after the final triangle.")
        }
    }

    private static func decodeBinary(
        _ bytes: UnsafeRawBufferPointer,
        triangleCount count: Int,
        limits: STLMeshLimits,
        checkCancellation: () throws -> Void
    ) throws -> STLMesh {
        guard count > 0 else { throw STLMeshError.emptyMesh }
        if count > limits.maxTriangleCount {
            throw STLMeshError.triangleLimitExceeded(actualCount: count, limitCount: limits.maxTriangleCount)
        }
        // count * 50 + 84 already matched the buffer length.
        let vertexCount = count * 3
        guard let base = bytes.baseAddress else { throw STLMeshError.truncatedData }

        var minV = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxV = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        let vertices = try [STLVertex](unsafeUninitializedCapacity: vertexCount) { buffer, initialized in
            for i in 0..<count {
                if (i & 1023) == 0 { try checkCancellation() }
                let offset = binaryPreambleBytes + i * binaryTriangleBytes
                let n = readVec3(base, offset)
                let v0 = readVec3(base, offset + 12)
                let v1 = readVec3(base, offset + 24)
                let v2 = readVec3(base, offset + 36)
                guard isFiniteVec(n), isFiniteVec(v0), isFiniteVec(v1), isFiniteVec(v2) else { throw STLMeshError.nonFiniteValue }
                let unitN = resolveNormal(n, v0, v1, v2)
                includeTriangle(v0, v1, v2, min: &minV, max: &maxV)
                let dst = i * 3
                buffer.initializeElement(at: dst + 0, to: STLVertex(position: v0, normal: unitN))
                buffer.initializeElement(at: dst + 1, to: STLVertex(position: v1, normal: unitN))
                buffer.initializeElement(at: dst + 2, to: STLVertex(position: v2, normal: unitN))
                initialized = dst + 3
            }
        }
        try checkCancellation()
        return STLMesh(format: .binary, vertices: vertices, bounds: try validatedBounds(min: minV, max: maxV))
    }

    private static func decodeASCII(
        _ s: inout Scanner,
        limits: STLMeshLimits,
        checkCancellation: () throws -> Void
    ) throws -> STLMesh {
        let bytes = s.bytes
        var vertices: [STLVertex] = []
        var reserved = false
        var triCount = 0
        var minV = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxV = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)

        while true {
            try checkCancellation()
            try s.skipSpace(sameLine: false)
            if s.i >= bytes.count { break }
            try s.expect("solid", sameLine: false)
            guard try s.skipLine() else { throw STLMeshError.truncatedData }
            while true {
                if (triCount & 511) == 0 { try checkCancellation() }
                try s.skipSpace(sameLine: false)
                if s.i >= bytes.count { throw STLMeshError.truncatedData }
                let kw = try s.token(sameLine: false)
                if s.matches(kw, "endsolid") {
                    _ = try s.skipLine()
                    break
                }
                guard s.matches(kw, "facet") else { throw STLMeshError.malformedData("Expected 'facet' or 'endsolid'.") }
                if !reserved {
                    reserved = true
                    vertices.reserveCapacity(min(max(16, bytes.count / 220), limits.maxTriangleCount) * 3)
                }
                triCount += 1
                if triCount > limits.maxTriangleCount {
                    throw STLMeshError.triangleLimitExceeded(actualCount: triCount, limitCount: limits.maxTriangleCount)
                }
                try s.expect("normal", sameLine: true)
                let n = try s.vec3()
                try s.expect("outer", sameLine: false)
                try s.expect("loop", sameLine: true)
                try s.expect("vertex", sameLine: false)
                let v0 = try s.vec3()
                try s.expect("vertex", sameLine: false)
                let v1 = try s.vec3()
                try s.expect("vertex", sameLine: false)
                let v2 = try s.vec3()
                try s.expect("endloop", sameLine: false)
                try s.expect("endfacet", sameLine: false)
                let unitN = resolveNormal(n, v0, v1, v2)
                includeTriangle(v0, v1, v2, min: &minV, max: &maxV)
                vertices.append(STLVertex(position: v0, normal: unitN))
                vertices.append(STLVertex(position: v1, normal: unitN))
                vertices.append(STLVertex(position: v2, normal: unitN))
            }
        }
        try checkCancellation()
        guard triCount > 0 else { throw STLMeshError.emptyMesh }
        return STLMesh(format: .ascii, vertices: vertices, bounds: try validatedBounds(min: minV, max: maxV))
    }

    private struct Scanner {
        let bytes: UnsafeRawBufferPointer
        var i = 0

        mutating func skipSpace(sameLine: Bool) throws {
            while i < bytes.count {
                if i & 0x7FFF == 0 { try Task.checkCancellation() }
                let b = bytes[i]
                if sameLine ? (b == 0x20 || b == 0x09) : isSpace(b) { i += 1 }
                else if isControl(b) { throw STLMeshError.malformedData("Invalid control byte.") }
                else { break }
            }
        }

        mutating func skipLine() throws -> Bool {
            while i < bytes.count {
                if i & 0x7FFF == 0 { try Task.checkCancellation() }
                let b = bytes[i]
                if b == 0x0A { i += 1; return true }
                if b == 0x0D {
                    i += 1
                    if i < bytes.count && bytes[i] == 0x0A { i += 1 }
                    return true
                }
                if isControl(b) { throw STLMeshError.malformedData("Invalid control byte.") }
                i += 1
            }
            return false
        }

        mutating func token(sameLine: Bool) throws -> Range<Int> {
            try skipSpace(sameLine: sameLine)
            guard i < bytes.count else { throw STLMeshError.truncatedData }
            if sameLine && (bytes[i] == 0x0A || bytes[i] == 0x0D) { throw STLMeshError.malformedData("Unexpected end of line.") }
            let start = i
            while i < bytes.count && !isSpace(bytes[i]) {
                if isControl(bytes[i]) { throw STLMeshError.malformedData("Invalid control byte.") }
                i += 1
                if i - start > maxTokenBytes { throw STLMeshError.malformedData("Token exceeds max length.") }
            }
            return start..<i
        }

        mutating func expect(_ literal: StaticString, sameLine: Bool) throws {
            guard matches(try token(sameLine: sameLine), literal) else { throw STLMeshError.malformedData("Expected '\(literal)'.") }
        }

        func matches(_ range: Range<Int>, _ literal: StaticString) -> Bool {
            guard range.count == literal.utf8CodeUnitCount else { return false }
            return literal.withUTF8Buffer { lit in (0..<lit.count).allSatisfy { lower(bytes[range.lowerBound + $0]) == lit[$0] } }
        }

        mutating func vec3() throws -> SIMD3<Float> { SIMD3(try float(), try float(), try float()) }

        mutating func float() throws -> Float {
            let r = try token(sameLine: true)
            var p = r.lowerBound
            if bytes[p] == 0x2B || bytes[p] == 0x2D { p += 1 }
            if p + 1 < r.upperBound && bytes[p] == 0x30 && (bytes[p + 1] == 0x78 || bytes[p + 1] == 0x58) {
                throw STLMeshError.malformedData("Hexadecimal floats are not valid.")
            }
            for k in r where bytes[k] < 0x21 || bytes[k] > 0x7E { throw STLMeshError.malformedData("Invalid numeric character.") }
            guard let v = Float(String(decoding: UnsafeRawBufferPointer(rebasing: bytes[r]), as: UTF8.self)) else {
                throw STLMeshError.malformedData("Invalid numeric literal.")
            }
            guard v.isFinite else { throw STLMeshError.nonFiniteValue }
            return v
        }
    }

    @inline(__always)
    private static func readVec3(_ base: UnsafeRawPointer, _ offset: Int) -> SIMD3<Float> {
        SIMD3(
            Float(bitPattern: UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))),
            Float(bitPattern: UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset + 4, as: UInt32.self))),
            Float(bitPattern: UInt32(littleEndian: base.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self)))
        )
    }

    @inline(__always)
    private static func includeTriangle(_ v0: SIMD3<Float>, _ v1: SIMD3<Float>, _ v2: SIMD3<Float>, min: inout SIMD3<Float>, max: inout SIMD3<Float>) {
        min = simd_min(min, simd_min(v0, simd_min(v1, v2)))
        max = simd_max(max, simd_max(v0, simd_max(v1, v2)))
    }

    @inline(__always) private static func isFiniteVec(_ v: SIMD3<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite }

    private static func validatedBounds(min: SIMD3<Float>, max: SIMD3<Float>) throws -> STLBounds {
        let b = STLBounds(min: min, max: max)
        guard isFiniteVec(b.size), isFiniteVec(b.center) else { throw STLMeshError.nonFiniteValue }
        return b
    }

    @inline(__always)
    private static func resolveNormal(_ n: SIMD3<Float>, _ v0: SIMD3<Float>, _ v1: SIMD3<Float>, _ v2: SIMD3<Float>) -> SIMD3<Float> {
        // Double keeps cross products finite even at the extremes of Float.
        // STL coordinates have no units, so a fixed area threshold would drop tiny models.
        let normal = SIMD3<Double>(n)
        if normal != .zero { return SIMD3<Float>(simd_normalize(normal)) }
        let origin = SIMD3<Double>(v0)
        let cross = simd_cross(SIMD3<Double>(v1) - origin, SIMD3<Double>(v2) - origin)
        if cross != .zero { return SIMD3<Float>(simd_normalize(cross)) }
        return SIMD3(0, 0, 1)
    }

    @inline(__always) private static func isSpace(_ b: UInt8) -> Bool { b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D }
    @inline(__always) private static func isControl(_ b: UInt8) -> Bool { b == 0x7F || (b < 0x20 && !isSpace(b)) }
    @inline(__always) private static func lower(_ b: UInt8) -> UInt8 { (b >= 0x41 && b <= 0x5A) ? b + 32 : b }
}
