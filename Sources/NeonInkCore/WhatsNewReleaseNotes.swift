import Foundation
import MarkdownKit

/// Structured semver / beta version key for comparing releases and formatting labels.
public struct ReleaseVersion: Comparable, Equatable, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let stage: String?
    public let stageNumber: Int?

    public init?(parsing raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pattern = #"^v?(\d+)\.(\d+)(?:\.(\d+))?(?:[-\s]+(alpha|beta|rc)[\s.-]*(\d+))?(?:\b|$)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(
                  in: trimmed,
                  range: NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
              ) else {
            return nil
        }

        func group(_ index: Int) -> String? {
            let range = match.range(at: index)
            guard range.location != NSNotFound,
                  let swiftRange = Range(range, in: trimmed) else {
                return nil
            }
            return String(trimmed[swiftRange])
        }

        guard let majorText = group(1), let major = Int(majorText),
              let minorText = group(2), let minor = Int(minorText) else {
            return nil
        }
        guard let patch = Int(group(3) ?? "0") else { return nil }
        let stage = group(4)?.lowercased()
        let stageNumber = group(5).flatMap(Int.init)
        guard stage == nil || stageNumber != nil else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
        self.stage = stage
        self.stageNumber = stageNumber
    }

    private var stageRank: Int {
        switch stage {
        case nil: return 3
        case "rc": return 2
        case "beta": return 1
        case "alpha": return 0
        default: return -1
        }
    }

    public var displayLabel: String {
        let base = patch == 0 ? "\(major).\(minor)" : "\(major).\(minor).\(patch)"
        if let stage, let stageNumber {
            return "\(base) \(stage) \(stageNumber)"
        }
        return base
    }

    public static func < (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        if lhs.stageRank != rhs.stageRank { return lhs.stageRank < rhs.stageRank }
        return (lhs.stageNumber ?? 0) < (rhs.stageNumber ?? 0)
    }
}

/// Persisted state governing the once-per-upgrade sidebar What's New prompt.
public struct WhatsNewUpgradePromptState: Equatable, Sendable {
    public var lastSeenAppVersion: String?
    public var pendingWhatsNewVersion: String?

    public init(
        lastSeenAppVersion: String? = nil,
        pendingWhatsNewVersion: String? = nil
    ) {
        self.lastSeenAppVersion = lastSeenAppVersion
        self.pendingWhatsNewVersion = pendingWhatsNewVersion
    }

    /// Reconciles launch version against persisted version.
    /// - Fresh install (`hadExistingState == false` and no prior version): records version, no prompt.
    /// - Upgrade from older version (or pre-feature existing state): sets `pendingWhatsNewVersion` once.
    /// - Same version relaunch: preserves `pendingWhatsNewVersion` until opened or dismissed.
    /// - Downgrade: records version and clears any pending prompt.
    @discardableResult
    public mutating func reconcileOnLaunch(
        currentVersion: String?,
        hadExistingState: Bool
    ) -> Bool {
        guard let current = currentVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !current.isEmpty else {
            return false
        }

        guard let previous = lastSeenAppVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !previous.isEmpty else {
            lastSeenAppVersion = current
            if hadExistingState {
                pendingWhatsNewVersion = current
            } else {
                pendingWhatsNewVersion = nil
            }
            return true
        }

        if previous == current {
            return false
        }

        let isUpgrade: Bool
        if let previousParsed = ReleaseVersion(parsing: previous),
           let currentParsed = ReleaseVersion(parsing: current) {
            isUpgrade = currentParsed > previousParsed
        } else {
            isUpgrade = true
        }

        lastSeenAppVersion = current
        pendingWhatsNewVersion = isUpgrade ? current : nil
        return true
    }

    @discardableResult
    public mutating func markHandled() -> Bool {
        guard pendingWhatsNewVersion != nil else { return false }
        pendingWhatsNewVersion = nil
        return true
    }
}

/// Loads Neon Ink's bundled `docs/releases.md` into a read-only `LoadedDocument`
/// without touching any user library directory.
public enum WhatsNewReleaseNotes {
    public static let syntheticLibraryID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
    public static let documentID = DocumentID(libraryID: syntheticLibraryID, relativePath: "releases.md")
    public static let siteBaseURL = "https://neonink.app"
    public static let repoBlobBaseURL = "https://github.com/pandemicsyn/neonink/blob/main"

    /// Mirrors `site/integrations/repo-docs.mjs` and `script/appcast.py`.
    private static let docRoutes: [String: String] = [
        "README.md": "/overview/",
        "docs/install.md": "/install/",
        "docs/accessibility.md": "/accessibility/",
        "docs/releases.md": "/releases/",
        "ROADMAP.md": "/roadmap/",
        "docs/features.md": "/features/",
        "docs/themes.md": "/themes/",
        "docs/mcp.md": "/mcp/",
        "docs/architecture.md": "/architecture/",
        "docs/research.md": "/research/",
        "docs/reader-study.html": "/research/reader-study"
    ]

    public static func currentAppVersion(infoDictionary: [String: Any]) -> String? {
        for key in ["NeonInkVersion", "CFBundleShortVersionString"] {
            if let value = infoDictionary[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    public static func displayVersionLabel(for rawVersion: String?) -> String? {
        guard let raw = rawVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return ReleaseVersion(parsing: raw)?.displayLabel ?? raw
    }

    /// Resolves bundled `releases.md` in packaged `.app` builds, falling back to
    /// the repository's `docs/releases.md` during local SwiftPM development and tests.
    public static func resolveSourceURL(
        bundle: Bundle = .main,
        fallbackSourceFile: StaticString = #filePath
    ) -> URL? {
        if let bundled = bundle.url(forResource: "releases", withExtension: "md"),
           FileManager.default.isReadableFile(atPath: bundled.path) {
            return bundled
        }

        var cursor = URL(fileURLWithPath: "\(fallbackSourceFile)").deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = cursor.appendingPathComponent("docs/releases.md")
            if FileManager.default.isReadableFile(atPath: candidate.path) {
                return candidate
            }
            let parent = cursor.deletingLastPathComponent()
            if parent.path == cursor.path {
                break
            }
            cursor = parent
        }
        return nil
    }

    public static func rewriteDocLinks(in markdown: String, sourcePath: String = "docs/releases.md") -> String {
        let pattern = #"\]\(([^)\s]+)\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return markdown
        }
        let sourceDir = (sourcePath as NSString).deletingLastPathComponent
        let nsMarkdown = markdown as NSString
        let matches = regex.matches(in: markdown, range: NSRange(location: 0, length: nsMarkdown.length))
        guard !matches.isEmpty, case .parsed(let document, _) = MarkdownSource.parser().parseOutcome(markdown) else { return markdown }

        // Like the site, check destination endpoints against parsed links and images.
        // Markdown columns count UTF-8 bytes. Keep the original formatting and line endings.
        let lines = markdown.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }
        var endpoints = Set<String.Index>()
        func collect(_ node: MarkdownNode) {
            if node is LinkNode || node is ImageNode, let end = node.range?.upperBound,
               lines.indices.contains(end.line - 1), end.column > 0 {
                let bytes = lines[end.line - 1].utf8
                if let index = bytes.index(bytes.startIndex, offsetBy: end.column - 1, limitedBy: bytes.endIndex) {
                    endpoints.insert(index)
                }
            }
            for child in node.children { collect(child) }
        }
        for child in document.children { collect(child) }

        let result = NSMutableString(string: markdown)
        for match in matches.reversed() {
            guard let range = Range(match.range, in: markdown), endpoints.contains(range.upperBound) else { continue }
            let target = nsMarkdown.substring(with: match.range(at: 1))
            if isAbsoluteOrFragmentTarget(target) {
                continue
            }

            let parts = target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
            let relativePath = String(parts[0])
            let fragment = parts.count > 1 ? "#\(parts[1])" : ""
            let repoPath = normalizeRepoRelativePath(relativePath, fromDirectory: sourceDir)

            let resolvedURL: String
            if let route = docRoutes[repoPath] {
                resolvedURL = "\(siteBaseURL)\(route)\(fragment)"
            } else {
                resolvedURL = "\(repoBlobBaseURL)/\(repoPath)\(fragment)"
            }
            result.replaceCharacters(in: match.range(at: 1), with: resolvedURL)
        }
        return result as String
    }

    public static func loadDocument(from sourceURL: URL) throws -> LoadedDocument {
        let rawMarkdown = try String(contentsOf: sourceURL, encoding: .utf8)
        let rewritten = rewriteDocLinks(in: rawMarkdown)
        return parseDocument(markdown: rewritten, sourceURL: sourceURL)
    }

    public static func parseDocument(markdown: String, sourceURL: URL) -> LoadedDocument {
        let data = Data(markdown.utf8)
        let revision = DocumentRevisionHasher.sha256Hex(data: data)
        let parser = MarkdownParser(
            plugins: [NeutralizeImagesPlugin()],
            limits: MarkdownParser.ResourceLimits(maximumInputBytes: DocumentLoader.defaultMaxRenderBytes)
        )
        switch parser.parseOutcome(markdown) {
        case .parsed(let documentNode, let diagnostics):
            let outline = DocumentLoader.extractOutline(from: documentNode)
            let diagnosticMessages = diagnostics.map { diag -> String in
                switch diag {
                case .inputTooLarge(let actual, let maxBytes):
                    return "Input too large (\(actual) > \(maxBytes) bytes)."
                case .maximumNestingDepthExceeded(let depth):
                    return "Deeply nested Markdown truncated at depth \(depth)."
                }
            }
            return LoadedDocument(
                id: documentID,
                fileURL: sourceURL,
                format: .markdown,
                fileSizeBytes: Int64(data.count),
                contentRevision: revision,
                sourceText: markdown,
                isTruncatedExcerpt: false,
                parsedDocument: documentNode,
                outline: outline,
                fallbackReason: nil,
                parseDiagnostics: diagnosticMessages
            )
        case .rejected(let diagnostic):
            let fallback: DocumentFallbackReason
            let message: String
            switch diagnostic {
            case .inputTooLarge(let actual, let limit):
                fallback = .parserRejected(actualBytes: actual, limitBytes: limit)
                message = "Input exceeded parser limit (\(actual) > \(limit) bytes)."
            case .maximumNestingDepthExceeded(let depth):
                fallback = .readError("The document has too many nested sections.")
                message = "Maximum nesting depth \(depth) exceeded."
            }
            return LoadedDocument(
                id: documentID,
                fileURL: sourceURL,
                format: .markdown,
                fileSizeBytes: Int64(data.count),
                contentRevision: revision,
                sourceText: markdown,
                isTruncatedExcerpt: false,
                parsedDocument: nil,
                outline: [],
                fallbackReason: fallback,
                parseDiagnostics: [message]
            )
        }
    }

    private static func isAbsoluteOrFragmentTarget(_ target: String) -> Bool {
        if target.hasPrefix("#") || target.hasPrefix("/") {
            return true
        }
        let pattern = #"^[a-zA-Z][a-zA-Z0-9+.-]*:"#
        return target.range(of: pattern, options: .regularExpression) != nil
    }

    private static func normalizeRepoRelativePath(_ relative: String, fromDirectory baseDir: String) -> String {
        let joined = baseDir.isEmpty ? relative : "\(baseDir)/\(relative)"
        var components: [String] = []
        for segment in joined.split(separator: "/") {
            if segment == "." || segment.isEmpty {
                continue
            } else if segment == ".." {
                if !components.isEmpty {
                    components.removeLast()
                }
            } else {
                components.append(String(segment))
            }
        }
        return components.joined(separator: "/")
    }
}

private struct NeutralizeImagesPlugin: ASTPlugin {
    func visit(_ nodes: [MarkdownNode]) -> [MarkdownNode] {
        AST.transform(nodes) { node in
            guard let image = node as? ImageNode else {
                return .unchanged
            }
            return .skipChildren(
                ImageNode(
                    range: image.range,
                    source: nil,
                    altText: image.altText ?? image.source,
                    title: image.title
                )
            )
        }
    }
}
