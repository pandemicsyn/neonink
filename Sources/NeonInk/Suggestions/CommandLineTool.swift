import Foundation
import NeonInkKit
import Synchronization

/// Finds and runs a tool someone already installed. Apps opened from Finder don’t get Terminal’s PATH.
struct CommandLineTool: Sendable {
    let command: String
    let title: String
    var directories: [URL] = CommandLineTool.usualDirectories

    static var usualDirectories: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let inherited = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { URL(fileURLWithPath: String($0)) }
        let usual = [".local/bin", ".claude/local", ".npm-global/bin", ".bun/bin", ".volta/bin"].map { home.appendingPathComponent($0) }
            + ["/opt/homebrew/bin", "/usr/local/bin"].map { URL(fileURLWithPath: $0) }
        let versions = home.appendingPathComponent(".nvm/versions/node")
        let node = ((try? FileManager.default.contentsOfDirectory(atPath: versions.path)) ?? [])
            .sorted { $0.localizedStandardCompare($1) == .orderedDescending }
            .map { versions.appendingPathComponent($0).appendingPathComponent("bin") }
        return usual + inherited + node
    }

    var executable: URL? {
        directories.map { $0.appendingPathComponent(command) }.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    func environment(for executable: URL) -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        // Leave out everything else, including keys and variables that would change which account pays.
        var environment = inherited.filter {
            ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "CLAUDE_CONFIG_DIR", "CODEX_HOME"].contains($0.key)
        }
        let search = [executable.deletingLastPathComponent().path] + directories.map(\.path) + ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]
        environment["PATH"] = search.joined(separator: ":")
        return environment
    }

    /// Runs in an empty private folder, away from any project’s instructions.
    func start(_ arguments: [String]) throws -> JSONLineProcess {
        guard let executable else { throw SuggestionError.notInstalled(title) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("NeonInk-Suggestions")
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            return try JSONLineProcess(executable: executable, arguments: arguments, environment: environment(for: executable), folder: folder)
        } catch { throw SuggestionError.unavailable }
    }
}

/// Runs `work` until it answers, the time is up or the caller cancels. The caller never waits for a stuck helper.
/// Cancelled work finishes cleaning up on its own.
func answer<Value: Sendable>(within limit: Duration, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
    let (outcomes, outcome) = AsyncStream.makeStream(of: Result<Value, any Error>.self, bufferingPolicy: .bufferingOldest(1))
    let task = Task { try await work() }
    Task { await outcome.yield(task.result) }
    let deadline = Task {
        try await Task.sleep(for: limit)
        outcome.yield(.failure(SuggestionError.unavailable))
    }
    defer {
        deadline.cancel()
        task.cancel()
    }
    return try await withTaskCancellationHandler {
        // Ends without a value when the caller cancels.
        for await result in outcomes { return try result.get() }
        throw CancellationError()
    } onCancel: { task.cancel() }
}

/// A helper process that exchanges one JSON object per line.
final class JSONLineProcess: Sendable {
    private static let lineLimit = 4_000_000

    let lines: AsyncStream<Data>
    private let process: Process
    private let input: FileHandle
    private let endLines: @Sendable () -> Void
    /// A helper that stops reading fills the pipe. Waiting for it here keeps timeouts and Stop working.
    private let writing = DispatchQueue(label: "com.neonink.suggestions.input", qos: .userInitiated)

    init(executable: URL, arguments: [String], environment: [String: String], folder: URL) throws {
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.currentDirectoryURL = folder
        process.standardInput = input
        process.standardOutput = output
        // Errors can quote the note, so they’re never kept.
        process.standardError = FileHandle.nullDevice
        let (lines, continuation) = AsyncStream.makeStream(of: Data.self)
        let pending = Mutex(Data())
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                pending.withLock { if !$0.isEmpty { continuation.yield($0) } }
                continuation.finish()
                return
            }
            let overflow = pending.withLock { pending in
                pending.append(data)
                while let end = pending.firstIndex(of: 10) {
                    continuation.yield(Data(pending[pending.startIndex..<end]))
                    pending = Data(pending[pending.index(after: end)...])
                }
                return pending.count > Self.lineLimit
            }
            if overflow {
                handle.readabilityHandler = nil
                continuation.finish()
            }
        }
        // A helper that quits early must not take Neon Ink with it.
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw SuggestionError.unavailable }
        do { try process.run() } catch {
            output.fileHandleForReading.readabilityHandler = nil
            throw error
        }
        // Something the helper started can keep its output open after it quits.
        endLines = { [reading = output.fileHandleForReading] in
            reading.readabilityHandler = nil
            continuation.finish()
        }
        self.lines = lines
        self.process = process
        self.input = input.fileHandleForWriting
    }

    deinit { stop() }

    var isRunning: Bool { process.isRunning }
    var exitStatus: Int32? { process.isRunning ? nil : process.terminationStatus }

    /// Returns before the helper has read it. If it can’t be delivered the helper stops, which ends `lines`.
    /// `isWanted` runs right before writing, since text can wait behind a helper that stopped reading.
    func send(_ object: [String: Any], isWanted: @escaping @Sendable () -> Bool = { true }) throws {
        guard var data = try? JSONSerialization.data(withJSONObject: object) else { throw SuggestionError.unavailable }
        data.append(10)
        writing.async { [data, input, process] in
            guard process.isRunning, isWanted() else { return }
            do { try input.write(contentsOf: data) } catch { Self.stop(process) }
        }
    }

    func stop() {
        endLines()
        Self.stop(process)
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        process.terminate()
        // A stuck helper can ignore the polite request.
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
    }
}
