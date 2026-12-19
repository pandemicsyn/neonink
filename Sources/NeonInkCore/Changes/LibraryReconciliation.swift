import Foundation

/// Structured diff between a previous library state (snapshot or cold-start baseline)
/// and a newly scanned snapshot for a single library.
///
/// Invariants:
/// - `renamed` maps previous `DocumentID` -> new `DocumentID` as a strict bijection for unambiguous renames only.
/// - `added` excludes rename destinations (`renamed.values`).
/// - `removed` excludes rename sources (`renamed.keys`).
/// - `modified` includes documents at the same `DocumentID` whose SHA-256 `revision` changed,
///   as well as any rename destination (`newID`) whose content revision also changed during the rename.
public struct LibraryReconciliation: Equatable, Sendable {
    public let libraryID: UUID
    public let added: [DocumentID]
    public let modified: [DocumentID]
    public let removed: [DocumentID]
    public let renamed: [DocumentID: DocumentID]

    public init(
        libraryID: UUID,
        added: [DocumentID] = [],
        modified: [DocumentID] = [],
        removed: [DocumentID] = [],
        renamed: [DocumentID: DocumentID] = [:]
    ) {
        self.libraryID = libraryID
        self.added = Self.sortedDocumentIDs(added)
        self.modified = Self.sortedDocumentIDs(modified)
        self.removed = Self.sortedDocumentIDs(removed)
        self.renamed = renamed
    }

    public static func empty(libraryID: UUID) -> LibraryReconciliation {
        LibraryReconciliation(libraryID: libraryID)
    }

    public var hasChanges: Bool {
        !added.isEmpty || !modified.isEmpty || !removed.isEmpty || !renamed.isEmpty
    }

    public var isEmpty: Bool {
        !hasChanges
    }

    /// Inverse rename lookup mapping new `DocumentID` -> previous `DocumentID`.
    public var renamedFrom: [DocumentID: DocumentID] {
        var inverse: [DocumentID: DocumentID] = [:]
        inverse.reserveCapacity(renamed.count)
        for (oldID, newID) in renamed {
            inverse[newID] = oldID
        }
        return inverse
    }

    fileprivate static func sortedDocumentIDs<S: Sequence>(_ ids: S) -> [DocumentID] where S.Element == DocumentID {
        Array(Set(ids)).sorted { lhs, rhs in
            let cmp = lhs.relativePath.localizedStandardCompare(rhs.relativePath)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.relativePath < rhs.relativePath
        }
    }
}

/// Result returned by a snapshot scan, optionally carrying its reconciliation against a prior state.
public struct LibraryScanOutcome: Equatable, Sendable {
    public let snapshot: LibrarySnapshot
    /// Nil when this scan established an initial baseline with no prior snapshot or persisted metadata.
    public let reconciliation: LibraryReconciliation?

    /// True when this scan established a fresh baseline rather than diffing against prior state.
    public var isBaseline: Bool {
        reconciliation == nil
    }

    public init(snapshot: LibrarySnapshot, reconciliation: LibraryReconciliation?) {
        self.snapshot = snapshot
        self.reconciliation = reconciliation
    }
}

/// Deterministic library snapshot reconciler supporting unambiguous rename detection
/// via filesystem identity (device + inode) first, then unique non-empty content revision (SHA-256).
public enum LibraryReconciler {
    public static func reconcile(
        previous: LibrarySnapshot,
        current: LibrarySnapshot
    ) -> LibraryReconciliation {
        reconcile(
            libraryID: current.libraryID,
            previous: previous.revisionMetadata,
            current: current.revisionMetadata
        )
    }

    public static func reconcile(
        baseline: LibraryBaseline,
        current: LibrarySnapshot
    ) -> LibraryReconciliation {
        reconcile(
            libraryID: current.libraryID,
            previous: baseline.documents,
            current: current.revisionMetadata
        )
    }

    public static func reconcile(
        libraryID: UUID,
        previous rawPrevious: [DocumentID: DocumentRevisionMetadata],
        current rawCurrent: [DocumentID: DocumentRevisionMetadata]
    ) -> LibraryReconciliation {
        let previous = rawPrevious.filter { $0.key.libraryID == libraryID }
        let current = rawCurrent.filter { $0.key.libraryID == libraryID }

        let previousKeys = Set(previous.keys)
        let currentKeys = Set(current.keys)

        let commonKeys = previousKeys.intersection(currentKeys)
        var remainingDisappeared = previousKeys.subtracting(currentKeys)
        var remainingAppeared = currentKeys.subtracting(previousKeys)

        var modifiedSet: Set<DocumentID> = []
        var renamed: [DocumentID: DocumentID] = [:]

        // 1. Check modifications among surviving paths and collect identities/revisions still in use.
        var commonIdentities: Set<FilesystemIdentity> = []
        var occupiedRevisions: Set<String> = []

        for id in commonKeys {
            guard let prev = previous[id], let cur = current[id] else { continue }
            if prev.revision != cur.revision {
                modifiedSet.insert(id)
            }
            if let prevIdentity = prev.filesystemIdentity {
                commonIdentities.insert(prevIdentity)
            }
            if let curIdentity = cur.filesystemIdentity {
                commonIdentities.insert(curIdentity)
            }
            occupiedRevisions.insert(prev.revision)
            occupiedRevisions.insert(cur.revision)
        }

        // 2. Pass 1: Unambiguous filesystem-identity (st_dev + st_ino) rename matching.
        // Handles in-place moves/renames even if the file's content was also edited in the same window.
        var disappearedByIdentity: [FilesystemIdentity: [DocumentID]] = [:]
        for oldID in remainingDisappeared {
            if let identity = previous[oldID]?.filesystemIdentity {
                disappearedByIdentity[identity, default: []].append(oldID)
            }
        }

        var appearedByIdentity: [FilesystemIdentity: [DocumentID]] = [:]
        for newID in remainingAppeared {
            if let identity = current[newID]?.filesystemIdentity {
                appearedByIdentity[identity, default: []].append(newID)
            }
        }

        for (identity, oldIDs) in disappearedByIdentity {
            guard oldIDs.count == 1,
                  let newIDs = appearedByIdentity[identity],
                  newIDs.count == 1,
                  !commonIdentities.contains(identity) else {
                continue
            }
            let oldID = oldIDs[0]
            let newID = newIDs[0]
            guard oldID.format == newID.format else {
                continue
            }
            renamed[oldID] = newID
            remainingDisappeared.remove(oldID)
            remainingAppeared.remove(newID)

            if let prev = previous[oldID], let cur = current[newID] {
                if prev.revision != cur.revision {
                    modifiedSet.insert(newID)
                }
                occupiedRevisions.insert(prev.revision)
                occupiedRevisions.insert(cur.revision)
            }
        }

        // 3. Pass 2: Unambiguous non-empty SHA-256 content-revision fallback matching.
        // Handles copy-and-delete renames, cross-volume/remounted moves, and cold starts lacking inodes.
        var disappearedByRevision: [String: [DocumentID]] = [:]
        for oldID in remainingDisappeared {
            guard let prev = previous[oldID],
                  prev.revision != DocumentRevisionHasher.emptyContentRevision else {
                continue
            }
            disappearedByRevision[prev.revision, default: []].append(oldID)
        }

        var appearedByRevision: [String: [DocumentID]] = [:]
        for newID in remainingAppeared {
            guard let cur = current[newID],
                  cur.revision != DocumentRevisionHasher.emptyContentRevision else {
                continue
            }
            appearedByRevision[cur.revision, default: []].append(newID)
        }

        for (revision, oldIDs) in disappearedByRevision {
            guard oldIDs.count == 1,
                  let newIDs = appearedByRevision[revision],
                  newIDs.count == 1,
                  !occupiedRevisions.contains(revision) else {
                continue
            }
            let oldID = oldIDs[0]
            let newID = newIDs[0]
            guard oldID.format == newID.format else {
                continue
            }
            renamed[oldID] = newID
            remainingDisappeared.remove(oldID)
            remainingAppeared.remove(newID)
        }

        return LibraryReconciliation(
            libraryID: libraryID,
            added: Array(remainingAppeared),
            modified: Array(modifiedSet),
            removed: Array(remainingDisappeared),
            renamed: renamed
        )
    }
}
