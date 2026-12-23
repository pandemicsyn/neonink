import AppKit
import Foundation

/// Coordinates editor draft flushing with existing bounded MCP server and library-removal
/// termination without altering bounded server shutdown semantics or allowing double replies.
///
/// Two-phase quit guarantee:
/// 1. If an unsaved editor draft needs flushing, flush it first (bounded by `draftFlushTimeout`)
///    BEFORE invoking `prepareShutdown()` (which irreversibly marks `AgentServerModel` terminating).
/// 2. If the draft flush fails or times out, cancel termination with a single `reply(false)`,
///    notify the UI (`onDraftFlushFailed`), and reset to `.idle` so later quit attempts still work.
/// 3. If no draft flush is needed—or once the draft flush succeeds—run the exact existing
///    `AppSceneCoordinator.beginBoundedTermination` server/library shutdown path and reply once.
@MainActor
final class ReaderWorkspaceQuitCoordinator {
    enum Phase: Equatable, Sendable {
        case idle
        case flushingDraft
        case shuttingDown
        case completedTermination
    }

    private struct ActiveFlush {
        let id: UInt64
        let task: Task<Bool, Never>
        let isWindowCloseOrigin: Bool
        var adoptedByQuit: Bool
    }

    private(set) var phase: Phase = .idle
    private(set) var hasInFlightWindowCloseFlush: Bool = false
    private(set) var lastWindowCloseFlushFailed: Bool = false

    private var activeFlushIDSequence: UInt64 = 0
    private var activeFlush: ActiveFlush?
    private var flushAttemptToken: UInt64 = 0
    private var flushAttemptTask: Task<Void, Never>?
    private var flushTimeoutTask: Task<Void, Never>?

    var hasInFlightDraftFlush: Bool {
        activeFlush != nil
    }

    var hasPendingOrFailedWindowCloseFlush: Bool {
        hasInFlightWindowCloseFlush || lastWindowCloseFlushFailed
    }

    isolated deinit {
        activeFlush?.task.cancel()
        flushAttemptTask?.cancel()
        flushTimeoutTask?.cancel()
    }

    /// Triggers a best-effort draft flush when the last window closes while the app stays alive
    /// in the menu bar (`agentServer.enabled == true`).
    func scheduleWindowCloseDraftFlush(
        flush: @escaping @MainActor () async -> Bool,
        onFailure: @escaping @MainActor () -> Void
    ) {
        guard phase == .idle, activeFlush == nil else {
            return
        }
        hasInFlightWindowCloseFlush = true
        lastWindowCloseFlushFailed = false

        let flushID = nextFlushID()
        let task = Task<Bool, Never> { @MainActor [weak self] in
            let succeeded = await flush()
            self?.finishActiveFlush(
                id: flushID,
                succeeded: succeeded,
                onWindowCloseFailure: onFailure
            )
            return succeeded
        }
        activeFlush = ActiveFlush(
            id: flushID,
            task: task,
            isWindowCloseOrigin: true,
            adoptedByQuit: false
        )
    }

    /// Handles `NSApplicationDelegate.applicationShouldTerminate(_:)` with draft-flush protection
    /// and single-reply guarantees.
    func handleApplicationShouldTerminate(
        sceneCoordinator: AppSceneCoordinator,
        needsDraftFlush: Bool,
        isDraftFlushCurrent: @escaping @MainActor () -> Bool = { true },
        draftFlushTimeout: Duration = .seconds(3),
        shutdownTimeout: Duration = .seconds(3),
        flushDraft: @escaping @MainActor () async -> Bool,
        onDraftFlushFailed: @escaping @MainActor () -> Void,
        prepareShutdown: @escaping @MainActor () -> Bool,
        runShutdownCleanup: @escaping @MainActor () async -> Void,
        reply: @escaping @MainActor (Bool) -> Void
    ) -> NSApplication.TerminateReply {
        switch phase {
        case .flushingDraft, .shuttingDown:
            return .terminateLater
        case .completedTermination:
            return .terminateNow
        case .idle:
            break
        }

        if sceneCoordinator.isTerminating {
            return sceneCoordinator.hasRepliedToTermination ? .terminateNow : .terminateLater
        }

        let requiresFlush = needsDraftFlush || hasPendingOrFailedWindowCloseFlush || activeFlush != nil
        guard requiresFlush else {
            return beginShutdownPhase(
                sceneCoordinator: sceneCoordinator,
                shutdownTimeout: shutdownTimeout,
                prepareShutdown: prepareShutdown,
                runShutdownCleanup: runShutdownCleanup,
                replyImmediately: false,
                reply: reply
            )
        }

        phase = .flushingDraft
        flushAttemptToken &+= 1
        let token = flushAttemptToken

        let sharedFlushTask: Task<Bool, Never>
        if var existing = activeFlush {
            existing.adoptedByQuit = true
            activeFlush = existing
            sharedFlushTask = existing.task
        } else {
            let flushID = nextFlushID()
            let task = Task<Bool, Never> { @MainActor [weak self] in
                let succeeded = await flushDraft()
                self?.finishActiveFlush(
                    id: flushID,
                    succeeded: succeeded,
                    onWindowCloseFailure: nil
                )
                return succeeded
            }
            activeFlush = ActiveFlush(
                id: flushID,
                task: task,
                isWindowCloseOrigin: false,
                adoptedByQuit: true
            )
            sharedFlushTask = task
        }

        flushAttemptTask = Task { @MainActor [weak self] in
            let succeeded = await sharedFlushTask.value
            guard !Task.isCancelled else { return }
            self?.completeDraftFlushAttempt(
                token: token,
                succeeded: succeeded && isDraftFlushCurrent(),
                sceneCoordinator: sceneCoordinator,
                shutdownTimeout: shutdownTimeout,
                onDraftFlushFailed: onDraftFlushFailed,
                prepareShutdown: prepareShutdown,
                runShutdownCleanup: runShutdownCleanup,
                reply: reply
            )
        }

        flushTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: draftFlushTimeout)
            guard !Task.isCancelled else { return }
            self?.completeDraftFlushAttempt(
                token: token,
                succeeded: false,
                sceneCoordinator: sceneCoordinator,
                shutdownTimeout: shutdownTimeout,
                onDraftFlushFailed: onDraftFlushFailed,
                prepareShutdown: prepareShutdown,
                runShutdownCleanup: runShutdownCleanup,
                reply: reply
            )
        }

        return .terminateLater
    }

    private func nextFlushID() -> UInt64 {
        activeFlushIDSequence &+= 1
        return activeFlushIDSequence
    }

    private func finishActiveFlush(
        id: UInt64,
        succeeded: Bool,
        onWindowCloseFailure: (@MainActor () -> Void)?
    ) {
        guard let current = activeFlush, current.id == id else {
            return
        }
        activeFlush = nil
        if current.isWindowCloseOrigin {
            hasInFlightWindowCloseFlush = false
            if !succeeded, !current.adoptedByQuit {
                lastWindowCloseFlushFailed = true
                if phase == .idle {
                    onWindowCloseFailure?()
                }
            }
        }
    }

    private func completeDraftFlushAttempt(
        token: UInt64,
        succeeded: Bool,
        sceneCoordinator: AppSceneCoordinator,
        shutdownTimeout: Duration,
        onDraftFlushFailed: @escaping @MainActor () -> Void,
        prepareShutdown: @escaping @MainActor () -> Bool,
        runShutdownCleanup: @escaping @MainActor () async -> Void,
        reply: @escaping @MainActor (Bool) -> Void
    ) {
        guard phase == .flushingDraft, token == flushAttemptToken else {
            return
        }
        flushAttemptToken &+= 1
        flushAttemptTask?.cancel()
        flushTimeoutTask?.cancel()
        flushAttemptTask = nil
        flushTimeoutTask = nil

        if !succeeded {
            lastWindowCloseFlushFailed = false
            phase = .idle
            onDraftFlushFailed()
            reply(false)
            return
        }

        lastWindowCloseFlushFailed = false
        _ = beginShutdownPhase(
            sceneCoordinator: sceneCoordinator,
            shutdownTimeout: shutdownTimeout,
            prepareShutdown: prepareShutdown,
            runShutdownCleanup: runShutdownCleanup,
            replyImmediately: true,
            reply: reply
        )
    }

    private func beginShutdownPhase(
        sceneCoordinator: AppSceneCoordinator,
        shutdownTimeout: Duration,
        prepareShutdown: @escaping @MainActor () -> Bool,
        runShutdownCleanup: @escaping @MainActor () async -> Void,
        replyImmediately: Bool,
        reply: @escaping @MainActor (Bool) -> Void
    ) -> NSApplication.TerminateReply {
        let shouldDeferShutdown = prepareShutdown()
        guard shouldDeferShutdown else {
            phase = .completedTermination
            if replyImmediately {
                reply(true)
            }
            return .terminateNow
        }

        phase = .shuttingDown
        let started = sceneCoordinator.beginBoundedTermination(
            timeout: shutdownTimeout,
            cleanup: runShutdownCleanup,
            reply: { [weak self] in
                self?.phase = .completedTermination
                reply(true)
            }
        )
        if !started {
            if replyImmediately, !sceneCoordinator.hasRepliedToTermination {
                phase = .completedTermination
                reply(true)
            }
            return sceneCoordinator.hasRepliedToTermination ? .terminateNow : .terminateLater
        }
        return .terminateLater
    }
}
