import Darwin
import Foundation

package struct AttachmentResult: Sendable {
    package let markdown: String
    package let copies: [String]

    package init(markdown: String, copies: [String]) {
        self.markdown = markdown
        self.copies = copies
    }
}

package struct AttachmentWriter: Sendable {
    private typealias Guard = DocumentWritePathGuard
    private let context: WikiLibrary
    private let stateURL: URL
    private let draftParent: FilesystemIdentity?
    private let authorize: @Sendable () throws -> LibraryRecord
    private var library: LibraryRecord { context.library }
    private var note: String { context.source.relativePath }
    private var folder: String { (LibraryFileSystem.pathComponents(note).dropLast() + ["attachments"]).joined(separator: "/") }

    package init(context: WikiLibrary, stateURL: URL, draftParent: FilesystemIdentity? = nil) {
        self.context = context
        self.stateURL = stateURL
        self.draftParent = draftParent
        authorize = HumanMarkdownReadService.makeStateReauthorizer(libraryID: context.library.id, stateURL: stateURL)
    }

    package func insert(_ inputs: [AttachmentInput]) throws -> AttachmentResult {
        try write(inputs, reauthorize: authorize)
    }

    func write(_ inputs: [AttachmentInput], hooks: DocumentWriteHooks = .none, limits: AttachmentLimits = .init(),
               reauthorize: @Sendable () throws -> LibraryRecord) throws -> AttachmentResult {
        try ICloudDrive.withoutMaterializing {
            guard inputs.count <= limits.items else { throw AttachmentFailure.tooMany }
            guard !inputs.isEmpty else { throw AttachmentFailure.unsupported }
            let authorized = try reauthorize()
            guard context.source.libraryID == library.id, authorized.id == library.id else { throw AttachmentFailure.changed }
            let root = try Guard.openPinnedRootDirectory(for: authorized)
            defer { root.close() }
            try LibraryCreation.verify(library, authorized, root.fd)
            let parent = try noteParent(root)
            let now = Date()
            var total = 0
            let plans = try inputs.map { input in
                let plan = try input.plan(in: context, root: root, now: now, limits: limits)
                if case .copy(_, let data) = plan { total += data.count }
                guard total <= limits.batchBytes else { throw AttachmentFailure.tooLarge }
                return plan
            }
            // Serialize publication and rollback with library moves and other attachment batches.
            let lock = try LibraryMutationLock.acquire(root: root.identity, stateURL: stateURL, exclusive: true, timeout: limits.lockTimeout)
            defer { close(lock) }
            func check() throws {
                let current = try reauthorize()
                let fresh = try Guard.reopenAndVerifyRoot(for: current, expectedCanonicalRoot: root.canonicalRootURL, expectedIdentity: root.identity)
                defer { fresh.close() }
                try LibraryCreation.verify(library, current, fresh.fd)
                guard try noteParent(fresh) == parent else { throw AttachmentFailure.changed }
            }
            try check()
            var destination: OpenedParentDirectory?
            var created: [(String, FilesystemIdentity)] = []
            var complete = false
            defer {
                if let destination {
                    if !complete {
                        for (name, identity) in created {
                            Guard.safelyUnlinkTempFile(in: destination.fd, name: name, expectedIdentity: identity)
                        }
                        Guard.safelyRemoveCreatedDirectories(rootFD: root.fd, records: destination.createdDirectories)
                    }
                    destination.close()
                }
            }
            let paths = try plans.map { plan in
                let path: String
                switch plan {
                case .reference(let existing):
                    _ = try validate(existing, root: root)
                    path = existing
                case .copy(let name, let bytes):
                    _ = try validate(folder + "/" + name, root: root)
                    if destination == nil { destination = try openFolder(root, create: true) }
                    guard let destination else { throw AttachmentFailure.folder }
                    path = try publish(bytes, name: name, root: root, destination: destination, created: &created, hooks: hooks, check: check)
                }
                return path
            }
            // Resolve the actual spelling after publication, including an existing
            // differently cased Attachments directory on a case-insensitive volume.
            let references = try paths.map { path in
                guard let canonical = context.canonicalPath(path) else { throw AttachmentFailure.changed }
                return try MarkdownAttachment.reference(to: canonical, from: note)
            }
            try check()
            complete = true
            return AttachmentResult(markdown: references.joined(separator: "\n"), copies: created.map {
                let path = folder + "/" + $0.0
                return context.canonicalPath(path) ?? path
            })
        }
    }

    private func validate(_ path: String, root: OpenedRootDirectory) throws -> [String] {
        let parts = try Guard.validateComponents(path: path)
        try Guard.enforceExclusions(relativePath: path, components: parts, exclusions: library.exclusions,
                                    caseInsensitive: Guard.isRootCaseInsensitive(rootFD: root.fd))
        return parts
    }

    private func noteParent(_ root: OpenedRootDirectory) throws -> FilesystemIdentity {
        let parts = try validate(note, root: root)
        guard let leaf = parts.last, let parent = try Guard.walkToParentDirectory(rootFD: root.fd, directoryComponents: Array(parts.dropLast()),
                                                                                  relativePath: note, createMissing: false, stopOnMissingForPreview: false) else { throw AttachmentFailure.changed }
        defer { parent.close() }
        guard faccessat(parent.fd, ".", W_OK | X_OK, 0) == 0 else { throw AttachmentFailure.folder }
        if let draftParent {
            guard parent.identity == draftParent else { throw AttachmentFailure.changed }
        } else {
            guard case .regularFile = try Guard.inspectLeaf(in: parent.fd, fileName: leaf, relativePath: note) else { throw AttachmentFailure.changed }
            try Guard.verifyRegularFileWritable(in: parent.fd, fileName: leaf, relativePath: note)
        }
        return parent.identity
    }

    private func openFolder(_ root: OpenedRootDirectory, create: Bool) throws -> OpenedParentDirectory {
        guard let parent = try Guard.walkToParentDirectory(rootFD: root.fd, directoryComponents: LibraryFileSystem.pathComponents(folder),
                                                           relativePath: folder, createMissing: create, stopOnMissingForPreview: false) else { throw AttachmentFailure.folder }
        return parent
    }

    private func publish(_ data: Data, name: String, root: OpenedRootDirectory, destination: OpenedParentDirectory,
                         created: inout [(String, FilesystemIdentity)], hooks: DocumentWriteHooks, check: () throws -> Void) throws -> String {
        let fd = destination.fd
        guard faccessat(fd, ".", W_OK | X_OK, 0) == 0 else { throw AttachmentFailure.folder }
        let staged = try PinnedDocumentWriteTransaction.stageTempFile(parentFD: fd, bytes: data, isCreate: true, preserveMode: nil, hooks: hooks)
        defer { Guard.safelyUnlinkTempFile(in: fd, name: staged.name, expectedIdentity: staged.identity) }
        let stem = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        for index in 1...10000 {
            let leaf = index == 1 ? name : "\(stem) \(index).\(ext)"
            let path = folder + "/" + leaf
            _ = try validate(path, root: root)
            if LocalFileAccess.hasPlaceholder(in: fd, named: leaf) { continue }
            try hooks.beforeAtomicRename?()
            try check()
            let fresh = try openFolder(root, create: false)
            defer { fresh.close() }
            guard fresh.identity == destination.identity else { throw AttachmentFailure.changed }
            let temp = LocalFileAccess.openat(fd, staged.name, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
            guard temp >= 0 else { throw AttachmentFailure.changed }
            defer { close(temp) }
            guard Guard.regularFileIdentity(of: temp) == staged.identity else { throw AttachmentFailure.changed }
            do {
                _ = try PinnedDocumentWriteTransaction.publishExclusive(parentFD: fd, tempName: staged.name, name: leaf, hooks: hooks)
                created.append((leaf, staged.identity))
                return path
            } catch DocumentWriteError.ioFailure(_, EEXIST) {
                if let existing = context.file(path, readLimit: data.count), existing.data == data,
                   let canonical = context.canonicalPath(path) { return canonical }
            }
        }
        throw AttachmentFailure.folder
    }
}
