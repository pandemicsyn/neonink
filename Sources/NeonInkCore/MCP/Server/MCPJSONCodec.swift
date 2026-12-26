import Foundation

public enum MCPJSONDepthError: Error, Equatable, Sendable {
    case depthExceeded(limit: Int)
}

public enum MCPJSONCodec {
    /// Inspects raw UTF-8 JSON bytes and rejects container nesting deeper than `maxDepth`
    /// before decoding into recursive Swift structures.
    public static func validateDepth(in data: Data, maxDepth: Int) throws {
        let limit = max(1, maxDepth)
        var depth = 0
        var inString = false
        var escaped = false

        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C { // '\'
                    escaped = true
                } else if byte == 0x22 { // '"'
                    inString = false
                }
                continue
            }

            switch byte {
            case 0x22: // '"'
                inString = true
            case 0x7B, 0x5B: // '{' or '['
                depth += 1
                if depth > limit {
                    throw MCPJSONDepthError.depthExceeded(limit: limit)
                }
            case 0x7D, 0x5D: // '}' or ']'
                if depth > 0 {
                    depth -= 1
                }
            default:
                break
            }
        }
    }

    /// Encodes a value into compact, single-line, deterministic UTF-8 JSON.
    public static func encodeCompact(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(value)
    }

    /// Encodes a value into a deterministic compact JSON string.
    public static func encodeCompactString(_ value: some Encodable) throws -> String {
        let data = try encodeCompact(value)
        guard let string = String(data: data, encoding: .utf8) else {
            throw EncodingError.invalidValue(
                value,
                EncodingError.Context(
                    codingPath: [],
                    debugDescription: "Encoded JSON was not valid UTF-8."
                )
            )
        }
        return string
    }
}
