import Foundation
import NeonInkCore
import Observation

public struct StatusBanner: Identifiable, Equatable {
    public enum Kind: Equatable {
        case info
        case warning
    }

    public let id = UUID()
    public let kind: Kind
    public let message: String
    public let detail: String?

    public init(kind: Kind, message: String, detail: String? = nil) {
        self.kind = kind
        self.message = message
        self.detail = detail
    }
}

@MainActor @Observable final class BannerStore {
    var statusBanner: StatusBanner?
    @ObservationIgnored private var bannerDismissTask: Task<Void, Never>?

    // MARK: - Status Banner

    func showBanner(_ message: String, detail: String? = nil, kind: StatusBanner.Kind = .info) {
        let banner = StatusBanner(kind: kind, message: message, detail: detail)
        statusBanner = banner
        setDetailsVisible(false, forBanner: banner.id)
    }

    func setDetailsVisible(_ visible: Bool, forBanner id: UUID) {
        guard statusBanner?.id == id else { return }
        bannerDismissTask?.cancel()
        if visible {
            bannerDismissTask = nil
            return
        }
        bannerDismissTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.statusBanner = nil
        }
    }

    func dismissBanner() {
        bannerDismissTask?.cancel()
        statusBanner = nil
    }
}
