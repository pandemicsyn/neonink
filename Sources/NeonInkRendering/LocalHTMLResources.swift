import Foundation
import NeonInkCore
import UniformTypeIdentifiers
import WebKit

/// WebKit opens file: resources in another process, outside the reader's
/// no-materialization policy. Give each load a private origin and no file grant.
struct LocalHTMLPage: Sendable {
    let url: URL
    let files: WikiLibrary
    let drive: ICloudDrive
    private let documentDigest: String?

    init?(target: IsolatedHTMLLoadTarget, library: LibraryRecord?, drive: ICloudDrive, contentRevision: String? = nil) {
        let root = target.canonicalLibraryRootURL
        guard let identity = LibraryRootIdentity.capture(at: root) else { return nil }
        var scope = library ?? LibraryRecord(displayName: "", rootPath: root.path)
        guard LibraryFileSystem.canonicalDirectoryURL(for: scope.rootURL) == root,
              scope.rootIdentity == nil || scope.rootIdentity == identity else { return nil }
        scope.rootIdentity = identity
        let path = target.canonicalDocumentURL.pathComponents.dropFirst(root.pathComponents.count).joined(separator: "/")
        var origin = URLComponents()
        origin.scheme = HTMLIsolation.resourceScheme
        origin.host = UUID().uuidString.lowercased()
        origin.path = "/" + path
        guard let url = origin.url else { return nil }
        self.url = url
        self.files = WikiLibrary(library: scope, source: DocumentID(libraryID: scope.id, relativePath: path))
        self.drive = drive
        // Callers can also supply opaque reload tokens. DocumentLoader uses SHA-256.
        documentDigest = contentRevision.flatMap { DocumentRevisionHasher.isValidRevision($0) ? $0 : nil }
    }

    func matches(_ candidate: URL) -> Bool {
        candidate.absoluteString.prefix { $0 != "#" } == url.absoluteString
    }

    func open(_ request: URLRequest) -> LocalHTMLResponse? {
        guard let url = request.url, url.scheme == self.url.scheme, url.host == self.url.host, url.port == nil,
              url.user == nil, url.password == nil, request.httpMethod == "GET" || request.httpMethod == "HEAD",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              !parts.percentEncodedPath.lowercased().contains("%2f"), parts.path.unicodeScalars.first == "/" else { return nil }
        let path = String(parts.path.unicodeScalars.dropFirst())
        let mime: String
        let isDocument = path == files.source.relativePath
        if isDocument {
            // An unexpected target must never acquire an executable HTML type.
            mime = DocumentFormat.htmlExtensions.contains(url.pathExtension.lowercased()) ? "text/html" : "application/octet-stream"
        } else {
            // Relative page assets only. A script cannot turn the handler into
            // a general-purpose reader for sibling notes or other documents.
            let ext = url.pathExtension.lowercased()
            switch ext {
            case "js", "mjs": mime = "text/javascript"
            case "download" where url.deletingPathExtension().pathExtension.lowercased() == "js":
                mime = "text/javascript"
            case "":
                // Saved webpages often have extensionless images. Only expose
                // recognized image bytes, never arbitrary extensionless files.
                guard let asset = ICloudDrive.$current.withValue(drive, operation: { files.openLocalAsset(path) }),
                      let header = try? asset.read(0..<min(12, asset.length)),
                      let type = Self.imageMIME(header) else { return nil }
                return LocalHTMLResponse(asset: asset, request: request, mime: type)
            case "css": mime = "text/css"
            case "woff", "woff2", "ttf", "otf": mime = "font/" + ext
            case "vtt": mime = "text/vtt"
            case "webm": mime = "video/webm"
            default:
                guard let type = UTType(filenameExtension: ext),
                      type.conforms(to: .image) || type.conforms(to: .movie) || type.conforms(to: .audio),
                      let media = type.preferredMIMEType else { return nil }
                mime = media
            }
        }
        let asset = ICloudDrive.$current.withValue(drive) { files.openLocalAsset(path) }
        guard let asset, !isDocument || asset.length <= DocumentLoader.defaultMaxRenderBytes else { return nil }
        return LocalHTMLResponse(asset: asset, request: request, mime: mime, expectedDigest: isDocument ? documentDigest : nil)
    }

    private static func imageMIME(_ header: Data) -> String? {
        if header.starts(with: [0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10]) { return "image/png" }
        if header.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if header.starts(with: "GIF87a".utf8) || header.starts(with: "GIF89a".utf8) { return "image/gif" }
        if header.starts(with: "RIFF".utf8), header.dropFirst(8).starts(with: "WEBP".utf8) { return "image/webp" }
        return nil
    }
}

/// WebKit probes local media with byte ranges. Keep even large requests bounded
/// and stop reading as soon as WebKit cancels or another page replaces this one.
struct LocalHTMLResponse: Sendable {
    private let asset: LocalAsset
    private let verifiedDocument: Data?
    let response: HTTPURLResponse
    let body: Range<Int>

    func read(_ range: Range<Int>) throws -> Data {
        guard let verifiedDocument else { return try asset.read(range) }
        guard range.lowerBound >= 0, range.upperBound <= verifiedDocument.count else { throw CocoaError(.fileReadUnknown) }
        return verifiedDocument.subdata(in: range)
    }

    init?(asset: LocalAsset, request: URLRequest, mime: String, expectedDigest: String? = nil) {
        guard let url = request.url else { return nil }
        self.asset = asset
        let requested = request.value(forHTTPHeaderField: "Range")
        var headers = ["Content-Type": mime, "Accept-Ranges": "bytes", "Cache-Control": "no-store"]
        let range: Range<Int>
        if let requested {
            guard let bytes = Self.byteRange(requested, length: asset.length) else { return nil }
            range = bytes
            headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(asset.length)"
        } else {
            range = 0..<asset.length
        }
        headers["Content-Length"] = String(range.count)
        guard let response = HTTPURLResponse(url: url, statusCode: requested == nil ? 200 : 206, httpVersion: "HTTP/1.1", headerFields: headers) else { return nil }
        // Read once through the scoped descriptor. Even an in-place rewrite between
        // WebKit chunks must never change the bytes behind a navigation receipt.
        if let expectedDigest {
            guard let data = try? asset.read(0..<asset.length),
                  DocumentRevisionHasher.sha256Hex(data: data) == expectedDigest else { return nil }
            verifiedDocument = data
        } else {
            verifiedDocument = nil
        }
        self.response = response
        self.body = request.httpMethod == "HEAD" ? 0..<0 : range
    }

    static func byteRange(_ header: String, length: Int) -> Range<Int>? {
        guard header.hasPrefix("bytes="), length > 0 else { return nil }
        let parts = header.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        if parts[0].isEmpty {
            guard let count = Int(parts[1]), count > 0 else { return nil }
            return max(0, length - count)..<length
        }
        guard let start = Int(parts[0]), start < length else { return nil }
        if parts[1].isEmpty { return start..<length }
        guard let end = Int(parts[1]), end >= start else { return nil }
        return start..<(min(length - 1, end) + 1)
    }
}

@MainActor
final class LocalHTMLResources: NSObject, WKURLSchemeHandler {
    var page: LocalHTMLPage?
    var onUnavailableAsset: ((URL) -> Void)?
    private var loading: [ObjectIdentifier: Task<Void, Never>] = [:]

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let page else {
            task.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        let request = task.request
        let id = ObjectIdentifier(task)
        loading[id] = Task { [weak self] in
            defer { self?.loading[id] = nil }
            let result = await Task.detached(priority: .userInitiated) { page.open(request) }.value
            // Never signal a task once WebKit has stopped it.
            guard let self, !Task.isCancelled else { return }
            guard self.page?.url == page.url, let result else {
                task.didFailWithError(URLError(.resourceUnavailable))
                if let url = request.url, url.host == page.url.host, !page.matches(url) {
                    self.onUnavailableAsset?(page.url)
                }
                return
            }
            task.didReceive(result.response)
            var offset = result.body.lowerBound
            while offset < result.body.upperBound, !Task.isCancelled {
                let next = offset + min(256 * 1024, result.body.upperBound - offset)
                let range = offset..<next
                let data = await Task.detached(priority: .userInitiated) { try? result.read(range) }.value
                guard !Task.isCancelled else { return }
                guard self.page?.url == page.url, let data else {
                    task.didFailWithError(URLError(.resourceUnavailable))
                    self.onUnavailableAsset?(page.url)
                    return
                }
                task.didReceive(data)
                offset = next
            }
            if !Task.isCancelled { task.didFinish() }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        loading.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }
}
