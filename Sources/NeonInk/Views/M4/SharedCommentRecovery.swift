import NeonInkCore
import SwiftUI

struct SharedCommentRecovery: View {
    struct Session: Hashable, Sendable {
        let documentID: DocumentID
        let version: ReviewRevisionToken
        let library: LibraryRecord

        @MainActor init?(store: AppStore) {
            guard store.showOutline, !store.isDistractionFree, store.selectedInspectorTab == .review,
                  !store.isLoadingDocument, let loaded = store.loadedDocument,
                  loaded.id == store.currentDocumentID, loaded.contentRevision == store.currentDocumentRevision,
                  let context = store.documentReview.state.document,
                  context.documentID == DocumentReviewFormatting.documentKey(for: loaded.id),
                  context.availability.isAvailable, context.totalSharedThreadCount == 0,
                  context.version.currentRevision.revision == loaded.contentRevision,
                  !store.offlineLibraryIDs.contains(loaded.id.libraryID),
                  var library = store.library(for: loaded.id.libraryID) else { return nil }
            // Scrolling and reading history must not restart the lookup or dismiss confirmation.
            library.readingPositions = [:]
            library.documentFolds = nil
            library.lastDocumentPath = nil
            self.library = library
            documentID = loaded.id
            version = context.version.currentRevision
        }

        @MainActor func restoreAfterConfirmation(in store: AppStore) async throws -> Bool {
            guard !Task.isCancelled, Session(store: store) == self else { return false }
            let result = try await store.sharedCommentStore.applyReconciliation(
                restores: [documentID: version.revision]
            ) {
                guard case .matches = ReviewDocumentVerifier.verify(
                    documentID: documentID, in: library, expectedRevision: version.revision
                ) else { throw CancellationError() }
                try Task.checkCancellation()
            }
            return result.didMutate
        }
    }

    let store: AppStore
    let session: Session
    @State private var available = false
    @State private var confirming = false
    @State private var restoring = false
    @State private var failed = false

    var body: some View {
        VStack {
            if available {
                Button("Restore Shared Comments…") { confirming = true }
                    .padding(8)
                    .alert("Restore shared comments for this revision?", isPresented: $confirming) {
                        Button("Cancel", role: .cancel) {}
                        Button("Restore and Share") { restoring = true }
                    } message: {
                        Text("Agents with read access to this library can read the restored comments.")
                    }
            } else if failed {
                Text("Couldn’t restore shared comments. Reopen Review to check again.")
                    .font(.callout)
                    .padding(8)
            }
        }
        .task(id: restoring) {
            guard restoring else {
                let found = try? await store.sharedCommentStore.hasRecoverableThreads(
                    for: session.documentID, revision: session.version.revision
                )
                guard !Task.isCancelled, Session(store: store) == session else { return }
                available = found == true
                return
            }
            guard available, !Task.isCancelled, Session(store: store) == session else { return }
            // Consume confirmation before suspension, even if SwiftUI restarts this task.
            available = false
            let restored = try? await session.restoreAfterConfirmation(in: store)
            guard !Task.isCancelled, Session(store: store) == session else { return }
            failed = restored != true
            await store.documentReview.refresh()
        }
    }
}
