import Foundation

/// A strictly typed, `Sendable` representation of an arbitrary JSON value used for
/// MCP protocol envelopes, JSON Schema tool definitions, and structured content.
public enum MCPJSONValue: Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([MCPJSONValue])
    case object([String: MCPJSONValue])

    public var boolValue: Bool? {
        guard case .bool(let value) = self else { return nil }
        return value
    }

    public var intValue: Int64? {
        guard case .int(let value) = self else { return nil }
        return value
    }

    public var stringValue: String? {
        guard case .string(let value) = self else { return nil }
        return value
    }

    public var arrayValue: [MCPJSONValue]? {
        guard case .array(let value) = self else { return nil }
        return value
    }

    public var objectValue: [String: MCPJSONValue]? {
        guard case .object(let value) = self else { return nil }
        return value
    }

    /// Computes the maximum nesting depth of arrays and objects in this value.
    public func nestingDepth() -> Int {
        switch self {
        case .null, .bool, .int, .double, .string:
            return 0
        case .array(let elements):
            var deepest = 0
            for element in elements {
                deepest = max(deepest, element.nestingDepth())
            }
            return 1 + deepest
        case .object(let dictionary):
            var deepest = 0
            for value in dictionary.values {
                deepest = max(deepest, value.nestingDepth())
            }
            return 1 + deepest
        }
    }
}

extension MCPJSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolValue = try? container.decode(Bool.self) {
            self = .bool(boolValue)
        } else if let intValue = try? container.decode(Int64.self) {
            self = .int(intValue)
        } else if let doubleValue = try? container.decode(Double.self) {
            guard doubleValue.isFinite else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Non-finite floating-point JSON number is not supported."
                )
            }
            self = .double(doubleValue)
        } else if let stringValue = try? container.decode(String.self) {
            self = .string(stringValue)
        } else if let arrayValue = try? container.decode([MCPJSONValue].self) {
            self = .array(arrayValue)
        } else if let objectValue = try? container.decode([String: MCPJSONValue].self) {
            self = .object(objectValue)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value."
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .int(let value):
            try container.encode(value)
        case .double(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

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

    /// Encodes a value into compact, single-line, deterministic UTF-8 JSON suitable for stdio framing.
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

    /// Converts an `Encodable` value into an `MCPJSONValue` tree.
    public static func toJSONValue(_ value: some Encodable) throws -> MCPJSONValue {
        let data = try encodeCompact(value)
        return try JSONDecoder().decode(MCPJSONValue.self, from: data)
    }

    /// Decodes a UTF-8 JSON buffer into `MCPJSONValue` after enforcing a nesting depth limit.
    public static func decodeValue(from data: Data, maxDepth: Int) throws -> MCPJSONValue {
        try validateDepth(in: data, maxDepth: maxDepth)
        return try JSONDecoder().decode(MCPJSONValue.self, from: data)
    }
}
