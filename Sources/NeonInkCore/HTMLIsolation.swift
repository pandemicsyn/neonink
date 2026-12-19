import Foundation
import WebKit

public enum HTMLIsolation {
    /// WebKit Content Rule List JSON blocking all remote network schemes (`http`, `https`, `ws`, `wss`).
    public static let blockAllRemoteContentRuleListJSON: String = """
    [
      {
        "trigger": {
          "url-filter": "^http://.*"
        },
        "action": {
          "type": "block"
        }
      },
      {
        "trigger": {
          "url-filter": "^https://.*"
        },
        "action": {
          "type": "block"
        }
      },
      {
        "trigger": {
          "url-filter": "^ws://.*"
        },
        "action": {
          "type": "block"
        }
      },
      {
        "trigger": {
          "url-filter": "^wss://.*"
        },
        "action": {
          "type": "block"
        }
      }
    ]
    """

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

    /// Builds a non-persistent `WKWebViewConfiguration` with JavaScript disabled,
    /// popup windows blocked, and zero `WKScriptMessageHandler` native bridges.
    @MainActor
    public static func makeIsolatedWebViewConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()

        let webpagePreferences = WKWebpagePreferences()
        webpagePreferences.allowsContentJavaScript = false
        configuration.defaultWebpagePreferences = webpagePreferences

        let preferences = WKPreferences()
        preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.preferences = preferences

        configuration.userContentController = WKUserContentController()
        return configuration
    }

    private static func removingMatches(
        of regex: NSRegularExpression,
        in input: String
    ) -> String {
        let range = NSRange(location: 0, length: (input as NSString).length)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: "")
    }
}
