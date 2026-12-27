import Foundation
import NeonInkCore

/// Offers Read when Live can’t apply a set of folds. Read opens only from the button.
@MainActor
final class LiveLimitNotice {
    private weak var store: AppStore?
    private let documentID: DocumentID
    private var banner: UUID?

    init(store: AppStore, documentID: DocumentID) {
        self.store = store
        self.documentID = documentID
    }

    func show(_ message: String) {
        banner = store?.banners.showBanner(message, action: .init(title: "Switch to Read") { [weak store, documentID] in
            guard let store, store.currentDocumentID == documentID, store.sourceEditor.mode == .live else { return }
            store.sourceEditor.readCurrentParagraph()
        })
    }

    /// The editor can detach during a SwiftUI update, so publish afterwards.
    func withdraw() {
        guard let banner else { return }
        self.banner = nil
        DispatchQueue.main.async { [weak store] in
            if store?.banners.statusBanner?.id == banner { store?.banners.dismissBanner() }
        }
    }
}
