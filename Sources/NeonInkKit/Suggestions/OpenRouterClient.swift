import Foundation

public enum SuggestionError: LocalizedError, Equatable {
    case key, keychain, credits, busy, model, privacy, notAllowed, noAnswer, unavailable, storage, notChatGPT, chatGPTAccountChanged, unverifiedClaudePlan, folder
    case notInstalled(String), signedOut(String), usageLimit(String), outdated(String)

    public var errorDescription: String? {
        switch self {
        case .key: "OpenRouter didn’t accept your key. Remove it and paste a new one."
        case .keychain: "Neon Ink couldn’t use Keychain. Make sure it’s unlocked, then try again."
        case .credits: "Your OpenRouter key has no credit left. Add credits or raise the key’s limit."
        case .busy: "The service is limiting requests. Suggestions will resume shortly."
        case .model: "This model isn’t available. Choose another one."
        case .privacy: "OpenRouter has no provider for this model that meets your privacy settings. Choose another model."
        case .notAllowed: "OpenRouter blocked this request. Check your key’s restrictions and your OpenRouter privacy settings."
        case .noAnswer: "No suggestion came back. Try again. If that doesn’t help, choose another service or model."
        case .unavailable: "The service couldn’t be reached. Suggestions will resume when it’s back."
        case .storage: "Neon Ink couldn’t save Writing settings. Check your disk, then try again."
        case .notInstalled(let name): "Neon Ink couldn’t find \(name). Install it, then try again."
        case .usageLimit(let name): "You’ve reached your usage limit in \(name). Suggestions will resume after it resets."
        case .folder: "Neon Ink can’t reach this library’s folder. Reconnect it, then try again."
        case .outdated(let name): "\(name) can’t use the model Neon Ink asks for. Update \(name), then try again."
        case .notChatGPT: "Codex isn’t signed in with ChatGPT. Sign in with ChatGPT from Terminal, then try again."
        case .chatGPTAccountChanged: "Your ChatGPT account changed. Try again to use the new account."
        case .unverifiedClaudePlan: "We couldn’t confirm your Claude plan. Check your account in Settings → Writing or choose another service."
        case .signedOut(let name): "\(name) isn’t signed in. Sign in from Terminal, then try again."
        }
    }

    /// Problems only the reader can fix wait longer before another request.
    var pause: Duration {
        switch self {
        case .chatGPTAccountChanged: .zero
        case .busy, .unavailable: .seconds(30)
        default: .seconds(300)
        }
    }
}

public struct SuggestionModel: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    /// How OpenRouter should limit thinking. Nil for models that don’t think.
    let reasoning: Reasoning?
    let promptPrice: Double?
    let completionPrice: Double?
    public var supportsTools: Bool? = nil

    enum Reasoning: Codable, Sendable, Equatable {
        case off
        case effort(String)
    }

    /// Thinking takes seconds, by which time most people are typing again.
    public var alwaysThinks: Bool {
        if case .effort = reasoning { return true }
        return false
    }

    /// Based on 650 tokens in and 30 out. Nil when the price is unknown or thinking makes it unpredictable.
    public var dollarsPerThousand: Double? {
        guard !alwaysThinks, let promptPrice, let completionPrice, promptPrice >= 0, completionPrice >= 0 else { return nil }
        return (650 * promptPrice + 30 * completionPrice) * 1000
    }
}

struct OpenRouterClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)
    static let base = URL(string: "https://openrouter.ai/api/v1/")!
    var transport: Transport = send

    static func send(_ request: URLRequest) async throws -> (Data, Int) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = request.timeoutInterval
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, data.count < 20_000_000 else { throw SuggestionError.unavailable }
        return (data, http.statusCode)
    }

    static func request(_ request: SuggestionRequest, model: SuggestionModel, routing: SuggestionRouting, key: String) throws -> URLRequest {
        try self.request(system: SuggestionPrompt.system, user: SuggestionPrompt.user(request), model: model,
                         routing: routing, key: key, tokens: model.alwaysThinks ? 2000 : 120, timeout: 15)
    }

    static func request(system: String, user: String, model: SuggestionModel, routing: SuggestionRouting,
                        key: String, tokens: Int, timeout: TimeInterval) throws -> URLRequest {
        // Skip companies that may keep the text.
        var provider = ["data_collection": "deny"]
        // A suggestion is a few words, so the first one matters more than how fast the rest follow.
        // Leaving this out gives OpenRouter’s own balance of price, speed and reliability.
        if routing == .speed { provider["sort"] = "latency" }
        let body: [String: Any] = [
            "model": model.id,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user]
            ],
            "temperature": 0.2,
            "max_tokens": tokens,
            "provider": provider
        ]
        return try request(body: body, model: model, key: key, timeout: timeout)
    }

    static func request(body input: [String: Any], model: SuggestionModel, key: String, timeout: TimeInterval) throws -> URLRequest {
        var body = input
        switch model.reasoning {
        case .off: body["reasoning"] = ["enabled": false]
        case .effort(let effort): body["reasoning"] = ["effort": effort, "exclude": true] as [String: Any]
        case nil: break
        }

        var result = URLRequest(url: base.appendingPathComponent("chat/completions"))
        result.timeoutInterval = timeout
        result.httpMethod = "POST"
        result.setValue("application/json", forHTTPHeaderField: "Content-Type")
        result.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        result.httpBody = try JSONSerialization.data(withJSONObject: body)
        return result
    }

    private struct Completion: Decodable {
        struct Failure: Decodable {
            struct Metadata: Decodable { let error_type: String? }
            let code: Int?
            let message: String?
            let metadata: Metadata?
        }

        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message?
            let finish_reason: String?
            let error: Failure?
        }

        let choices: [Choice]?
        let error: Failure?
    }

    func complete(_ request: URLRequest, requireComplete: Bool = false) async throws -> String {
        let data = try await checkedResponse(request)
        if data.isEmpty { return "" }
        let choice = try JSONDecoder().decode(Completion.self, from: data).choices?.first
        if requireComplete, choice?.finish_reason != "stop" { throw UtilityRequest.Failure.response }
        return choice?.message?.content ?? ""
    }

    func checkedResponse(_ request: URLRequest) async throws -> Data {
        let (data, status) = try await perform(request, meter: RequestMeter.current)
        if let meter = RequestMeter.current {
            struct Receipt: Decodable {
                struct Usage: Decodable { let total_tokens: Int?; let cost: Double? }
                let usage: Usage
            }
            let usage = try? JSONDecoder().decode(Receipt.self, from: data).usage
            meter.report(tokens: usage?.total_tokens, dollars: usage?.cost, accumulate: true)
        }
        let response = try? JSONDecoder().decode(Completion.self, from: data)
        let choice = response?.choices?.first
        // OpenRouter can report a provider’s failure inside a successful response, beside partial text.
        let failure = response?.error ?? choice?.error
        // A refusal is about one passage. The next pause can still work.
        if ["refusal", "content_policy_violation"].contains(failure?.metadata?.error_type) { return Data() }
        let message = failure?.message ?? ""
        switch failure == nil ? status : failure?.code ?? 502 {
        case 200: break
        case 401: throw SuggestionError.key
        case 402: throw SuggestionError.credits
        case 403:
            if message.localizedCaseInsensitiveContains("rate limit") { throw SuggestionError.busy }
            throw message.localizedCaseInsensitiveContains("limit exceeded") ? SuggestionError.credits : SuggestionError.notAllowed
        case 404: throw message.localizedCaseInsensitiveContains("policy") ? SuggestionError.privacy : SuggestionError.model
        case 400, 422: throw SuggestionError.model
        case 429: throw SuggestionError.busy
        default: throw SuggestionError.unavailable
        }
        guard let choice, choice.finish_reason != "error" else { throw SuggestionError.unavailable }
        return data
    }

    /// The public catalog. It needs no key, so none is sent.
    func models(now: Date = Date()) async throws -> [SuggestionModel] {
        let (data, status) = try await perform(URLRequest(url: Self.base.appendingPathComponent("models"), timeoutInterval: 15))
        guard status == 200, let catalog = try? JSONDecoder().decode(Catalog.self, from: data) else { throw SuggestionError.unavailable }
        let today = now.formatted(.iso8601.year().month().day())
        return catalog.data.compactMap { $0.value?.model(today: today) }
    }

    private func perform(_ request: URLRequest, meter: RequestMeter? = nil) async throws -> (Data, Int) {
        // A timeout or cancellation may have reached the model. A refused
        // connection or an explicit client rejection did not.
        var potentiallyBilled = true
        defer { if potentiallyBilled { meter?.sent() } }
        do {
            let result = try await transport(request)
            if (400..<500).contains(result.1), result.1 != 408 { potentiallyBilled = false }
            return result
        } catch let error as URLError where [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code) {
            potentiallyBilled = false
            throw SuggestionError.unavailable
        } catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch { throw SuggestionError.unavailable }
    }
}

/// One unusual entry shouldn’t hide every other model.
private struct Lenient<Value: Decodable>: Decodable {
    let value: Value?
    init(from decoder: any Decoder) throws { value = try? Value(from: decoder) }
}

private struct Catalog: Decodable {
    let data: [Lenient<Entry>]

    struct Entry: Decodable {
        struct Architecture: Decodable {
            let input_modalities, output_modalities: [String]
        }

        struct Pricing: Decodable { let prompt, completion: String? }
        struct Reasoning: Decodable {
            let mandatory: Bool?
            let supported_efforts: [String]?
        }

        let id, name: String
        let architecture: Architecture
        let pricing: Pricing?
        let reasoning: Reasoning?
        let supported_parameters: [String]?
        let expiration_date: String?

        func model(today: String) -> SuggestionModel? {
            // Batch models answer hours later.
            guard architecture.input_modalities.contains("text"), architecture.output_modalities == ["text"],
                  !id.hasSuffix(":batch"), expiration_date.map({ $0 > today }) ?? true else { return nil }
            let efforts = ["minimal", "low", "medium", "high", "xhigh", "max"]
            return SuggestionModel(id: id, name: name, reasoning: reasoning.map { reasoning in
                guard reasoning.mandatory == true else { return .off }
                return .effort(efforts.first { reasoning.supported_efforts?.contains($0) == true } ?? "low")
            }, promptPrice: pricing?.prompt.flatMap(Double.init), completionPrice: pricing?.completion.flatMap(Double.init),
            supportsTools: supported_parameters?.contains("tools"))
        }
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
