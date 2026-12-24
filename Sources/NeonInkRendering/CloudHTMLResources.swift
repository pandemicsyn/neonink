import Foundation
import NeonInkCore
import UniformTypeIdentifiers
import WebKit

/// WebKit opens file: resources in another process, outside the reader's
/// no-materialization policy. Give each load a private origin and no file grant.
struct CloudHTMLPage: Sendable {
    let url: URL
    let files: WikiLibrary
    let drive: ICloudDrive

    init?(target: IsolatedHTMLLoadTarget, library: LibraryRecord?, drive: ICloudDrive) {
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
    }

    func matches(_ candidate: URL) -> Bool {
        candidate.absoluteString.prefix { $0 != "#" } == url.absoluteString
    }

    func read(_ request: URL) -> (Data, String)? {
        guard request.scheme == url.scheme, request.host == url.host, request.port == nil,
              request.user == nil, request.password == nil,
              let parts = URLComponents(url: request, resolvingAgainstBaseURL: false),
              !parts.percentEncodedPath.lowercased().contains("%2f"), parts.path.hasPrefix("/") else { return nil }
        let path = String(parts.path.dropFirst())
        let mime: String
        if path == files.source.relativePath {
            mime = "text/html"
        } else {
            // Relative page assets only. A script cannot turn the handler into
            // a general-purpose reader for sibling notes or other documents.
            switch request.pathExtension.lowercased() {
            case "js", "mjs": mime = "text/javascript"
            case "css": mime = "text/css"
            case "woff", "woff2", "ttf", "otf": mime = "font/" + request.pathExtension.lowercased()
            default:
                guard let type = UTType(filenameExtension: request.pathExtension), type.conforms(to: .image),
                      let image = type.preferredMIMEType else { return nil }
                mime = image
            }
        }
        return ICloudDrive.$current.withValue(drive) {
            guard let data = files.file(path, readLimit: LivePreviewMedia.maxImageFileBytes)?.data else { return nil }
            return (data, mime)
        }
    }
}

@MainActor
final class CloudHTMLResources: NSObject, WKURLSchemeHandler {
    var page: CloudHTMLPage?
    private var loading: [ObjectIdentifier: Task<Void, Never>] = [:]

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        guard let page, let url = task.request.url, task.request.httpMethod == "GET" else {
            task.didFailWithError(URLError(.noPermissionsToReadFile))
            return
        }
        let id = ObjectIdentifier(task)
        loading[id] = Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { page.read(url) }.value
            // Never signal a task once WebKit has stopped it.
            guard let self, !Task.isCancelled else { return }
            defer { loading[id] = nil }
            guard self.page?.url == page.url, let (data, mime) = result else {
                task.didFailWithError(URLError(.resourceUnavailable))
                return
            }
            task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
            guard !Task.isCancelled else { return }
            task.didReceive(data)
            if !Task.isCancelled { task.didFinish() }
        }
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {
        loading.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }
}
