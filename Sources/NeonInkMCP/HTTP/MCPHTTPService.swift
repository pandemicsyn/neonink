import NeonInkCore
import Synchronization

/// A synchronous file operation can outlive its HTTP connection while waiting
/// for a lock. Check the endpoint lifetime again inside each mutation gate.
final class MCPServiceLifetime: Sendable {
    private let active = Mutex(true)

    func invalidate() {
        active.withLock { $0 = false }
    }

    func check() throws {
        try Task.checkCancellation()
        guard active.withLock({ $0 }) else { throw CancellationError() }
    }
}

/// One lifetime of the app's local endpoint. Pausing or changing the credentials
/// retires the entire service, including its open subscription streams.
public actor MCPHTTPService {
    public enum StartError: Error {
        case invalidConfiguration
        case alreadyStarted
    }

    private let lifetime = MCPServiceLifetime()
    private let listener: MCPHTTPListener
    private let router: MCPHTTPRouter
    private let validToken: Bool
    private var startup: Task<Int, Error>?
    private var shutdown: Task<Void, Never>?

    public init(
        handler: MCPLiveToolHandler,
        token: String,
        desktopToken: String? = nil,
        onEvent: @escaping MCPHTTPObserver = { _ in }
    ) {
        listener = MCPHTTPListener(configuration: .init(maxBodyBytes: min(handler.limits.maxMessageBytes, MCPInputLimits.default.maxMessageBytes)))
        validToken = token.utf8.count >= 32 && token.utf8.allSatisfy { (33...126).contains($0) && $0 != 0x2C }
            && (desktopToken.map(KeychainMCPTokenStore.isValidHeaderSafeToken) ?? true)
        var scoped = handler
        scoped.lifetime = lifetime
        router = MCPHTTPRouter(handler: scoped, limits: scoped.limits, token: token, desktopToken: desktopToken, onEvent: onEvent)
    }

    /// Port zero is used by isolated tests to request an ephemeral port.
    @discardableResult
    public func start(port: Int) async throws -> Int {
        guard validToken, port == 0 || (1024...65535).contains(port) else {
            throw StartError.invalidConfiguration
        }
        guard startup == nil, shutdown == nil else { throw StartError.alreadyStarted }
        let task = Task { [listener, router] in
            try await listener.start(port: port) { request, boundPort in
                await router.handle(request, port: boundPort)
            }
        }
        startup = task
        do {
            let port = try await task.value
            guard shutdown == nil, !Task.isCancelled else { throw CancellationError() }
            return port
        } catch {
            await stop()
            throw error
        }
    }

    public func notifyLibrariesChanged() async {
        guard startup != nil, shutdown == nil else { return }
        await router.notifyLibrariesChanged()
    }

    public func stop() async {
        if let shutdown {
            await shutdown.value
            return
        }
        lifetime.invalidate()
        let task = Task { [startup, listener, router] in
            // A bind racing with Quit must not leave a live endpoint behind.
            _ = await startup?.result
            await listener.stop()
            await router.stop()
        }
        shutdown = task
        await task.value
    }
}
