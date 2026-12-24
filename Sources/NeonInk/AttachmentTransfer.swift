import NeonInkCore
import NeonInkRendering
import SwiftUI

extension AppStore {
    /// A renderer's explicit image request stays in the reader. A regular link
    /// to that same file still opens the sheet and never starts a download.
    var linkSheet: LinkChoice? {
        get { pendingLinkChoice?.inlineImageDownload == nil ? pendingLinkChoice : nil }
        set {
            if pendingLinkChoice?.inlineImageDownload == nil { pendingLinkChoice = newValue }
        }
    }

    func presentAttachment(_ href: String, source: DocumentID, library: LibraryRecord) -> Bool {
        let download = AttachmentAction.target(href, from: source)
        guard let path = download ?? MarkdownAttachment.path(href, from: source.relativePath) else { return false }
        guard !offlineLibraryIDs.contains(library.id), !SearchExclusions.isExcluded(relativePath: path, in: library) else {
            unavailableReference(href, knownAttachment: true)
            return true
        }
        let target = DocumentID(libraryID: library.id, relativePath: path)
        pendingLinkChoice = LinkChoice(source: source, revision: currentDocumentRevision,
                                       href: href, candidates: [target], fragment: nil, library: library)
        return true
    }

    func canAccessAttachment(_ target: DocumentID, choice: LinkChoice) -> Bool {
        guard pendingLinkChoice?.id == choice.id, currentDocumentID == choice.source, currentDocumentRevision == choice.revision,
              choice.candidates.contains(target), target.isWikiAttachment, target.libraryID == choice.source.libraryID,
              let live = library(for: target.libraryID), !offlineLibraryIDs.contains(live.id),
              !SearchExclusions.isExcluded(relativePath: target.relativePath, in: live) else { return false }
        return WikiLibrary(library: live, source: choice.source) == WikiLibrary(library: choice.library, source: choice.source)
    }

    func refreshAttachments() {
        sourceEditor.readingPosition.view?.livePreview?.refreshAttachments()
        reRenderPreservingAnchor()
    }
}

@MainActor @Observable
final class AttachmentTransfer {
    enum State: Equatable {
        case checking, local, cloudOnly, downloading, missing, inaccessible, unavailable, failed, changed
    }

    private(set) var state: State = .checking

    func downloadInlineImage(store: AppStore, choice: LinkChoice) async {
        guard let target = choice.inlineImageDownload else { return }
        await update(store: store, choice: choice, target: target, download: true)
        guard !Task.isCancelled, store.pendingLinkChoice?.id == choice.id else { return }
        if state == .local || state == .changed { store.pendingLinkChoice = nil }
    }

    func update(store: AppStore, choice: LinkChoice, target: DocumentID, download: Bool) async {
        guard store.canAccessAttachment(target, choice: choice) else { state = .changed; return }
        let context = WikiLibrary(library: choice.library, source: choice.source)
        let drive = choice.drive
        let path = target.relativePath
        if download {
            state = .downloading
            do {
                try await drive.download(in: choice.library, relativePath: path) {
                    await store.canAccessAttachment(target, choice: choice)
                }
            } catch is CancellationError {
                if !Task.isCancelled { state = .changed }
                return
            } catch {
                guard !Task.isCancelled else { return }
                switch error as? ICloudDownloadError {
                case .missing: state = .missing
                case .inaccessible: state = .inaccessible
                case .unavailable: state = .unavailable
                default: state = .failed
                }
                return
            }
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(60))
        while !Task.isCancelled {
            let availability = await Task.detached {
                ICloudDrive.$current.withValue(drive) { context.availability(path) }
            }.value
            guard !Task.isCancelled else { return }
            guard store.canAccessAttachment(target, choice: choice) else { state = .changed; return }
            switch availability {
            case .local:
                if state != .checking { store.refreshAttachments() }
                state = .local
                return
            case .cloudOnly: state = .cloudOnly; return
            case .missing: state = .missing; return
            case .inaccessible:
                if context.isDirectory(path) {
                    store.pendingLinkChoice = nil
                    store.unavailableReference(choice.href, knownAttachment: true)
                } else { state = .inaccessible }
                return
            case .unavailable: state = .unavailable; return
            case .downloading:
                guard ContinuousClock.now < deadline else { state = .failed; return }
                state = .downloading
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }
}
