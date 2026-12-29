import FluidAudio
import Foundation
import Observation

@MainActor @Observable
final class DictationModels {
    enum Provider: String, CaseIterable {
        case apple = "Apple Speech"
        case parakeet = "Parakeet Unified English"
    }

    private let root: URL
    private var directory: URL { root.appendingPathComponent(Repo.parakeetUnified.folderName) }
    var provider: Provider {
        didSet {
            if provider == .apple { releaseModel() }
            UserDefaults.standard.set(provider.rawValue, forKey: "dictation.provider")
        }
    }

    private(set) var installed: Bool
    private(set) var progress: Double?
    private(set) var canceling = false
    private var download: Task<Void, Never>?
    var error: String?

    init(root: URL = URL.applicationSupportDirectory.appendingPathComponent("Neon Ink/Models")) {
        self.root = root
        // Only reclaim our own interrupted staging directories, never a running instance’s.
        let prefix = ".parakeet-download-"
        for url in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            let name = url.lastPathComponent
            if name.hasPrefix(prefix), let pid = Int32(name.dropFirst(prefix.count)), pid > 0,
               kill(pid, 0) == -1, errno == ESRCH { try? FileManager.default.removeItem(at: url) }
        }
        let exists = FileManager.default.fileExists(atPath: root.appendingPathComponent(Repo.parakeetUnified.folderName).path)
        installed = exists
        provider = exists && UserDefaults.standard.string(forKey: "dictation.provider") == Provider.parakeet.rawValue ? .parakeet : .apple
    }

    @ObservationIgnored private var warmModel: StreamingUnifiedAsrManager?
    @ObservationIgnored private var expiry: Task<Void, Never>?

    private func releaseModel() {
        expiry?.cancel()
        warmModel = nil
    }

    private func keepWarm(_ manager: StreamingUnifiedAsrManager) {
        guard installed, provider == .parakeet else { return }
        releaseModel()
        warmModel = manager
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            if !Task.isCancelled { self?.warmModel = nil }
        }
    }

    func makeProvider() -> any TranscriptionProvider {
        switch provider {
        case .apple: return AppleTranscription()
        case .parakeet:
            let warmed = warmModel
            releaseModel()
            return ParakeetTranscription(directory: directory, warmed: warmed) { [weak self] in self?.keepWarm($0) }
        }
    }

    func install() {
        guard !installed, download == nil else { return }
        let staging = root.appendingPathComponent(".parakeet-download-\(getpid())")
        progress = 0
        error = nil
        download = Task {
            defer {
                try? FileManager.default.removeItem(at: staging)
                progress = nil
                canceling = false
                download = nil
            }
            do {
                let manager = StreamingUnifiedAsrManager()
                try await manager.loadModels(to: staging) { update in
                    Task { @MainActor in
                        guard let progress = self.progress else { return }
                        self.progress = max(progress, min(1, update.fractionCompleted * 2))
                    }
                }
                try Task.checkCancellation()
                try FileManager.default.moveItem(at: staging.appendingPathComponent(Repo.parakeetUnified.folderName), to: directory)
                installed = true
                provider = .parakeet
                keepWarm(manager)
            } catch {
                if !Task.isCancelled { self.error = "Couldn’t install Parakeet. Check your connection and free space, then try again." }
            }
        }
    }

    func cancel() {
        guard let download else { return }
        canceling = true
        download.cancel()
    }

    func remove() {
        guard installed else { return }
        do {
            try FileManager.default.removeItem(at: directory)
            installed = false
            provider = .apple
            error = nil
        } catch {
            self.error = "Couldn’t remove Parakeet. Check your Mac’s file permissions and try again."
        }
    }
}
