import Observation

@MainActor
@Observable
final class WelcomeFlow {
    enum Step {
        case welcome, appearance, folder
    }

    private(set) var step: Step
    private(set) var isComplete: Bool
    @ObservationIgnored var onComplete: (() -> Void)?

    init(isComplete: Bool) {
        self.isComplete = isComplete
        step = isComplete ? .folder : .welcome
    }

    private var didOfferMusic = false

    func shouldStartMusic(active: Bool, muted: Bool) -> Bool {
        guard active, !isComplete, !didOfferMusic else { return false }
        didOfferMusic = true
        return !muted
    }

    var canGoBack: Bool { !isComplete && step != .welcome }

    func advance() {
        switch step {
        case .welcome: step = .appearance
        case .appearance: step = .folder
        case .folder: break
        }
    }

    func back() {
        guard canGoBack else { return }
        step = step == .folder ? .appearance : .welcome
    }

    func skip() {
        complete()
    }

    func complete(persistImmediately: Bool = true) {
        guard !isComplete else { return }
        step = .folder
        isComplete = true
        if persistImmediately { onComplete?() }
    }
}
