import NeonInkCore
import SwiftUI

/// Freeze both endpoints across dismissal. A rescan or a new baseline must not redirect the click.
struct ComparisonSwitch: Equatable {
    enum Target: Equatable {
        case lastRead(prior: String)
        case review(baselineID: String, current: ReviewRevisionToken)
    }

    let from: DocumentComparisonPair
    let documentID: DocumentID
    let current: String
    let target: Target

    var title: String {
        switch target {
        case .lastRead: return "Compare with Last Read Version"
        case .review: return "Compare with Review Version"
        }
    }

    @MainActor
    init?(from: DocumentComparisonPair, store: AppStore) {
        guard let id = store.currentDocumentID,
              let loaded = store.loadedDocument, loaded.id == id,
              loaded.contentRevision == store.currentDocumentRevision else { return nil }
        self.documentID = id
        self.current = loaded.contentRevision
        self.from = from
        let lastRead = store.currentDocumentComparison
        let review = store.documentReview.state.document
        let baseline = review?.version.baseline
        if from != .lastRead, let lastRead, lastRead.documentID == id,
           lastRead.currentRevision == current, lastRead.canDisplayDiff,
           lastRead.priorRevision != current,
           from != .reviewBaseline || lastRead.priorRevision != baseline?.revision.revision {
            self.target = .lastRead(prior: lastRead.priorRevision)
        } else if from != .reviewBaseline, let review, let baseline, baseline.canCompare,
                  review.documentID == DocumentReviewFormatting.documentKey(for: id),
                  review.version.currentRevision.revision == current, baseline.revision.revision != current,
                  from != .lastRead || baseline.revision.revision != lastRead?.priorRevision {
            self.target = .review(baselineID: baseline.id, current: review.version.currentRevision)
        } else {
            return nil
        }
    }

    @MainActor
    func open(in store: AppStore) {
        guard self == ComparisonSwitch(from: from, store: store) else {
            store.showBanner("The available revisions changed. Choose a comparison again.", kind: .warning)
            return
        }
        switch target {
        case .lastRead:
            store.isDocumentChangesPresented = true
        case .review(let baselineID, let revision):
            store.documentReview.send(.compareWithBaseline(documentID: DocumentReviewFormatting.documentKey(for: documentID),
                                                           baselineID: baselineID, currentRevision: revision))
        }
    }
}

struct ComparisonSheets: ViewModifier {
    let store: AppStore
    @State private var parentWidth: CGFloat = 0
    @State private var pending: ComparisonSwitch?

    private var presented: Bool {
        store.documentReview.comparison != nil || (store.isDocumentChangesPresented && store.canCompareCurrentDocumentChanges)
    }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat?.self) { [presented] proxy in
                presented ? nil : proxy.size.width
            } action: { width in
                if let width { parentWidth = width }
            }
            .sheet(isPresented: Binding(
                get: { presented },
                set: { if !$0 { close() } }
            ), onDismiss: {
                let next = pending
                pending = nil
                next?.open(in: store)
            }) {
                if let snapshot = store.documentReview.comparison {
                    sheet(snapshot)
                } else if let last = store.currentDocumentComparison, last.canDisplayDiff, let priorText = last.priorText {
                    sheet(ReviewBaselineSheet(pair: .lastRead, title: last.title, relativePath: last.relativePath,
                                              format: last.format, priorText: priorText, currentText: last.currentText,
                                              priorRevisionID: last.priorRevision, currentRevisionID: last.currentRevision,
                                              priorLabel: "Last Read (\(last.priorRevisionShortLabel))",
                                              currentLabel: "Current (\(last.currentRevisionShortLabel))"))
                }
            }
    }

    private func sheet(_ snapshot: ReviewBaselineSheet) -> some View {
        let alternate: ComparisonSwitch? = store.loadedDocument.flatMap { loaded in
            guard loaded.id.relativePath == snapshot.relativePath,
                  SourceTextCodec.utf8BytesEqual(loaded.sourceText, snapshot.currentText) else { return nil }
            return ComparisonSwitch(from: snapshot.pair, store: store)
        }
        let comparison = DocumentChangesView(
            title: snapshot.title,
            relativePath: snapshot.relativePath,
            format: snapshot.format,
            priorText: snapshot.priorText,
            currentText: snapshot.currentText,
            priorRevisionID: snapshot.priorRevisionID,
            currentRevisionID: snapshot.currentRevisionID,
            priorLabel: snapshot.priorLabel,
            currentLabel: snapshot.currentLabel,
            themeSnapshot: store.activeThemeSnapshot,
            onJumpToCurrentLine: { line, utf16Offset in
                close()
                store.jumpFromChangesView(lineNumber: line, utf16Offset: utf16Offset, comparedText: snapshot.currentText)
            },
            pair: snapshot.pair,
            alternateComparison: alternate.map { next in
                (title: next.title, open: {
                    pending = next
                    close()
                })
            },
            onClose: close
        )
        .frame(minWidth: 760, idealWidth: 920, minHeight: 540, idealHeight: 680)
        .preferredColorScheme(store.preferredSwiftUIColorScheme)
        return Group {
            if snapshot.format == .html {
                comparison
                    // Last-read snapshots are rebuilt on store updates, so their UUID is not stable.
                    .id([snapshot.relativePath, snapshot.priorRevisionID ?? snapshot.priorLabel,
                         snapshot.currentRevisionID ?? snapshot.currentLabel, snapshot.priorLabel])
                    .presentationSizing(ReportSheetSizing(parentWidth: parentWidth))
            } else {
                comparison
            }
        }
    }

    private func close() {
        store.isDocumentChangesPresented = false
        store.documentReview.dismissComparison()
    }
}

struct ReportSheetSizing: PresentationSizing {
    let parentWidth: CGFloat

    var width: CGFloat { min(1040, max(760, parentWidth - 64)) }

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        ProposedViewSize(width: width, height: 680)
    }
}
