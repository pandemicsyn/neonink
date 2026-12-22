import Foundation
import simd

/// Wire encoding detected when decoding an STL mesh.
public enum STLFormat: String, Sendable {
    case binary
    case ascii
}

/// Packed 24-byte vertex (float3 position + float3 unit normal) matching Metal's
/// `MTLVertexFormat.float3` at offsets 0 and 12 (stride 24). Coordinates are unitless.
public struct STLVertex: Equatable, Hashable, Sendable {
    public static let byteStride = 24
    public static let positionByteOffset = 0
    public static let normalByteOffset = 12

    public let px, py, pz: Float
    public let nx, ny, nz: Float

    public var position: SIMD3<Float> { SIMD3(px, py, pz) }
    public var normal: SIMD3<Float> { SIMD3(nx, ny, nz) }

    public init(position: SIMD3<Float>, normal: SIMD3<Float>) {
        self.px = position.x
        self.py = position.y
        self.pz = position.z
        self.nx = normal.x
        self.ny = normal.y
        self.nz = normal.z
    }
}

/// Axis-aligned bounding box in unitless model coordinates.
public struct STLBounds: Equatable, Hashable, Sendable {
    public let min: SIMD3<Float>
    public let max: SIMD3<Float>

    public init(min: SIMD3<Float>, max: SIMD3<Float>) {
        self.min = min
        self.max = max
    }

    public var size: SIMD3<Float> {
        max - min
    }

    public var center: SIMD3<Float> {
        SIMD3<Float>((SIMD3<Double>(min) + SIMD3<Double>(max)) * 0.5)
    }

    public var maxExtent: Float {
        size.max()
    }
}

/// Immutable CPU mesh decoded from an STL payload, ready for Metal buffer upload.
public struct STLMesh: Equatable, Sendable {
    public let format: STLFormat
    public let vertices: [STLVertex]
    public let bounds: STLBounds

    public var triangleCount: Int { vertices.count / 3 }
    public var vertexCount: Int { vertices.count }
    public var vertexBufferByteCount: Int { vertices.count * STLVertex.byteStride }

    public init(format: STLFormat, vertices: [STLVertex], bounds: STLBounds) {
        self.format = format
        self.vertices = vertices
        self.bounds = bounds
    }
}

/// Byte and triangle budgets enforced during STL loading and decoding.
public struct STLMeshLimits: Equatable, Hashable, Sendable {
    public static let defaultMaxFileBytes = 64 * 1024 * 1024
    public static let defaultMaxTriangleCount = 2_000_000
    public static let `default` = STLMeshLimits()

    public let maxFileBytes: Int
    public let maxTriangleCount: Int

    public init(maxFileBytes: Int = defaultMaxFileBytes, maxTriangleCount: Int = defaultMaxTriangleCount) {
        self.maxFileBytes = max(0, maxFileBytes)
        self.maxTriangleCount = max(0, maxTriangleCount)
    }
}

/// Errors produced while decoding or loading STL files.
///
/// `fileTooLarge(actualBytes:limitBytes:)` and `triangleLimitExceeded(actualCount:limitCount:)`
/// report a verified lower bound when streaming reads or ASCII decoding stop as soon as a limit is exceeded.
public enum STLMeshError: Error, LocalizedError, Equatable, Sendable {
    case emptyInput, emptyMesh, truncatedData, malformedData(String), nonFiniteValue
    case fileTooLarge(actualBytes: Int64, limitBytes: Int)
    case triangleLimitExceeded(actualCount: Int, limitCount: Int)
    case invalidPath(String), pathTraversal(String), unsupportedFileType(String)
    case excludedPath(String), symlinkNotAllowed(String), notRegularFile(String), fileNotFound(String)
    case libraryUnavailable(libraryID: UUID), rootIdentityMismatch(libraryID: UUID), ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .emptyInput: return "STL input is empty."
        case .emptyMesh: return "STL mesh contains no triangles."
        case .truncatedData: return "STL data ended unexpectedly."
        case .malformedData(let detail): return "Malformed STL data: \(detail)"
        case .nonFiniteValue: return "STL mesh contains non-finite coordinates or normals."
        case .fileTooLarge(let actual, let limit): return "STL file exceeds the \(limit)-byte limit (at least \(actual) bytes)."
        case .triangleLimitExceeded(let actual, let limit): return "This 3D model has too many triangles to preview. It has at least \(actual) triangles. The limit is \(limit)."
        case .invalidPath(let reason): return "Invalid STL path: \(reason)"
        case .pathTraversal(let path): return "Path escapes the allowed location: \(path)"
        case .unsupportedFileType(let path): return "Unsupported file type: \(path)"
        case .excludedPath(let path): return "STL file is excluded by library rules: \(path)"
        case .symlinkNotAllowed(let path): return "Symbolic links are not allowed in the file or folder path: \(path)"
        case .notRegularFile(let path): return "Target is not a regular file: \(path)"
        case .fileNotFound(let path): return "STL file was not found: \(path)"
        case .libraryUnavailable: return "The library is unavailable. Reconnect it to open this model."
        case .rootIdentityMismatch: return "The library folder has changed. Reconnect it before opening this model."
        case .ioFailure(let detail): return "Could not read STL file: \(detail)"
        }
    }
}
