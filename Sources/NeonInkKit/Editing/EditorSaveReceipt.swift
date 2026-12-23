import Foundation
import NeonInkCore

/// A human write can be confirmed before or after the reader finishes reloading.
/// Both tasks retain this receipt even when a newer save replaces it.
@MainActor
package final class EditorSaveReceipt {
    package let revision: String
    private let data: Data
    private let identity: FilesystemIdentity?
    package private(set) var acknowledgedState: ReviewDocumentState?

    package init(revision: String, data: Data, identity: FilesystemIdentity? = nil) {
        self.revision = revision
        self.data = data
        self.identity = identity
    }

    package func matches(_ document: DocumentSnapshot?) -> Bool {
        guard let document else { return false }
        return matches(revision: document.revision, identity: document.filesystemIdentity)
    }

    func matches(revision: String, identity: FilesystemIdentity?) -> Bool {
        self.revision == revision && (self.identity == nil || self.identity == identity)
    }

    /// Require both the monitor and the durable store to agree on the revision.
    package func acknowledge(_ id: DocumentID, snapshot: LibrarySnapshot, in store: ReviewInboxStore) async throws -> Bool {
        guard matches(snapshot.documents[id]) else { return false }
        let result = try await store.markRead(
            documentID: id,
            expectedRevision: revision,
            sourceText: String(data: data, encoding: .utf8)
        )
        guard case .applied(let state) = result else { return false }
        acknowledgedState = state
        return true
    }
}
