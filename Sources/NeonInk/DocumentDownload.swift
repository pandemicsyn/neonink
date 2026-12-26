import Foundation
import NeonInkCore
import NeonInkKit

/// Keep the entire route until the file arrives. In particular a retry must
/// still land on the requested heading, passage or history entry.
struct DocumentOpenRequest {
    enum Direction { case back, forward }
    let id: DocumentID
    var recordHistory = true
    var targetAnchor: ReadingAnchor?
    var targetSlug: String?
    var keepMiddlePane = false
    var userInitiated = true
    var passage: SearchResultRowItem?
    var navigation: NavigationEntry?
    var returningFromDraft = false
    var direction: Direction?
    var steps = 1
    var adjacent = false
    enum External { case noteLink, finder }
    var external: External?
    var confirmed = false
}

struct DocumentDownload {
    enum Phase: Equatable {
        case offered
        case waiting
        case ready
        case failed(ICloudDownloadError)
    }

    let request: DocumentOpenRequest
    let library: LibraryRecord
    var phase: Phase

    static func matches(_ library: LibraryRecord, _ live: LibraryRecord?) -> Bool {
        guard let live else { return false }
        return live.id == library.id && live.rootPath == library.rootPath &&
            live.rootIdentity == library.rootIdentity && live.exclusions == library.exclusions
    }
}

extension AppStore {
    func retryDocumentDownload() {
        guard let download = documentDownload, download.phase != .waiting else { return }
        cancelPendingOpen()
        guard DocumentDownload.matches(download.library, library(for: download.library.id)) else {
            showBanner("The library changed. Open the document again.", kind: .warning)
            return
        }
        var request = download.request
        request.userInitiated = true
        request.confirmed = true
        startDocumentOpen(request)
    }

    private func isCurrentScope(_ target: LibraryRecord, generation: UInt64) -> Bool {
        !Task.isCancelled && monitoringGeneration == generation &&
            DocumentDownload.matches(target, library(for: target.id))
    }

    private func canDownload(_ target: LibraryRecord, generation: UInt64) -> Bool {
        isCurrentScope(target, generation: generation) && !offlineLibraryIDs.contains(target.id)
    }

    func prepareDocument(_ request: DocumentOpenRequest, in library: LibraryRecord, generation: UInt64) async -> Bool {
        let id = request.id
        let drive = ICloudDrive.current
        let info = await Task.detached(priority: .userInitiated) {
            drive.metadata(in: library, relativePath: id.relativePath)
        }.value
        // A freshly authorized replacement can still be marked offline while
        // its Inbox baseline resets. The normal load pipeline joins that reset.
        guard isCurrentScope(library, generation: generation) else { return false }
        if info.isLocal {
            return await routeLocalDocument(request, in: library, generation: generation)
        }
        guard info.needsDownload else {
            if request.userInitiated {
                let reason = switch info.availability {
                case .missing: "Check the file name and location."
                case .inaccessible: "Check your access to the file."
                default: "Make the file available on this Mac in Finder."
                }
                showBanner("Couldn’t open “\(id.fileName)”. \(reason)", kind: .warning)
            }
            return false
        }
        if request.external == .noteLink, let windows = standaloneWindows {
            let url = library.rootURL.appendingPathComponent(id.relativePath, isDirectory: false)
            if let existing = windows.windows.values.first(where: { $0.target.url.standardizedFileURL == url.standardizedFileURL }) {
                windows.present(existing)
                existing.follow(request.navigation?.linkHeading)
                return false
            }
        }
        guard request.userInitiated, request.confirmed || (request.external != .noteLink && !request.adjacent) else {
            if request.external == .noteLink {
                guard canFollowNoteLink else { return false }
                closeWhatsNew()
            }
            if request.userInitiated || currentDocumentID == id || request.recordHistory {
                if currentDocumentID == id, loadedDocument == nil, !isLoadingDocument {
                    // Restore the intent, never an empty selection that would
                    // overwrite a saved anchor or create a phantom history entry.
                    currentDocumentID = nil
                }
                documentDownload = DocumentDownload(request: request, library: library, phase: .offered)
            }
            return false
        }
        guard canDownload(library, generation: generation) else {
            showBanner("Reconnect this library before downloading the document.", kind: .warning)
            return false
        }
        let originalText = sourceEditor.text
        let editSequence = sourceEditor.session.localEditSequence
        let writer = noteDrafts.active
        let draft = writer?.buffer
        documentDownload = DocumentDownload(request: request, library: library, phase: .waiting)
        do {
            try await drive.download(in: library, relativePath: id.relativePath) { [weak self] in
                await self?.canDownload(library, generation: generation) == true
            }
        } catch {
            guard !Task.isCancelled else { return false }
            if canDownload(library, generation: generation) {
                documentDownload?.phase = .failed(error as? ICloudDownloadError ?? .failed)
            } else {
                documentDownload = nil
            }
            return false
        }
        guard !Task.isCancelled else { return false }
        documentDownload = nil
        guard canDownload(library, generation: generation) else { return false }
        scanLibrary(id: library.id, forceFullHash: false)
        // Saving an unchanged draft can remove it while the download runs.
        // Follow the original writer's edits, even after autosave cleared
        // the dirty flag, instead of treating the save itself as typing.
        if (sourceEditor.session.localEditSequence != editSequence && sourceEditor.text != originalText) ||
            (noteDrafts.active != nil && noteDrafts.active !== writer) ||
            writer?.buffer.text != draft?.text || writer?.buffer.name != draft?.name {
            documentDownload = DocumentDownload(request: request, library: library, phase: .ready)
            return false
        }
        return await routeLocalDocument(request, in: library, generation: generation)
    }

    /// A library may have been added after a standalone edit. Check for a
    /// loose draft only once the file can be opened without materializing it.
    private func routeLocalDocument(_ request: DocumentOpenRequest, in library: LibraryRecord, generation: UInt64) async -> Bool {
        guard let external = request.external else { return true }
        let id = request.id
        if let windows = standaloneWindows {
            // Derive standalone identity from exactly the same canonical path as Finder.
            let canonical = await Task.detached(priority: .userInitiated) {
                WikiLibrary(library: library, source: id).file(id.relativePath)?.url
            }.value
            guard canDownload(library, generation: generation) else { return false }
            guard let canonical else {
                showBanner("Check the file location and your access, then open it again.", kind: .warning)
                return false
            }
            let target = MarkdownTarget(url: canonical, scope: library, id: id, connected: true)
            do {
                if try await windows.openIfStandalone(target, heading: request.navigation?.linkHeading) { return false }
            } catch {
                if !Task.isCancelled { showBanner(error.localizedDescription, kind: .warning) }
                return false
            }
            guard !windows.quitting, canDownload(library, generation: generation) else { return false }
        }
        if external == .noteLink {
            guard canFollowNoteLink else { return false }
            closeWhatsNew()
        }
        return true
    }

    private var canFollowNoteLink: Bool {
        guard sourceEditor.session.conflict == nil, !sourceEditor.hasUnpersistedBuffer, !sourceEditor.session.hasUnsavedChanges,
              noteDrafts.active == nil, !isDocumentChangesPresented else {
            showBanner("Finish your current edit or comparison, then open the link again.", kind: .warning)
            return false
        }
        return true
    }
}
