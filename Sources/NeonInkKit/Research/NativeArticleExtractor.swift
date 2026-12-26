import Darwin
import Foundation
import Network

public struct NativeArticleExtractor: ArticleExtracting {
    public init() {}

    static let byteLimit = 2 * 1024 * 1024

    /// Syntactic gate shared with paid providers. No DNS lookup or network access.
    public static func isEligiblePublicURL(_ url: URL) -> Bool {
        guard url.absoluteString.utf8.count <= 8192,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = parts.scheme?.lowercased(), ["https", "http"].contains(scheme),
              parts.port == nil || parts.port == (scheme == "https" ? 443 : 80),
              parts.user == nil, parts.password == nil,
              let host = url.host(percentEncoded: false)?.lowercased(), host.utf8.count <= 253
        else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1, let suffix = labels.last, suffix.count >= 2,
              suffix.allSatisfy({ $0.isLetter }) || (suffix.hasPrefix("xn--") && parts.host != nil),
              !["localhost", "local", "internal", "home", "lan", "corp", "arpa", "onion", "invalid", "test"].contains(String(suffix))
        else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
    }

    public func extract(url: URL) async throws -> ResearchSource {
        guard Self.isEligiblePublicURL(url) else { throw URLError(.badURL) }
        return try await withThrowingTaskGroup(of: ResearchSource.self) { group in
            group.addTask { try await load(url) }
            group.addTask {
                try await Task.sleep(for: .seconds(30))
                throw URLError(.timedOut)
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    private func load(_ url: URL) async throws -> ResearchSource {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 25
        let session = URLSession(configuration: configuration, delegate: ArticleDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var target = url
        for hop in 0...4 {
            try Task.checkCancellation()
            try await Self.checkAddresses(target)
            try Task.checkCancellation()
            var request = URLRequest(url: target)
            request.setValue("text/html, application/xhtml+xml", forHTTPHeaderField: "Accept")
            let (bytes, response) = try await session.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if [301, 302, 303, 307, 308].contains(http.statusCode) {
                bytes.task.cancel()
                guard hop < 4 else { throw URLError(.httpTooManyRedirects) }
                target = try Self.redirect(from: target, location: http.value(forHTTPHeaderField: "Location"))
                continue
            }
            guard http.statusCode == 200, ["text/html", "application/xhtml+xml"].contains(http.mimeType ?? "") else {
                throw URLError(.cannotDecodeContentData)
            }
            guard http.expectedContentLength <= Self.byteLimit else { throw URLError(.dataLengthExceedsMaximum) }
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.byteLimit else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            try Task.checkCancellation()
            return try Self.parse(data, url: target)
        }
        throw URLError(.httpTooManyRedirects)
    }

    static func redirect(from url: URL, location: String?) throws -> URL {
        guard let location, let next = URL(string: location, relativeTo: url)?.absoluteURL,
              isEligiblePublicURL(next), url.scheme?.lowercased() != "https" || next.scheme?.lowercased() == "https"
        else { throw URLError(.badURL) }
        return next
    }

    /// getaddrinfo blocks. Keep it off both the main actor and the cooperative pool.
    public static func checkAddresses(_ url: URL) async throws {
        guard isEligiblePublicURL(url), let host = url.host(percentEncoded: false) else { throw URLError(.badURL) }
        try Task.checkCancellation()
        // A cancelled consumer can stop waiting while the system resolver finishes.
        let checks = AsyncThrowingStream<Void, Error> { continuation in
            DispatchQueue.global(qos: .utility).async {
                var result: UnsafeMutablePointer<addrinfo>?
                guard getaddrinfo(host + ".", nil, nil, &result) == 0, let first = result else {
                    return continuation.finish(throwing: URLError(.cannotFindHost))
                }
                defer { freeaddrinfo(first) }
                var current = result
                while let entry = current?.pointee {
                    var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    guard getnameinfo(entry.ai_addr, entry.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0,
                          buffer.withUnsafeBufferPointer({ isPublicAddress(String(cString: $0.baseAddress!)) })
                    else { return continuation.finish(throwing: URLError(.badURL)) }
                    current = entry.ai_next
                }
                continuation.finish()
            }
        }
        var iterator = checks.makeAsyncIterator()
        _ = try await iterator.next()
        try Task.checkCancellation()
    }

    static func isPublicAddress(_ address: String) -> Bool {
        if let ip = IPv4Address(address) {
            let bytes = ip.rawValue
            switch (bytes[0], bytes[1], bytes[2]) {
            case (0, _, _), (10, _, _), (100, 64...127, _), (127, _, _), (169, 254, _),
                 (172, 16...31, _), (192, 0, 0), (192, 0, 2), (192, 88, 99), (192, 168, _),
                 (198, 18...19, _), (198, 51, 100), (203, 0, 113), (224..., _, _): return false
            default: return true
            }
        }
        guard let ip = IPv6Address(address) else { return false }
        let bytes = ip.rawValue
        // RFC 6052 well-known prefix. Apply the same policy to the embedded IPv4 address.
        if bytes.starts(with: [0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0]) {
            return isPublicAddress(bytes.suffix(4).map(String.init).joined(separator: "."))
        }
        switch (bytes[0], bytes[1], bytes[2], bytes[3]) {
        case (0x20, 0x01, 0...1, _), (0x20, 0x01, 0x0d, 0xb8), (0x20, 0x02, _, _), (0x3f, 0xff, _, _): return false
        default: return (0x20...0x3f).contains(bytes[0])
        }
    }
}

private final class ArticleDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
                    newRequest _: URLRequest) async -> URLRequest? {
        nil // Check the next host and create a fresh request for every hop.
    }

    func urlSession(_: URLSession, task _: URLSessionTask, didReceive challenge: URLAuthenticationChallenge) async
        -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            ? (.performDefaultHandling, nil) : (.cancelAuthenticationChallenge, nil)
    }
}
