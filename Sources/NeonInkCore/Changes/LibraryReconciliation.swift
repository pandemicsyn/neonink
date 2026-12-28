import Foundation

/// Structured diff between a previous library state (snapshot or cold-start baseline)
/// and a newly scanned snapshot for a single library.
///
/// Invariants:
/// - `renamed` maps previous `DocumentID` -> new `DocumentID` as a strict bijection for unambiguous renames only.
/// - `added` excludes rename destinations (`renamed.values`) and includes brand-new files created at paths
///   vacated by a rename source when that path is not itself a rename destination.
/// - `removed` excludes rename sources (`renamed.keys`) and overwritten rename destinations that remain present.
/// - `modified` includes surviving unrenamed documents at the same `DocumentID` whose SHA-256 `revision` changed,
///   as well as any rename destination (`newID`) whose content revision also changed during the rename.
public struct LibraryReconciliation: Equatable, Sendable {
    public let libraryID: UUID
    public let added: [DocumentID]
    public let modified: [DocumentID]
    public let removed: [DocumentID]
    public let renamed: [DocumentID: DocumentID]
    /// Only the unique identity pass proves a match. Explicit paths, folder moves
    /// and byte-for-byte copies can describe the same rename without that evidence.
    fileprivate(set) var identityRenameTargets: Set<DocumentID> = []
    /// Search must refresh these paths even when no content change was observed.
    public internal(set) var availabilityChanged: Set<DocumentID> = [] { didSet { generations = nil } }
    /// Refresh search dates without treating a touch as an edit for review.
    var modificationDateChanged: Set<DocumentID> = [] { didSet { generations = nil } }
    /// Bind the diff to its input and output without retaining either snapshot.
    /// A silent scan keeps the same published inventory token.
    fileprivate(set) var generations: (previous: LibrarySnapshot.Generation, current: LibrarySnapshot.Generation, replacements: Set<DocumentID>?)?

    /// A missed replacement needs reconciliation against the consumer's own
    /// snapshot. Only verifiedReplacementIDs(from:to:) authorizes a partial update.
    package var isReplacement: Bool { generations?.replacements != nil }

    /// A complete set of verified same-path candidates, including touches, identical
    /// rewrites and watcher echoes. Any missed generation requires full reconciliation.
    package func verifiedReplacementIDs(from previous: LibrarySnapshot, to current: LibrarySnapshot) -> Set<DocumentID>? {
        guard isReplacement, current.scanGeneration === generations?.current else { return nil }
        return current.replacementIDs(from: previous)
    }

    /// Compare the changes, regardless of whether discovery or a verified batch produced them.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.libraryID == rhs.libraryID && lhs.added == rhs.added && lhs.modified == rhs.modified &&
            lhs.removed == rhs.removed && lhs.renamed == rhs.renamed &&
            lhs.availabilityChanged == rhs.availabilityChanged && lhs.modificationDateChanged == rhs.modificationDateChanged
    }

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

    fileprivate static func sortedDocumentIDs(_ ids: some Sequence<DocumentID>) -> [DocumentID] {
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
        func bind(_ changes: LibraryReconciliation, replacements: Set<DocumentID>? = nil) -> LibraryReconciliation {
            guard let input = previous.inventoryGeneration, let output = current.scanGeneration else { return changes }
            var result = changes
            result.generations = (input, output, replacements)
            return result
        }
        guard let ids = current.replacementIDs(from: previous) else {
            return bind(reconcile(baseline: previous.baseline, current: current))
        }
        var modified: [DocumentID] = []
        var dateChanges: Set<DocumentID> = []
        for id in ids {
            guard let before = previous.documents[id], let after = current.documents[id] else {
                return reconcile(baseline: previous.baseline, current: current)
            }
            if before.revision != after.revision {
                modified.append(id)
            } else if before.item.modifiedAt != after.item.modifiedAt {
                dateChanges.insert(id)
            }
        }
        var result = LibraryReconciliation(libraryID: current.libraryID, modified: modified)
        result.modificationDateChanged = dateChanges
        return bind(result, replacements: ids)
    }

    public static func reconcile(
        baseline: LibraryBaseline,
        current: LibrarySnapshot
    ) -> LibraryReconciliation {
        let exclusions = LibraryFileSystem.ExclusionRules(current.scannedExclusions ?? [])
        guard baseline.libraryID == current.libraryID,
              !baseline.pendingPaths.isEmpty || !current.pendingPaths.isEmpty || !baseline.unlistedFolders.isEmpty else {
            return reconcile(libraryID: current.libraryID, previous: baseline.documents, current: current.revisionMetadata,
                             exclusions: exclusions, isUnlisted: current.isInsideUnlistedFolder)
        }
        // A known path changing availability cannot be a rename source or destination.
        let priorCloud = Set(baseline.pendingPaths.keys.map { DocumentID(libraryID: current.libraryID, relativePath: $0) })
        let nowCloud = Set(current.pendingPaths.keys.map { DocumentID(libraryID: current.libraryID, relativePath: $0) })
        let (pendingRenames, identityTargets) = current.pendingRenames(from: baseline)
        let targets = Set(pendingRenames.values)
        let local = reconcile(
            libraryID: current.libraryID,
            previous: baseline.documents.filter { !nowCloud.contains($0.key) && pendingRenames[$0.key] == nil },
            current: current.revisionMetadata.filter { !priorCloud.contains($0.key) && !targets.contains($0.key) },
            exclusions: exclusions, isUnlisted: current.isInsideUnlistedFolder
        )
        var modified = local.modified
        for (source, target) in pendingRenames {
            if let last = baseline.pendingPaths[source.relativePath]?.lastRevision,
               let doc = current.documents[target], last != doc.revision { modified.append(target) }
        }
        var removed = local.removed
        for id in priorCloud.subtracting(nowCloud) where pendingRenames[id] == nil {
            guard let doc = current.documents[id] else {
                removed.append(id)
                continue
            }
            if let last = baseline.pendingPaths[id.relativePath]?.lastRevision, last != doc.revision {
                modified.append(id)
            }
        }
        // Resolve known moves before classifying unmatched paths from a first listing.
        // Search still needs to index these files, just like individual downloads.
        let folderMoves = current.listedFolderMoves(from: baseline)
        let firstListings = baseline.unlistedFolders.map { folderMoves[$0] ?? $0 }
        let revealed = Set(local.added.filter { id in
            firstListings.contains { folder in
                folder.isEmpty || LibraryFileSystem.pathSuffix(id.relativePath, afterFolderPrefix: folder + "/") != nil
            }
        })
        var result = LibraryReconciliation(
            libraryID: current.libraryID, added: local.added.filter { !revealed.contains($0) }, modified: modified, removed: removed, renamed: local.renamed.merging(pendingRenames) { old, _ in old }
        )
        result.identityRenameTargets = local.identityRenameTargets.union(identityTargets)
        result.modificationDateChanged = local.modificationDateChanged
        result.availabilityChanged = priorCloud.symmetricDifference(nowCloud).union(revealed)
        return result
    }

    public static func reconcile(
        libraryID: UUID,
        previous rawPrevious: [DocumentID: DocumentRevisionMetadata],
        current rawCurrent: [DocumentID: DocumentRevisionMetadata]
    ) -> LibraryReconciliation {
        reconcile(libraryID: libraryID, previous: rawPrevious, current: rawCurrent, exclusions: nil, isUnlisted: { _ in false })
    }

    private static func reconcile(
        libraryID: UUID,
        previous rawPrevious: [DocumentID: DocumentRevisionMetadata],
        current rawCurrent: [DocumentID: DocumentRevisionMetadata],
        exclusions: LibraryFileSystem.ExclusionRules?,
        isUnlisted: (DocumentID) -> Bool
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
        var renamedDestinations: Set<DocumentID> = []
        var occupiedRevisions: Set<String> = []
        occupiedRevisions.reserveCapacity(commonKeys.count * 2)

        // 1. Pass 1: Unambiguous filesystem-identity (st_dev + st_ino) rename matching.
        // Handles in-place moves/renames as well as swaps (A <-> B), chains (A -> B -> C),
        // overwrites (mv A B), and vacated-path reuse (mv A B + new file at A), even when
        // old or new paths remain in `commonKeys`, provided the identity is unique across
        // both snapshots (never guessing on hard links or ambiguous duplicates) and reliably
        // confirmed changed at any surviving path.
        var previousIdentityCounts: [FilesystemIdentity: Int] = [:]
        previousIdentityCounts.reserveCapacity(previous.count)
        for meta in previous.values {
            if let identity = meta.filesystemIdentity {
                previousIdentityCounts[identity, default: 0] += 1
            }
        }

        var currentIdentityCounts: [FilesystemIdentity: Int] = [:]
        currentIdentityCounts.reserveCapacity(current.count)
        for meta in current.values {
            if let identity = meta.filesystemIdentity {
                currentIdentityCounts[identity, default: 0] += 1
            }
        }

        var oldCandidatesByIdentity: [FilesystemIdentity: DocumentID] = [:]
        for (oldID, prevMeta) in previous {
            guard let oldIdentity = prevMeta.filesystemIdentity,
                  previousIdentityCounts[oldIdentity] == 1,
                  currentIdentityCounts[oldIdentity] == 1 else {
                continue
            }

            let movedOut: Bool
            if let currentAtSamePath = current[oldID] {
                if let currentIdentity = currentAtSamePath.filesystemIdentity {
                    movedOut = currentIdentity != oldIdentity
                } else {
                    movedOut = false
                }
            } else {
                // An excluded name may still exist alongside a newly visible hard link.
                movedOut = exclusions?.excludes(oldID.relativePath) != true
            }

            if movedOut {
                oldCandidatesByIdentity[oldIdentity] = oldID
            }
        }

        if !oldCandidatesByIdentity.isEmpty {
            for (newID, curMeta) in current {
                guard let newIdentity = curMeta.filesystemIdentity,
                      let oldID = oldCandidatesByIdentity[newIdentity],
                      oldID != newID,
                      oldID.format == newID.format else {
                    continue
                }

                let movedIn: Bool
                if let previousAtSamePath = previous[newID] {
                    if let previousIdentity = previousAtSamePath.filesystemIdentity {
                        movedIn = previousIdentity != newIdentity
                    } else {
                        movedIn = false
                    }
                } else {
                    movedIn = true
                }

                guard movedIn else { continue }

                renamed[oldID] = newID
                renamedDestinations.insert(newID)
                remainingDisappeared.remove(oldID)
                remainingAppeared.remove(newID)

                if let prev = previous[oldID] {
                    if prev.revision != curMeta.revision {
                        modifiedSet.insert(newID)
                    }
                    occupiedRevisions.insert(prev.revision)
                }
                occupiedRevisions.insert(curMeta.revision)
            }
        }

        // 2. Classify surviving paths in `commonKeys` and collect revisions still in use.
        var dateChanges = Set<DocumentID>()
        var vacatedReusedAdded: [DocumentID] = []
        for id in commonKeys {
            guard let prev = previous[id], let cur = current[id] else { continue }
            occupiedRevisions.insert(prev.revision)
            occupiedRevisions.insert(cur.revision)

            if renamedDestinations.contains(id) {
                continue
            }
            if renamed[id] != nil {
                vacatedReusedAdded.append(id)
                continue
            }
            if prev.revision != cur.revision {
                modifiedSet.insert(id)
            } else if prev.modifiedAt != cur.modifiedAt {
                dateChanges.insert(id)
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
                  !occupiedRevisions.contains(revision),
                  exclusions?.excludes(oldIDs[0].relativePath) != true, !isUnlisted(oldIDs[0]) else {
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

        var finalAdded = Array(remainingAppeared)
        finalAdded.append(contentsOf: vacatedReusedAdded)

        var result = LibraryReconciliation(
            libraryID: libraryID,
            added: finalAdded,
            modified: Array(modifiedSet),
            removed: Array(remainingDisappeared),
            renamed: renamed
        )
        result.identityRenameTargets = renamedDestinations
        result.modificationDateChanged = dateChanges
        return result
    }
}
