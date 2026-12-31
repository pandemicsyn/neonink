import Foundation
import Observation

@MainActor
@Observable
final class WelcomeFlow {
    var motionPaused = false
    private(set) var isComplete: Bool
    @ObservationIgnored var onComplete: (() -> Void)?
    /// Only the initial, interactive choice offers model setup. A relaunch, a
    /// file from Finder or a later library addition goes straight to the reader.
    var setupLibraryID: UUID? {
        didSet { pendingUpdatesStep = nil }
    }

    // Only keep the Field Notes choice while the optional updates screen is visible.
    var pendingUpdatesStep: Bool?
    var isPreparingSample = false
    var sampleCopy: UUID?
    var sampleRecovery: URL?
    @ObservationIgnored var preparation: Task<Void, Never>?

    func chooseAgain() {
        setupLibraryID = nil
        isComplete = false
    }

    init(isComplete: Bool, sampleCopy: UUID? = nil) {
        self.sampleCopy = sampleCopy
        self.isComplete = isComplete
    }

    func complete(persistImmediately: Bool = true) {
        guard !isComplete else { return }
        isComplete = true
        if persistImmediately { onComplete?() }
    }
}
