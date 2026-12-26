import Foundation

public enum ExaError: LocalizedError, Equatable {
    case disabled, budget, key, unavailable, invalidRequest, storage, busy

    public var errorDescription: String? {
        switch self {
        case .disabled: "Exa is off for this request. Check Research settings."
        case .budget: "This request would exceed your monthly Exa limit."
        case .key: "Check your Exa key in Research settings and make sure Keychain is unlocked."
        case .unavailable: "Exa couldn’t complete this request. Try again later."
        case .invalidRequest: "Enter a short search or a public web address."
        case .busy: "Research settings are in use. Try again in a moment."
        case .storage: "Neon Ink couldn’t read or save Research settings. Paid requests are paused."
        }
    }
}

enum ExaRequest: Sendable {
    case search(String), preview(URL)

    // https://exa.ai/pricing — Auto with ≤10 results, or one page of text.
    static let searchMills = 7
    static let previewMills = 1
    var mills: Int { switch self { case .search: Self.searchMills; case .preview: Self.previewMills } }

    func request(key: String, requester: ResearchRequester = .reader) throws -> URLRequest {
        let endpoint: String
        var body: [String: Any]
        switch self {
        case let .search(query):
            guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  query.utf8.count <= 8000 else { throw ExaError.invalidRequest }
            endpoint = "search"
            body = ["query": query, "type": "auto", "contents": ["highlights": true]]
            if case let .agent(objective) = requester {
                guard !objective.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      objective.utf16.count <= 4096 else { throw ExaError.invalidRequest }
                body["objective"] = objective
            }
        case let .preview(url):
            guard NativeArticleExtractor.isEligiblePublicURL(url), url.query == nil, url.fragment == nil else {
                throw ExaError.invalidRequest
            }
            endpoint = "contents"
            body = ["urls": [url.absoluteString], "text": ["maxCharacters": 1200]]
        }
        var request = URLRequest(url: URL(string: "https://api.exa.ai/")!.appendingPathComponent(endpoint))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

struct ExaClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)
    let transport: Transport
    let checkAddresses: @Sendable (URL) async throws -> Void

    init(checkAddresses: @escaping @Sendable (URL) async throws -> Void = NativeArticleExtractor.checkAddresses, transport: @escaping Transport = send) {
        self.checkAddresses = checkAddresses
        self.transport = transport
    }

    static func send(_ request: URLRequest) async throws -> (Data, Int) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw ExaError.unavailable }
        guard http.statusCode == 200 else { return (Data(), http.statusCode) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 2_000_000 else { throw ExaError.unavailable }
            data.append(byte)
        }
        return (data, http.statusCode)
    }

    private struct Response: Decodable {
        struct Result: Decodable {
            let url: String
            let title, author, publishedDate, text: String?
            let highlights: [String]?
        }

        struct Status: Decodable {
            let id: String
            let status: String
        }

        struct Cost: Decodable {
            let total: Double
        }

        let costDollars: Cost?
        let statuses: [Status]?
        let results: [Result]
    }

    func perform(_ request: URLRequest) async throws -> (sources: [ResearchSource], mills: Int) {
        do {
            let (data, status) = try await transport(request)
            if status == 401 || status == 403 { throw ExaError.key }
            guard status == 200 else { throw ExaError.unavailable }
            let response = try JSONDecoder().decode(Response.self, from: data)
            let preview = request.url?.path == "/contents"
            let mills = Int(min(10_000_000, max(0, (response.costDollars?.total ?? 0) * 1000)).rounded(.up))
            if preview {
                let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                let requested = (body?["urls"] as? [String])?.first
                guard let statuses = response.statuses, statuses.count == 1, statuses[0].status == "success",
                      statuses[0].id == requested, response.results.count == 1 else { return ([], mills) }
            }
            // Exa excerpts are for comparison only. Collect must
            // obtain a permitted copy from the original site before saving content.
            let sources: [ResearchSource] = response.results.prefix(10).compactMap { item in
                guard let url = URL(string: item.url), NativeArticleExtractor.isEligiblePublicURL(url),
                      let host = url.host else { return nil }
                let excerpts = preview ? item.text.map { [$0] } : item.highlights
                return ResearchSource(
                    url: url, title: String((item.title ?? host).prefix(512)), publisher: host,
                    author: item.author.map { String($0.prefix(256)) },
                    publishedDate: item.publishedDate.map { String($0.prefix(32)) },
                    excerpts: (excerpts ?? []).prefix(3).map { String($0.prefix(1200)) }.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                )
            }
            return (sources, mills)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as ExaError {
            throw error
        } catch {
            throw ExaError.unavailable
        }
    }
}
