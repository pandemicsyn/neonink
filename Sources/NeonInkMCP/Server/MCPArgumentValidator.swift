import Foundation
import MCP
import NeonInkCore

extension MCPArgumentValidator {
    /// The arguments object counts as the first container. Standalone SDK servers
    /// receive decoded values without the HTTP router's raw JSON depth check.
    static func validateTree(_ arguments: [String: MCP.Value], maxDepth: Int) throws {
        func visit(_ value: MCP.Value, depth: Int) throws {
            switch value {
            case .object(let fields):
                guard depth < maxDepth else { throw depthError }
                for child in fields.values { try visit(child, depth: depth + 1) }
            case .array(let elements):
                guard depth < maxDepth else { throw depthError }
                for child in elements { try visit(child, depth: depth + 1) }
            case .double(let number) where !number.isFinite:
                throw MCPArgumentValidationError("Argument must not contain non-finite floating-point values.")
            default:
                break
            }
        }

        var depthError: MCPArgumentValidationError {
            MCPArgumentValidationError("JSON nesting depth exceeds maximum limit of \(maxDepth).")
        }
        for value in arguments.values { try visit(value, depth: 1) }
    }

    static func validateAllowedKeys(
        _ arguments: [String: MCP.Value],
        allowed: Set<String>
    ) throws {
        let unknown = arguments.keys.filter { !allowed.contains($0) }.sorted()
        if let first = unknown.first {
            throw MCPArgumentValidationError("Unknown argument: '\(first)'.")
        }
    }

    static func requiredUUID(
        _ key: String,
        in arguments: [String: MCP.Value]
    ) throws -> UUID {
        guard let raw = arguments[key] else {
            throw MCPArgumentValidationError("Missing required argument '\(key)'.")
        }
        guard case .string(let stringValue) = raw,
              let uuid = UUID(uuidString: stringValue) else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a valid UUID string.")
        }
        return uuid
    }

    static func optionalUUID(
        _ key: String,
        in arguments: [String: MCP.Value]
    ) throws -> UUID? {
        guard let raw = arguments[key], raw != .null else {
            return nil
        }
        guard case .string(let stringValue) = raw,
              let uuid = UUID(uuidString: stringValue) else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a valid UUID string.")
        }
        return uuid
    }

    static func requiredRevision(
        _ key: String,
        in arguments: [String: MCP.Value]
    ) throws -> String {
        guard let raw = arguments[key] else {
            throw MCPArgumentValidationError("Missing required argument '\(key)'.")
        }
        guard case .string(let value) = raw, DocumentRevisionHasher.isValidRevision(value) else {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must be a lowercase 64-character SHA-256 hex digest."
            )
        }
        return value
    }

    static func requiredNonEmptyString(
        _ key: String,
        in arguments: [String: MCP.Value],
        maxBytes: Int,
        trimCheck: Bool = true
    ) throws -> String {
        guard let raw = arguments[key] else {
            throw MCPArgumentValidationError("Missing required argument '\(key)'.")
        }
        guard case .string(let value) = raw else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a string.")
        }
        return try validateNonEmptyString(value, key: key, maxBytes: maxBytes, trimCheck: trimCheck)
    }

    static func requiredContent(
        _ key: String,
        in arguments: [String: MCP.Value],
        maxBytes: Int
    ) throws -> String {
        guard let raw = arguments[key] else {
            throw MCPArgumentValidationError("Missing required argument '\(key)'.")
        }
        guard case .string(let value) = raw else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a string.")
        }
        if value.utf8.contains(0) {
            throw MCPArgumentValidationError("Argument '\(key)' must not contain NUL bytes.")
        }
        if value.utf8.count > maxBytes {
            throw MCPArgumentValidationError(
                "Argument '\(key)' exceeds maximum size of \(maxBytes) UTF-8 bytes.",
                code: .payloadTooLarge
            )
        }
        return value
    }

    static func requiredDocumentPath(
        _ key: String,
        in arguments: [String: MCP.Value],
        allowedFormats: MCPAllowedFormats,
        maxBytes: Int
    ) throws -> String {
        guard let raw = arguments[key] else {
            throw MCPArgumentValidationError("Missing required argument '\(key)'.")
        }
        guard case .string(let value) = raw else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a string.")
        }
        return try validateDocumentPath(
            value,
            key: key,
            allowedFormats: allowedFormats,
            maxBytes: maxBytes
        )
    }

    static func optionalPathPrefix(
        _ key: String,
        in arguments: [String: MCP.Value],
        maxBytes: Int
    ) throws -> String? {
        guard let raw = arguments[key], raw != .null else {
            return nil
        }
        guard case .string(let value) = raw else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a string.")
        }
        if value.utf8.count > maxBytes {
            throw MCPArgumentValidationError(
                "Argument '\(key)' exceeds maximum size of \(maxBytes) UTF-8 bytes.",
                code: .payloadTooLarge
            )
        }
        if value.isEmpty {
            return nil
        }
        try validateRelativePath(value, allowTrailingSlash: true, key: key)
        var normalized = value
        while normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        return normalized.isEmpty ? nil : normalized
    }

    static func optionalFormat(
        _ key: String,
        in arguments: [String: MCP.Value]
    ) throws -> DocumentFormat? {
        guard let raw = arguments[key], raw != .null else {
            return nil
        }
        guard case .string(let value) = raw,
              let format = DocumentFormat(rawValue: value) else {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must be 'markdown' or 'html'."
            )
        }
        return format
    }

    static func optionalBool(
        _ key: String,
        in arguments: [String: MCP.Value],
        default defaultValue: Bool
    ) throws -> Bool {
        guard let raw = arguments[key], raw != .null else {
            return defaultValue
        }
        guard case .bool(let value) = raw else {
            throw MCPArgumentValidationError("Argument '\(key)' must be a boolean.")
        }
        return value
    }

    static func optionalBoundedInt(
        _ key: String,
        in arguments: [String: MCP.Value],
        default defaultValue: Int,
        range: ClosedRange<Int>
    ) throws -> Int {
        try optionalNilableBoundedInt(key, in: arguments, range: range) ?? defaultValue
    }

    static func optionalNilableBoundedInt(
        _ key: String,
        in arguments: [String: MCP.Value],
        range: ClosedRange<Int>
    ) throws -> Int? {
        guard let raw = arguments[key], raw != .null else {
            return nil
        }
        guard case .int(let intValue) = raw,
              range.contains(intValue) else {
            throw MCPArgumentValidationError(
                "Argument '\(key)' must be an integer between \(range.lowerBound) and \(range.upperBound)."
            )
        }
        return intValue
    }

    private static let allowedReviewMetadataKeys: Set<String> = [
        "title",
        "message",
        "agent",
        "session"
    ]

    private static let allowedReviewSessionKeys: Set<String> = [
        "provider",
        "id"
    ]

    /// Validates an optional top-level tool argument `meta` object (`title`, `message`, `agent`,
    /// and nested `session` with provider and id). Enforces strict key allowlists, field
    /// types, NUL-byte rejection, and UTF-8 byte limits, then delegates normalization/sanitization
    /// to `ReviewSubmissionMetadata` and `ReviewSessionReference`. Never opens URLs or echoes values.
    static func optionalReviewMetadata(
        _ key: String,
        in arguments: [String: MCP.Value],
        limits: MCPInputLimits = .default
    ) throws -> ReviewSubmissionMetadata? {
        guard let raw = arguments[key], raw != .null else {
            return nil
        }
        guard case .object(let metaObject) = raw else {
            throw MCPArgumentValidationError("Argument '\(key)' must be an object.")
        }

        let unknownMetaKeys = metaObject.keys.filter { !allowedReviewMetadataKeys.contains($0) }.sorted()
        if let firstUnknown = unknownMetaKeys.first {
            throw MCPArgumentValidationError("Unknown argument: '\(key).\(firstUnknown)'.")
        }

        let title = try optionalMetadataString(
            "title",
            qualifiedKey: "\(key).title",
            in: metaObject,
            maxBytes: limits.maxMetaTitleBytes
        )
        let message = try optionalMetadataString(
            "message",
            qualifiedKey: "\(key).message",
            in: metaObject,
            maxBytes: limits.maxMetaMessageBytes
        )
        let agent = try optionalMetadataString(
            "agent",
            qualifiedKey: "\(key).agent",
            in: metaObject,
            maxBytes: limits.maxMetaAgentBytes
        )

        let session: ReviewSessionReference?
        if let rawSession = metaObject["session"], rawSession != .null {
            guard case .object(let sessionObject) = rawSession else {
                throw MCPArgumentValidationError("Argument '\(key).session' must be an object.")
            }

            let unknownSessionKeys = sessionObject.keys.filter { !allowedReviewSessionKeys.contains($0) }.sorted()
            if let firstUnknown = unknownSessionKeys.first {
                throw MCPArgumentValidationError("Unknown argument: '\(key).session.\(firstUnknown)'.")
            }

            let provider = try optionalMetadataString(
                "provider",
                qualifiedKey: "\(key).session.provider",
                in: sessionObject,
                maxBytes: limits.maxMetaSessionProviderBytes
            )
            let id = try optionalMetadataString(
                "id",
                qualifiedKey: "\(key).session.id",
                in: sessionObject,
                maxBytes: limits.maxMetaSessionIDBytes
            )
            guard let provider, let id, let reference = ReviewSessionReference(provider: provider, id: id) else {
                throw MCPArgumentValidationError("Supply both a valid provider and ID in '\(key).session', or omit the session.")
            }
            session = reference
        } else {
            session = nil
        }

        let metadata = ReviewSubmissionMetadata(
            title: title,
            message: message,
            agent: agent,
            session: session
        )
        return metadata.isEmpty ? nil : metadata
    }

    private static func optionalMetadataString(
        _ key: String,
        qualifiedKey: String,
        in object: [String: MCP.Value],
        maxBytes: Int
    ) throws -> String? {
        guard let raw = object[key], raw != .null else {
            return nil
        }
        guard case .string(let value) = raw else {
            throw MCPArgumentValidationError("Argument '\(qualifiedKey)' must be a string.")
        }
        if value.utf8.contains(0) {
            throw MCPArgumentValidationError("Argument '\(qualifiedKey)' must not contain NUL bytes.")
        }
        if value.utf8.count > maxBytes {
            throw MCPArgumentValidationError(
                "Argument '\(qualifiedKey)' exceeds maximum size of \(maxBytes) UTF-8 bytes.",
                code: .payloadTooLarge
            )
        }
        return value
    }
}
