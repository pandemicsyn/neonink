import Foundation

/// Page scripts never determine human approval or access the private review bridge.
public enum HTMLPreviewJavaScriptPolicy: Sendable {
    case disabled
    case enabled

    public init(isEnabled: Bool) {
        self = isEnabled ? .enabled : .disabled
    }

    public var allowsContentJavaScript: Bool { self == .enabled }
}

/// Validate the local file and the access root before handing either URL to WebKit.
package struct IsolatedHTMLLoadTarget: Equatable {
    package let documentURL: URL
    package let libraryRootURL: URL
    package let canonicalDocumentURL: URL
    package let canonicalLibraryRootURL: URL

    package init?(documentURL: URL, libraryRootURL: URL) {
        guard documentURL.isFileURL, libraryRootURL.isFileURL,
              documentURL.host?.isEmpty != false, libraryRootURL.host?.isEmpty != false,
              documentURL.query == nil, libraryRootURL.query == nil else { return nil }

        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: libraryRootURL)
        let canonicalDoc = URL(fileURLWithPath: documentURL.path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL

        guard LibraryFileSystem.pathComponentsContain(root: canonicalRoot, candidate: canonicalDoc),
              canonicalDoc.path != canonicalRoot.path else {
            return nil
        }

        // A missing file still needs WebKit's normal load-failure callback.
        // Exclude directories, devices and pipes before initiating navigation.
        if (try? canonicalDoc.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == false { return nil }

        self.documentURL = documentURL
        self.libraryRootURL = libraryRootURL
        self.canonicalDocumentURL = canonicalDoc
        self.canonicalLibraryRootURL = canonicalRoot
    }
}

public enum HTMLIsolation {
    public static let blockRemoteRuleListIdentifier: String = "app.neonink.isolated-html.block-remote"

    public static let strictCSPMetaTag: String =
        "<meta http-equiv=\"Content-Security-Policy\" content=\"default-src 'none'; style-src 'unsafe-inline' file:; img-src file: data:; font-src file: data:; script-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; media-src 'none'; base-uri 'none';\">"

    private static let pairedScriptRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"<script\b[^>]*>[\s\S]*?</script\s*>"#,
            options: [.caseInsensitive]
        )
    }()

    private static let selfClosingScriptRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"<script\b[^>]*/>"#,
            options: [.caseInsensitive]
        )
    }()

    private static let unclosedScriptRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"<script\b[^>]*>[\s\S]*$"#,
            options: [.caseInsensitive]
        )
    }()

    private static let metaRefreshRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"<meta\b[^>]*\bhttp-equiv\s*=\s*(?:"refresh"|'refresh'|refresh\b)[^>]*>"#,
            options: [.caseInsensitive]
        )
    }()

    private static let headOpenTagRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"<head\b[^>]*>"#,
            options: [.caseInsensitive]
        )
    }()

    /// Defensively removes `<script>` blocks and `<meta http-equiv="refresh">` tags,
    /// then injects `strictCSPMetaTag` inside `<head>` (or at the start of the document
    /// if no `<head>` tag exists), preserving authored styles and colors intact.
    public static func prepareIsolatedHTML(_ rawHTML: String) -> String {
        var sanitized = rawHTML
        sanitized = removingMatches(of: pairedScriptRegex, in: sanitized)
        sanitized = removingMatches(of: selfClosingScriptRegex, in: sanitized)
        sanitized = removingMatches(of: unclosedScriptRegex, in: sanitized)
        sanitized = removingMatches(of: metaRefreshRegex, in: sanitized)

        let nsSanitized = sanitized as NSString
        let fullRange = NSRange(location: 0, length: nsSanitized.length)
        if let headMatch = headOpenTagRegex.firstMatch(in: sanitized, options: [], range: fullRange) {
            let insertionPoint = NSMaxRange(headMatch.range)
            let mutable = NSMutableString(string: sanitized)
            mutable.insert("\n\(strictCSPMetaTag)", at: insertionPoint)
            return mutable as String
        }

        return "\(strictCSPMetaTag)\n\(sanitized)"
    }

    /// Permits navigation ONLY to `about:blank` or the exact canonical `documentURL`
    /// (same canonical file path within `libraryRootURL`, optional `#fragment` change).
    public static func isAllowedNavigation(
        url: URL,
        documentURL: URL,
        libraryRootURL: URL
    ) -> Bool {
        if url.absoluteString.lowercased() == "about:blank" {
            return true
        }

        guard url.isFileURL else {
            return false
        }
        if let host = url.host, !host.isEmpty {
            return false
        }
        if url.query != nil {
            return false
        }

        let canonicalRoot = LibraryFileSystem.canonicalDirectoryURL(for: libraryRootURL)
        let canonicalDocument = URL(fileURLWithPath: documentURL.path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL
        let canonicalTarget = URL(fileURLWithPath: url.path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .standardizedFileURL

        guard LibraryFileSystem.pathComponentsContain(root: canonicalRoot, candidate: canonicalDocument),
              LibraryFileSystem.pathComponentsContain(root: canonicalRoot, candidate: canonicalTarget) else {
            return false
        }

        return canonicalTarget.path == canonicalDocument.path
    }

    private static func removingMatches(
        of regex: NSRegularExpression,
        in input: String
    ) -> String {
        let range = NSRange(location: 0, length: (input as NSString).length)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: "")
    }

    package static func rootScopeDigest(for url: URL) -> String {
        String(DocumentRevisionHasher.sha256Hex(data: Data(url.path.utf8)).prefix(16))
    }

    package static let resourceScheme = "neonink-preview"

    /// An on-disk page receives no file URL grant. Each resource goes back through
    /// the app's pinned, local-only reader, including resources requested by CSS.
    package static func makeLocalOnlyRuleListJSON() -> String {
        contentRules(allowing: ["^" + resourceScheme + "://"])
    }

    /// A report may load local assets only under the folder also granted to
    /// loadFileURL. The two spellings cover system aliases such as /var and
    /// URL encodings where WebKit leaves brackets or colons literal.
    package static func makeContentRuleListJSON(allowingLocalRoot root: URL, standardizedRootURL: URL? = nil) -> String {
        var localPrefixes = Set<String>()
        for url in [root, standardizedRootURL].compactMap({ $0 }) where url.isFileURL {
            let directory = URL(fileURLWithPath: url.path, isDirectory: true).standardizedFileURL
            guard directory.absoluteString.hasPrefix("file:///") else { continue }
            let prefix = directory.absoluteString
            localPrefixes.insert(prefix)
            var alternate = prefix
            for (code, symbol) in [("%5B", "["), ("%5D", "]"), ("%5E", "^"), ("%7C", "|"), ("%3A", ":")] {
                alternate = alternate.replacingOccurrences(of: code, with: symbol)
            }
            localPrefixes.insert(alternate)
        }
        let localRules = localPrefixes.sorted().map { "^" + NSRegularExpression.escapedPattern(for: $0) }
        return contentRules(allowing: localRules)
    }

    private static func contentRules(allowing localRules: [String]) -> String {
        let allowed = localRules + ["^data:", "^blob:", "^about:blank$"]
        let deny = ["trigger": ["url-filter": ".*"], "action": ["type": "block"]]
        let encodedTraversalBlocks = ["^file:///.*%2f", "^file:///.*%2e%2e"].map {
            ["trigger": ["url-filter": $0], "action": ["type": "block"]]
        }
        let rules = [deny]
            + allowed.map { ["trigger": ["url-filter": $0], "action": ["type": "ignore-previous-rules"]] }
            + encodedTraversalBlocks
        guard let data = try? JSONSerialization.data(withJSONObject: rules, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#
        }
        return String(decoding: data, as: UTF8.self)
    }
}
