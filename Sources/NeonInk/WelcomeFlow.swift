import Foundation
import Observation

@MainActor
@Observable
final class WelcomeFlow {
    enum Step {
        case welcome, appearance
    }

    private(set) var step: Step = .welcome
    private(set) var isComplete: Bool
    @ObservationIgnored var onComplete: (() -> Void)?
    // Only the initial, interactive choice offers model setup. A relaunch, a
    // file from Finder or a later library addition goes straight to the reader.
    var setupLibraryID: UUID?
    var tour: FieldNotesTour?
    var isPreparingSample = false
    var sampleCopy: UUID?
    var sampleRecovery: URL?
    @ObservationIgnored var preparation: Task<Void, Never>?

    func chooseAgain() {
        setupLibraryID = nil
        isComplete = false
        step = .welcome
    }

    init(isComplete: Bool, sampleCopy: UUID? = nil) {
        self.sampleCopy = sampleCopy
        self.isComplete = isComplete
    }

    private var didOfferMusic = false

    func shouldStartMusic(active: Bool, muted: Bool) -> Bool {
        guard active, !isComplete, !didOfferMusic else { return false }
        didOfferMusic = true
        return !muted
    }

    var canGoBack: Bool { !isComplete && step != .welcome }

    func previewThemes() {
        guard !isComplete else { return }
        step = .appearance
    }

    func back() {
        guard canGoBack else { return }
        step = .welcome
    }

    func complete(persistImmediately: Bool = true) {
        guard !isComplete else { return }
        isComplete = true
        if persistImmediately { onComplete?() }
    }
}
