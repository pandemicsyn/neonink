import Foundation

// MARK: - Limits

/// Configurable safety and pagination bounds for `MCPFeedbackService`.
public struct MCPFeedbackLimits: Equatable, Hashable, Sendable {
    public static let `default` = MCPFeedbackLimits()

    /// Maximum UTF-8 byte length of a relative document `path`.
    public let maxPathBytes: Int
    /// Maximum UTF-8 byte length of an agent reply `body`.
    public let maxReplyBodyBytes: Int
    /// Default number of threads returned per page when `limit` is omitted.
    public let defaultThreadsLimit: Int
    /// Maximum number of threads allowed per page.
    public let maxThreadsLimit: Int
    /// Maximum pagination `offset` allowed.
    public let maxOffset: Int
    /// Default maximum number of messages returned per thread.
    public let defaultMessagesPerThread: Int
    /// Hard upper bound on messages returned per thread.
    public let maxMessagesPerThread: Int
    /// Maximum UTF-8 byte length of each returned anchor `quote` before safe truncation.
    public let maxQuoteBytes: Int
    /// Maximum UTF-8 byte length of each returned message `body` before safe truncation.
    public let maxMessageBodyBytes: Int

    public init(
        maxPathBytes: Int = MCPInputLimits.default.maxPathBytes,
        maxReplyBodyBytes: Int = MCPInputLimits.defaultMaxReplyBodyBytes,
        defaultThreadsLimit: Int = MCPInputLimits.defaultCommentsLimit,
        maxThreadsLimit: Int = MCPInputLimits.defaultMaxCommentsLimit,
        maxOffset: Int = MCPInputLimits.default.maxListOffset,
        defaultMessagesPerThread: Int = MCPInputLimits.defaultMessagesPerThread,
        maxMessagesPerThread: Int = MCPInputLimits.defaultMaxMessagesPerThread,
        maxQuoteBytes: Int = 4 * 1024,
        maxMessageBodyBytes: Int = 32 * 1024
    ) {
        let boundedMaxThreads = max(1, maxThreadsLimit)
        let boundedMaxMessages = max(1, maxMessagesPerThread)

        self.maxPathBytes = max(64, maxPathBytes)
        self.maxReplyBodyBytes = max(1, maxReplyBodyBytes)
        self.defaultThreadsLimit = min(max(1, defaultThreadsLimit), boundedMaxThreads)
        self.maxThreadsLimit = boundedMaxThreads
        self.maxOffset = max(0, maxOffset)
        self.defaultMessagesPerThread = min(max(1, defaultMessagesPerThread), boundedMaxMessages)
        self.maxMessagesPerThread = boundedMaxMessages
        self.maxQuoteBytes = max(64, maxQuoteBytes)
        self.maxMessageBodyBytes = max(64, maxMessageBodyBytes)
    }

    public init(
        inputLimits: MCPInputLimits,
        maxQuoteBytes: Int = 4 * 1024,
        maxMessageBodyBytes: Int = 32 * 1024
    ) {
        self.init(
            maxPathBytes: inputLimits.maxPathBytes,
            maxReplyBodyBytes: inputLimits.maxReplyBodyBytes,
            defaultThreadsLimit: inputLimits.defaultCommentsPageLimit,
            maxThreadsLimit: inputLimits.maxCommentsLimit,
            maxOffset: inputLimits.maxListOffset,
            defaultMessagesPerThread: inputLimits.defaultMessagesPerThreadLimit,
            maxMessagesPerThread: inputLimits.maxMessagesPerThread,
            maxQuoteBytes: maxQuoteBytes,
            maxMessageBodyBytes: maxMessageBodyBytes
        )
    }
}

// MARK: - Shared Feedback Wire DTOs

/// Canonical wire author for shared comment messages.
public enum MCPFeedbackAuthor: String, Codable, Equatable, Hashable, Sendable {
    case human
    case agent
}

/// Strictly bounded anchor metadata exposed for a shared comment thread.
///
/// Intentionally exposes only the explicitly shared `quote` and `anchored_revision`.
/// Implicit surrounding context, prefix/suffix strings, UTF-16 ranges, private notes,
/// drafts, and approval state are never included.
public struct MCPFeedbackAnchor: Codable, Equatable, Hashable, Sendable {
    public let quote: String
    public let anchoredRevision: String

    public init(quote: String, anchoredRevision: String) {
        self.quote = quote
        self.anchoredRevision = anchoredRevision
    }

    private enum CodingKeys: String, CodingKey {
        case quote
        case anchoredRevision = "anchored_revision"
    }
}

/// A single message inside an explicitly shared comment thread.
public struct MCPFeedbackMessage: Equatable, Hashable, Sendable {
    public let messageID: UUID
    public let author: MCPFeedbackAuthor
    public let body: String
    public let createdAt: Date

    public init(
        messageID: UUID,
        author: MCPFeedbackAuthor,
        body: String,
        createdAt: Date
    ) {
        self.messageID = messageID
        self.author = author
        self.body = body
        self.createdAt = createdAt
    }
}

extension MCPFeedbackMessage: Codable {
    private enum CodingKeys: String, CodingKey {
        case messageID = "message_id"
        case author
        case body
        case createdAt = "created_at"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.messageID = try decodeCanonicalUUID(from: container, forKey: .messageID)
        self.author = try container.decode(MCPFeedbackAuthor.self, forKey: .author)
        self.body = try container.decode(String.self, forKey: .body)
        self.createdAt = try container.decode(Date.self, forKey: .createdAt)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(messageID), forKey: .messageID)
        try container.encode(author, forKey: .author)
        try container.encode(body, forKey: .body)
        try container.encode(createdAt, forKey: .createdAt)
    }
}

/// An explicitly shared comment thread bound to a single canonical document.
public struct MCPFeedbackThread: Equatable, Hashable, Sendable {
    public let threadID: UUID
    public let anchor: MCPFeedbackAnchor
    public let isResolved: Bool
    public let messages: [MCPFeedbackMessage]
    public let messageCount: Int
    public let messagesTruncated: Bool

    public init(
        threadID: UUID,
        anchor: MCPFeedbackAnchor,
        isResolved: Bool,
        messages: [MCPFeedbackMessage],
        messageCount: Int,
        messagesTruncated: Bool
    ) {
        self.threadID = threadID
        self.anchor = anchor
        self.isResolved = isResolved
        self.messages = messages
        self.messageCount = messageCount
        self.messagesTruncated = messagesTruncated
    }
}

extension MCPFeedbackThread: Codable {
    private enum CodingKeys: String, CodingKey {
        case threadID = "thread_id"
        case anchor
        case isResolved = "is_resolved"
        case messages
        case messageCount = "message_count"
        case messagesTruncated = "messages_truncated"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.threadID = try decodeCanonicalUUID(from: container, forKey: .threadID)
        self.anchor = try container.decode(MCPFeedbackAnchor.self, forKey: .anchor)
        self.isResolved = try container.decode(Bool.self, forKey: .isResolved)
        self.messages = try container.decode([MCPFeedbackMessage].self, forKey: .messages)
        self.messageCount = try container.decode(Int.self, forKey: .messageCount)
        self.messagesTruncated = try container.decode(Bool.self, forKey: .messagesTruncated)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(threadID), forKey: .threadID)
        try container.encode(anchor, forKey: .anchor)
        try container.encode(isResolved, forKey: .isResolved)
        try container.encode(messages, forKey: .messages)
        try container.encode(messageCount, forKey: .messageCount)
        try container.encode(messagesTruncated, forKey: .messagesTruncated)
    }
}

// MARK: - get_comments Request & Response

public struct MCPGetCommentsRequest: Equatable, Hashable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let includeResolved: Bool
    public let limit: Int
    public let offset: Int
    public let maxMessagesPerThread: Int?

    public init(
        libraryID: UUID,
        path: String,
        includeResolved: Bool = true,
        limit: Int = MCPFeedbackLimits.default.defaultThreadsLimit,
        offset: Int = 0,
        maxMessagesPerThread: Int? = nil
    ) {
        self.libraryID = libraryID
        self.path = path
        self.includeResolved = includeResolved
        self.limit = limit
        self.offset = offset
        self.maxMessagesPerThread = maxMessagesPerThread
    }
}

extension MCPGetCommentsRequest: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case includeResolved = "include_resolved"
        case limit
        case offset
        case maxMessagesPerThread = "max_messages_per_thread"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.includeResolved = try container.decodeIfPresent(Bool.self, forKey: .includeResolved) ?? true
        self.limit = try container.decodeIfPresent(Int.self, forKey: .limit)
            ?? MCPFeedbackLimits.default.defaultThreadsLimit
        self.offset = try container.decodeIfPresent(Int.self, forKey: .offset) ?? 0
        self.maxMessagesPerThread = try container.decodeIfPresent(Int.self, forKey: .maxMessagesPerThread)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(includeResolved, forKey: .includeResolved)
        try container.encode(limit, forKey: .limit)
        try container.encode(offset, forKey: .offset)
        try container.encodeIfPresent(maxMessagesPerThread, forKey: .maxMessagesPerThread)
    }
}

public struct MCPGetCommentsResponse: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let format: DocumentFormat
    public let revision: String
    public let threads: [MCPFeedbackThread]
    public let totalCount: Int
    public let limit: Int
    public let offset: Int
    public let hasMore: Bool
    public let truncated: Bool

    public init(
        libraryID: UUID,
        path: String,
        format: DocumentFormat,
        revision: String,
        threads: [MCPFeedbackThread],
        totalCount: Int,
        limit: Int,
        offset: Int,
        hasMore: Bool,
        truncated: Bool
    ) {
        self.libraryID = libraryID
        self.path = path
        self.format = format
        self.revision = revision
        self.threads = threads
        self.totalCount = totalCount
        self.limit = limit
        self.offset = offset
        self.hasMore = hasMore
        self.truncated = truncated
    }
}

extension MCPGetCommentsResponse: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case format
        case revision
        case threads
        case totalCount = "total_count"
        case limit
        case offset
        case hasMore = "has_more"
        case truncated
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.format = try container.decode(DocumentFormat.self, forKey: .format)
        self.revision = try container.decode(String.self, forKey: .revision)
        self.threads = try container.decode([MCPFeedbackThread].self, forKey: .threads)
        self.totalCount = try container.decode(Int.self, forKey: .totalCount)
        self.limit = try container.decode(Int.self, forKey: .limit)
        self.offset = try container.decode(Int.self, forKey: .offset)
        self.hasMore = try container.decode(Bool.self, forKey: .hasMore)
        self.truncated = try container.decode(Bool.self, forKey: .truncated)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(format, forKey: .format)
        try container.encode(revision, forKey: .revision)
        try container.encode(threads, forKey: .threads)
        try container.encode(totalCount, forKey: .totalCount)
        try container.encode(limit, forKey: .limit)
        try container.encode(offset, forKey: .offset)
        try container.encode(hasMore, forKey: .hasMore)
        try container.encode(truncated, forKey: .truncated)
    }
}

// MARK: - reply_to_comment Request & Response

public struct MCPReplyToCommentRequest: Equatable, Hashable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let expectedRevision: String
    public let threadID: UUID
    public let body: String

    public init(
        libraryID: UUID,
        path: String,
        expectedRevision: String,
        threadID: UUID,
        body: String
    ) {
        self.libraryID = libraryID
        self.path = path
        self.expectedRevision = expectedRevision
        self.threadID = threadID
        self.body = body
    }
}

extension MCPReplyToCommentRequest: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case expectedRevision = "expected_revision"
        case threadID = "thread_id"
        case body
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.expectedRevision = try container.decode(String.self, forKey: .expectedRevision)
        self.threadID = try decodeCanonicalUUID(from: container, forKey: .threadID)
        self.body = try container.decode(String.self, forKey: .body)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(expectedRevision, forKey: .expectedRevision)
        try container.encode(encodeCanonicalUUID(threadID), forKey: .threadID)
        try container.encode(body, forKey: .body)
    }
}

public struct MCPReplyToCommentResponse: Equatable, Sendable {
    public let libraryID: UUID
    public let path: String
    public let format: DocumentFormat
    public let revision: String
    public let thread: MCPFeedbackThread
    public let reply: MCPFeedbackMessage
    public let truncated: Bool

    public init(
        libraryID: UUID,
        path: String,
        format: DocumentFormat,
        revision: String,
        thread: MCPFeedbackThread,
        reply: MCPFeedbackMessage,
        truncated: Bool = false
    ) {
        self.libraryID = libraryID
        self.path = path
        self.format = format
        self.revision = revision
        self.thread = thread
        self.reply = reply
        self.truncated = truncated
    }
}

extension MCPReplyToCommentResponse: Codable {
    private enum CodingKeys: String, CodingKey {
        case libraryID = "library_id"
        case path
        case format
        case revision
        case thread
        case reply
        case truncated
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.libraryID = try decodeCanonicalUUID(from: container, forKey: .libraryID)
        self.path = try container.decode(String.self, forKey: .path)
        self.format = try container.decode(DocumentFormat.self, forKey: .format)
        self.revision = try container.decode(String.self, forKey: .revision)
        self.thread = try container.decode(MCPFeedbackThread.self, forKey: .thread)
        self.reply = try container.decode(MCPFeedbackMessage.self, forKey: .reply)
        self.truncated = try container.decodeIfPresent(Bool.self, forKey: .truncated) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(encodeCanonicalUUID(libraryID), forKey: .libraryID)
        try container.encode(path, forKey: .path)
        try container.encode(format, forKey: .format)
        try container.encode(revision, forKey: .revision)
        try container.encode(thread, forKey: .thread)
        try container.encode(reply, forKey: .reply)
        try container.encode(truncated, forKey: .truncated)
    }
}

// MARK: - Non-Leaky Errors

/// Fail-closed, sanitized domain errors produced by `MCPFeedbackService`.
///
/// Descriptions and wire translations never expose host filesystem paths, private library names,
/// private notes, drafts, approval state, or cross-document/cross-library thread existence.
public enum MCPFeedbackError: Error, LocalizedError, Equatable, Sendable {
    case accessDenied
    case writeAccessRequired
    case accessConfigurationUnavailable
    case invalidArguments(reason: String)
    case invalidPath(reason: String)
    case excludedPath(path: String)
    case symlinkNotAllowed(path: String)
    case notRegularFile(path: String)
    case unsupportedFormat(path: String)
    case documentNotFound(path: String)
    case threadNotFound(threadID: UUID)
    case threadCapacityExceeded(limit: Int)
    case staleRevision(expectedRevision: String, currentRevision: String)
    case payloadTooLarge(reason: String)
    case documentUnreadable
    case storageUnavailable

    public var code: MCPToolErrorCode {
        switch self {
        case .accessDenied:
            return .accessDenied
        case .writeAccessRequired:
            return .writeAccessRequired
        case .accessConfigurationUnavailable, .documentUnreadable, .storageUnavailable:
            return .internalError
        case .invalidArguments:
            return .invalidArguments
        case .invalidPath, .excludedPath, .symlinkNotAllowed, .notRegularFile:
            return .invalidPath
        case .unsupportedFormat:
            return .unsupportedFormat
        case .documentNotFound, .threadNotFound:
            return .notFound
        case .staleRevision:
            return .conflict
        case .threadCapacityExceeded, .payloadTooLarge:
            return .payloadTooLarge
        }
    }

    public var errorDescription: String? {
        switch self {
        case .accessDenied:
            return "Library is not available or not shared with MCP."
        case .writeAccessRequired:
            return "Read and write access is required for this operation."
        case .accessConfigurationUnavailable:
            return "Library access configuration is unavailable."
        case .invalidArguments(let reason):
            return reason
        case .invalidPath(let reason):
            return "Invalid relative path: \(reason)"
        case .excludedPath(let path):
            return "Path is excluded by library rules: \(path)"
        case .symlinkNotAllowed(let path):
            return "Symbolic links are not allowed: \(path)"
        case .notRegularFile(let path):
            return "Target is not a regular file: \(path)"
        case .unsupportedFormat(let path):
            return "Only Markdown and HTML documents are supported: \(path)"
        case .documentNotFound(let path):
            return "Document not found: \(path)"
        case .threadNotFound(let threadID):
            return "Shared comment thread not found: \(threadID.uuidString.lowercased())"
        case .threadCapacityExceeded(let limit):
            return "Shared comment thread has reached the maximum of \(limit) messages."
        case .staleRevision:
            return "Document revision does not match expected_revision. Reread the current revision before replying."
        case .payloadTooLarge(let reason):
            return reason
        case .documentUnreadable:
            return "Document could not be read."
        case .storageUnavailable:
            return "Shared comments are currently unavailable."
        }
    }

    /// Converts this domain error into a sanitized wire-ready `MCPToolExecutionError`.
    public var toolExecutionError: MCPToolExecutionError {
        switch self {
        case .staleRevision(_, let currentRevision):
            return MCPToolExecutionError(
                code: code,
                message: errorDescription ?? "Document revision mismatch.",
                currentRevision: currentRevision
            )
        default:
            return MCPToolExecutionError(
                code: code,
                message: errorDescription ?? "Feedback operation failed."
            )
        }
    }
}
