import Foundation
import NeonInkCore

/// Decide how a published scan affects the reader without scheduling any work.
struct SnapshotReaderUpdate {
    private(set) var reload = false
    private(set) var banner: StatusBanner?

    init(id: DocumentID, reconciliation: LibraryReconciliation?, isInitialBaseline: Bool,
         renamed: Bool, namingOpenNote: Bool, awaitingContent: Bool,
         expectedRevision: String?, currentRevision: String?, loaded: LoadedDocument?) {
        guard let reconciliation else {
            reload = !isInitialBaseline && expectedRevision != nil && expectedRevision != currentRevision && loaded != nil
            return
        }
        let needsRefresh = loaded?.id != id || loaded?.format != id.format
        if reconciliation.removed.contains(id) {
            banner = StatusBanner(kind: .warning, message: "“\(id.fileName)” is no longer in this library. Check the folder and its exclusions.")
        } else if reconciliation.modified.contains(id) {
            reload = expectedRevision != currentRevision || needsRefresh
            if renamed {
                banner = StatusBanner(kind: .info, message: "Document renamed to “\(id.relativePath)” and updated on disk.")
            }
        } else if renamed {
            reload = needsRefresh && !awaitingContent
            if !namingOpenNote {
                banner = StatusBanner(kind: .info, message: "Document renamed to “\(id.relativePath)”.")
            }
        }
    }
}
