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
struct IsolatedHTMLLoadTarget: Equatable {
    let documentURL: URL
    let libraryRootURL: URL
    let canonicalDocumentURL: URL
    let canonicalLibraryRootURL: URL

    init?(documentURL: URL, libraryRootURL: URL) {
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

extension HTMLIsolation {
    static func rootScopeDigest(for url: URL) -> String {
        String(DocumentRevisionHasher.sha256Hex(data: Data(url.path.utf8)).prefix(16))
    }

    /// A report may load local assets only under the folder also granted to
    /// loadFileURL. The two spellings cover system aliases such as /var and
    /// URL encodings where WebKit leaves brackets or colons literal.
    static func makeContentRuleListJSON(allowingLocalRoot root: URL, standardizedRootURL: URL? = nil) -> String {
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
