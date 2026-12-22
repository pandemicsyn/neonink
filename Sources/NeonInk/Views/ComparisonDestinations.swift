import NeonInkCore
import SwiftUI

/// Each comparison names both endpoints. Choosing a pair never changes the pinned review baseline.
struct ComparisonDestinations: View {
    let store: AppStore
    var beforeOpen: () -> Void = {}

    var body: some View {
        Menu("Compare", systemImage: "arrow.left.arrow.right") {
            if store.loadedDocument?.format == .markdown {
                Button("Compare Draft with Saved File") {
                    beforeOpen()
                    store.sourceEditor.beginEditing(recoverForComparison: true)
                }.disabled(!store.sourceEditor.hasRecoverableDraft || !store.sourceEditor.canBeginEditing)
            }
            Button("Compare with Last Read Version") {
                beforeOpen()
                store.isDocumentChangesPresented = true
            }.disabled(!store.canCompareCurrentDocumentChanges)
            if let doc = store.documentReview.state.document, let baseline = doc.version.baseline {
                if baseline.revision.revision == doc.version.currentRevision.revision {
                    Label("Same text as the review version", systemImage: "equal.circle")
                    Button("Review Comparison Options…") { beforeOpen(); store.selectInspector(.review) }
                } else {
                    Button("Compare with Review Version") {
                        beforeOpen()
                        store.documentReview.send(.compareWithBaseline(documentID: doc.documentID,
                                                                       baselineID: baseline.id, currentRevision: doc.version.currentRevision))
                    }.disabled(!baseline.canCompare)
                }
            } else {
                Button("Review Comparison Options…") { beforeOpen(); store.selectInspector(.review) }
            }
        }.menuStyle(.borderlessButton).fixedSize()
    }
}

struct DraftRecoveryBanner: View {
    let store: AppStore
    let deferRecovery: () -> Void

    var body: some View {
        let lead = Label("Your draft and the file have both changed", systemImage: "doc.on.doc")
            .font(.callout.weight(.medium))
        let choices = HStack(spacing: 12) {
            Button("Compare Draft with Saved File") {
                store.sourceEditor.beginEditing(recoverForComparison: true)
            }.buttonStyle(.borderedProminent).disabled(!store.sourceEditor.canBeginEditing)
            ComparisonDestinations(store: store)
            Button("Later", action: deferRecovery)
                .help("Keep the draft and leave reading and review status unchanged")
        }.controlSize(.small)
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) { lead.fixedSize(); Spacer(); choices.fixedSize() }
            VStack(alignment: .leading, spacing: 8) { lead; choices }
        }.padding(.horizontal, 14).padding(.vertical, 9)
    }
}
