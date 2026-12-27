import Foundation
import NeonInkCore
import Observation

public struct StatusBanner: Identifiable, Equatable {
    public enum Kind: Equatable {
        case info
        case warning
    }

    /// Something to do about the message. The banner’s identity covers equality.
    struct Action: Equatable {
        let title: String
        let perform: @MainActor () -> Void

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.title == rhs.title }
    }

    public let id = UUID()
    public let kind: Kind
    public let message: String
    public let detail: String?
    let action: Action?

    public init(kind: Kind, message: String, detail: String? = nil) {
        self.init(kind: kind, message: message, detail: detail, action: nil)
    }

    init(kind: Kind, message: String, detail: String? = nil, action: Action?) {
        self.kind = kind
        self.message = message
        self.detail = detail
        self.action = action
    }
}

@MainActor @Observable final class BannerStore {
    var statusBanner: StatusBanner?
    @ObservationIgnored private var bannerDismissTask: Task<Void, Never>?

    // MARK: - Status Banner

    @discardableResult
    func showBanner(_ message: String, detail: String? = nil, kind: StatusBanner.Kind = .info, action: StatusBanner.Action? = nil) -> UUID {
        let banner = StatusBanner(kind: kind, message: message, detail: detail, action: action)
        statusBanner = banner
        setDetailsVisible(false, forBanner: banner.id)
        return banner.id
    }

    func setDetailsVisible(_ visible: Bool, forBanner id: UUID) {
        guard statusBanner?.id == id else { return }
        bannerDismissTask?.cancel()
        if visible {
            bannerDismissTask = nil
            return
        }
        // Leave time to read the message and reach its button.
        let duration: Duration = statusBanner?.action == nil ? .seconds(5) : .seconds(20)
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }

    func dismissBanner() {
        bannerDismissTask?.cancel()
        statusBanner = nil
    }
}
