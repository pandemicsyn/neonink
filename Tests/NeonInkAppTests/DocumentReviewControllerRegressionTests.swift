import Foundation
@testable import NeonInk
import NeonInkCore
import XCTest

@MainActor
final class DocumentReviewControllerRegressionTests: XCTestCase, DocumentReviewStoreTestSupport, BoolWaitUntilTestSupport {
    // MARK: - 1. Hidden Review & Passive Personal Reads

    func testPassiveReadAndHiddenReviewAvoidDiskCommitsBaselinePinningAndDiskHashing() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewPassive")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let (libraryDir, appSupportDir) = try makeReviewFolders(in: tempRoot, library: "Notes")

        _ = try writeUTF8("# Sunday Note\n\nPersonal thoughts.\n", to: "personal.md", in: libraryDir)
        _ = try writeUTF8("# Agent Proposal\n\nInitial version A.\n", to: "proposal.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Notes", rootPath: libraryDir.path)
        let personalID = DocumentID(libraryID: library.id, relativePath: "personal.md")
        let proposalID = DocumentID(libraryID: library.id, relativePath: "proposal.md")
        let (store, reviewStore) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        let snap1 = try await reconcileLibrary(library, into: store)
        let revisionReviewStore = try XCTUnwrap(store.revisionReviewStore)

        let controller = store.documentReview
        let diskCounter = installDiskVerifyCounter(on: controller)

        // 1. Passive personal read on Outline tab: zero RevisionReview disk writes, zero baseline, zero disk hash.
        store.selectedInspectorTab = .outline
        store.showOutline = true
        store.isDistractionFree = false
        store.openDocument(personalID, recordHistory: false, userInitiated: true)
        await flushDocumentWork(store)
        await controller.waitForPendingTasks()

        var verifyCount = await diskCounter.count
        var isTracked = await revisionReviewStore.hasTrackedRecord(for: personalID)
        var baseline = await revisionReviewStore.baseline(for: personalID)
        XCTAssertEqual(verifyCount, 0)
        XCTAssertFalse(isTracked)
        XCTAssertNil(baseline)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: revisionReviewStore.storeFileURL.path),
            "Passive untracked personal reads must not commit RevisionReview/state.json to disk."
        )

        // 2. Review tab selected while inspector is hidden (`showOutline = false`) must still not pin or write.
        store.selectedInspectorTab = .review
        store.showOutline = false
        await controller.refresh()

        verifyCount = await diskCounter.count
        isTracked = await revisionReviewStore.hasTrackedRecord(for: personalID)
        baseline = await revisionReviewStore.baseline(for: personalID)
        XCTAssertEqual(verifyCount, 0)
        XCTAssertFalse(isTracked)
        XCTAssertNil(baseline)
        XCTAssertFalse(FileManager.default.fileExists(atPath: revisionReviewStore.storeFileURL.path))

        // 3. Review tab selected in distraction-free mode must also not pin or write.
        store.showOutline = true
        store.isDistractionFree = true
        await controller.refresh()

        verifyCount = await diskCounter.count
        isTracked = await revisionReviewStore.hasTrackedRecord(for: personalID)
        baseline = await revisionReviewStore.baseline(for: personalID)
        XCTAssertEqual(verifyCount, 0)
        XCTAssertFalse(isTracked)
        XCTAssertNil(baseline)
        XCTAssertFalse(FileManager.default.fileExists(atPath: revisionReviewStore.storeFileURL.path))

        // 4. Pending agent submission pins baseline and verifies live disk bytes even when Review tab is hidden.
        let proposalRevA = try XCTUnwrap(snap1.documents[proposalID]?.revision)
        _ = try await reviewStore.applyReviewRequest(documentID: proposalID, expectedRevision: proposalRevA)
        await store.refreshReviewInboxFromStore()

        store.selectedInspectorTab = .outline
        store.showOutline = false
        store.isDistractionFree = false
        store.openDocument(proposalID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        await controller.waitForPendingTasks()

        verifyCount = await diskCounter.count
        let proposalBaseline = await revisionReviewStore.baseline(for: proposalID)
        let usageAfterProposal = await revisionReviewStore.retentionUsage()
        XCTAssertGreaterThanOrEqual(verifyCount, 1)
        XCTAssertEqual(proposalBaseline?.authority.revision, proposalRevA)
        XCTAssertEqual(usageAfterProposal.snapshotCount, 1)

        // 5. Approve proposal, then hide Review tab and revert A -> B -> A: observed authority must still invalidate!
        let proposalDocA = try XCTUnwrap(controller.state.document)
        let approveOp = UUID()
        controller.send(
            .approveCurrentRevision(
                operationID: approveOp,
                documentID: proposalDocA.documentID,
                revision: proposalDocA.version.currentRevision
            )
        )
        await controller.waitForPendingTasks()
        XCTAssertTrue(controller.state.operations.isCompleted(approveOp))
        XCTAssertEqual(controller.state.document?.version.approval.isApproved, true)

        store.selectedInspectorTab = .review
        store.showOutline = false
        _ = try writeUTF8("# Agent Proposal\n\nVersion B.\n", to: "proposal.md", in: libraryDir)
        let snap2 = try await reconcileLibrary(library, into: store, previousSnapshot: snap1)
        await flushDocumentWork(store)
        await controller.waitForPendingTasks()
        let hiddenB = try XCTUnwrap(controller.state.document?.version)
        XCTAssertEqual(hiddenB.currentRevision.revision, snap2.documents[proposalID]?.revision)
        XCTAssertTrue(hiddenB.approval.isInvalidated)

        _ = try writeUTF8("# Agent Proposal\n\nInitial version A.\n", to: "proposal.md", in: libraryDir)
        _ = try await reconcileLibrary(library, into: store, previousSnapshot: snap2)
        await flushDocumentWork(store)
        await controller.waitForPendingTasks()

        let hiddenA = try XCTUnwrap(controller.state.document?.version)
        XCTAssertEqual(hiddenA.currentRevision.revision, proposalRevA)
        XCTAssertGreaterThan(hiddenA.currentRevision.revisionGeneration, hiddenB.currentRevision.revisionGeneration)
        XCTAssertTrue(
            hiddenA.approval.isInvalidated,
            "Tracked documents must continue observing authority updates and invalidating approvals even with Review hidden."
        )
        let storedBaseline = await revisionReviewStore.baselineSnapshot(for: proposalID)
        let proposalSnapshotBeforeReopen = try XCTUnwrap(storedBaseline)

        // Reopening personal note with hidden Review tab must not add a snapshot or touch proposal's baseline.
        store.openDocument(personalID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)
        await controller.waitForPendingTasks()
        let personalTrackedAfterReopen = await revisionReviewStore.hasTrackedRecord(for: personalID)
        let usageAfterReopen = await revisionReviewStore.retentionUsage()
        let proposalSnapshotAfterReopen = await revisionReviewStore.baselineSnapshot(for: proposalID)
        XCTAssertFalse(personalTrackedAfterReopen)
        XCTAssertEqual(usageAfterReopen.snapshotCount, 1)
        XCTAssertEqual(proposalSnapshotAfterReopen, proposalSnapshotBeforeReopen)
    }

    // MARK: - 2. Zero Unneeded HTML IPC & Disk Hashing Without Annotations

    func testUnannotatedHTMLPassiveReadSkipsHTMLIPCAndDiskHashing() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewNoIPC")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let (libraryDir, appSupportDir) = try makeReviewFolders(in: tempRoot, library: "Reports")

        let html = "<!doctype html><html><body><h1>Metrics</h1><p>Latency held at 11ms.</p></body></html>"
        let fileURL = try writeUTF8(html, to: "metrics.html", in: libraryDir)

        let library = LibraryRecord(displayName: "Reports", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "metrics.html")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)

        let controller = store.documentReview
        let diskCounter = installDiskVerifyCounter(on: controller)

        store.selectedInspectorTab = .outline
        store.showOutline = false
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let loaded = try XCTUnwrap(store.loadedDocument)
        let visibleText = "Metrics\nLatency held at 11ms."
        let identity = PassageDocumentIdentity(
            surface: .isolatedHTML,
            documentURL: fileURL.standardizedFileURL,
            contentRevision: loaded.contentRevision,
            contentToken: "metrics-v1"
        )
        let adapter = StubHTMLPassageAdapter(visibleText: visibleText, identity: identity)
        let generation = store.passageSelection.attachAdapter(adapter, identity: identity, isReady: true)
        await controller.waitForPendingTasks()
        await controller.refresh()

        let passiveVerifyCount = await diskCounter.count
        XCTAssertEqual(adapter.captureVisibleTextCalls, 0)
        XCTAssertEqual(adapter.captureSnapshotCalls, 0)
        XCTAssertTrue(adapter.appliedHighlightsHistory.isEmpty)
        XCTAssertEqual(passiveVerifyCount, 0)
        XCTAssertEqual(controller.state.isLoading, false)

        // Opening visible Review tab and creating a comment retains live byte checks and resolves/highlights.
        store.selectedInspectorTab = .review
        store.showOutline = true
        await controller.refresh()
        let reviewVerifyCount = await diskCounter.count
        XCTAssertEqual(reviewVerifyCount, 1)
        XCTAssertEqual(adapter.captureVisibleTextCalls, 0)
        XCTAssertTrue(adapter.appliedHighlightsHistory.isEmpty)

        let quote = "Latency held at 11ms."
        adapter.selectionRange = (visibleText as NSString).range(of: quote)
        adapter.selectionSource = .live
        store.passageSelection.adapterDidUpdateSelection(
            adapter,
            generation: generation,
            utf16Range: nil,
            previewText: quote,
            source: .live
        )

        let selection = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)
        let docContext = try XCTUnwrap(controller.state.document)
        let createOp = await createAnnotation(
            "Check p99 too.", audience: .sharedComment,
            on: docContext, selection: selection, using: controller
        )

        let verifyCountAfterCreate = await diskCounter.count
        XCTAssertTrue(controller.state.operations.isCompleted(createOp))
        XCTAssertGreaterThan(verifyCountAfterCreate, reviewVerifyCount)
        XCTAssertEqual(adapter.captureVisibleTextCalls, 1)
        XCTAssertEqual(adapter.appliedHighlightsHistory.last?.count, 1)

        await controller.refresh()
        let verifyCountAfterRefresh = await diskCounter.count
        XCTAssertEqual(verifyCountAfterRefresh, verifyCountAfterCreate)
        XCTAssertEqual(adapter.captureVisibleTextCalls, 1)

        // Deleting the last annotation clears existing highlights once, then subsequent refreshes skip HTML IPC.
        let threadsBeforeDelete = try await store.sharedCommentStore.threads(for: docID)
        let threadID = try XCTUnwrap(threadsBeforeDelete.first?.id)
        await controller.waitForPendingTasks()
        let paintsBeforeDelete = adapter.appliedHighlightsHistory.count
        let deleteOp = UUID()
        controller.send(
            .deleteAnnotation(
                operationID: deleteOp,
                documentID: docContext.documentID,
                target: ReviewAnnotationTarget(id: threadID, kind: .sharedComment)
            )
        )
        await controller.waitForPendingTasks()
        XCTAssertEqual(Array(adapter.appliedHighlightsHistory.dropFirst(paintsBeforeDelete)), [[]])

        let visibleCallsAfterDelete = adapter.captureVisibleTextCalls
        let highlightCallsAfterDelete = adapter.appliedHighlightsHistory.count
        await controller.refresh()
        await controller.waitForPendingTasks()
        XCTAssertEqual(adapter.captureVisibleTextCalls, visibleCallsAfterDelete)
        XCTAssertEqual(adapter.appliedHighlightsHistory.count, highlightCallsAfterDelete)
    }

    // MARK: - 3. Stale Reload After Capture Unlocks Create & Reattach Preserving Draft

    func testStaleReloadAfterCaptureUnlocksCreateAndReattachWhilePreservingDraft() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewStaleUnlock")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let (libraryDir, appSupportDir) = try makeReviewFolders(in: tempRoot, library: "Reports")

        let htmlV1 = "<!doctype html><html><body><p>Alpha passage v1.</p></body></html>"
        let htmlV2 = "<!doctype html><html><body><p>Beta passage v2.</p></body></html>"
        let htmlV3 = "<!doctype html><html><body><p>Gamma passage v3.</p></body></html>"
        let fileURL = try writeUTF8(htmlV1, to: "report.html", in: libraryDir)

        let library = LibraryRecord(displayName: "Reports", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "report.html")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        let snap1 = try await reconcileLibrary(library, into: store)

        store.selectedInspectorTab = .review
        store.showOutline = true
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let loadedV1 = try XCTUnwrap(store.loadedDocument)
        let visibleV1 = "Alpha passage v1."
        let identityV1 = PassageDocumentIdentity(
            surface: .isolatedHTML,
            documentURL: fileURL.standardizedFileURL,
            contentRevision: loadedV1.contentRevision,
            contentToken: "v1"
        )
        let adapter = StubHTMLPassageAdapter(visibleText: visibleV1, identity: identityV1)
        let controller = store.documentReview
        let gen1 = store.passageSelection.attachAdapter(adapter, identity: identityV1, isReady: true)
        await controller.waitForPendingTasks()
        await controller.refresh()

        adapter.selectionRange = (visibleV1 as NSString).range(of: visibleV1)
        adapter.selectionSource = .live
        store.passageSelection.adapterDidUpdateSelection(
            adapter,
            generation: gen1,
            utf16Range: nil,
            previewText: visibleV1,
            source: .live
        )

        let docV1 = try XCTUnwrap(controller.state.document)
        let selV1 = try XCTUnwrap(controller.state.activeSelectionForCurrentDocument)
        var draftStore = ReviewInspectorDraftStore()
        draftStore.openComposer(for: docV1.documentID, selection: selV1, audience: .sharedComment)
        draftStore.updateComposerBody("Preserve draft across same-doc reload", for: docV1.documentID)

        // Reload the SAME document to v2 while capturePassageSnapshot is in flight so capture returns stale v1.
        adapter.onCapturePassageSnapshot = { [self] in
            do {
                _ = try self.writeUTF8(htmlV2, to: "report.html", in: libraryDir)
                adapter.capturedSnapshot = try await self.reconcileLibrary(library, into: store, previousSnapshot: snap1)
            } catch {
                XCTFail("Couldn’t reload the report during capture. \(error)")
            }
            await self.flushDocumentWork(store)
        }

        let createOp = UUID()
        let createAction = try XCTUnwrap(
            draftStore.prepareCreateAnnotationAction(state: controller.state, operationID: createOp)
        )
        let capturesBeforeCreate = adapter.captureSnapshotCalls
        controller.send(createAction)
        await controller.waitForPendingTasks()

        XCTAssertEqual(adapter.captureSnapshotCalls, capturesBeforeCreate + 1, "The reload happens during capture")
        XCTAssertEqual(store.loadedDocument?.contentRevision, sha256(htmlV2))

        XCTAssertFalse(controller.state.operations.inFlightOperationIDs.contains(createOp))
        XCTAssertFalse(controller.state.operations.isCompleted(createOp))
        XCTAssertEqual(controller.state.operations.failure?.operationID, createOp)

        draftStore.reconcile(with: controller.state)
        let composer = draftStore.bucket(for: docV1.documentID).composer
        let threadsAfterStaleCreate = try await store.sharedCommentStore.threads(for: docID)
        XCTAssertTrue(composer.isExpanded)
        XCTAssertNil(composer.pendingOperationID)
        XCTAssertEqual(composer.body, "Preserve draft across same-doc reload")
        XCTAssertTrue(threadsAfterStaleCreate.isEmpty)

        // Now attach v2, create a real private note, and trigger stale reload during reattach capture.
        let loadedV2 = try XCTUnwrap(store.loadedDocument)
        let unwrappedSnap2 = try XCTUnwrap(adapter.capturedSnapshot)
        let visibleV2 = "Beta passage v2."
        let identityV2 = PassageDocumentIdentity(
            surface: .isolatedHTML,
            documentURL: fileURL.standardizedFileURL,
            contentRevision: loadedV2.contentRevision,
            contentToken: "v2"
        )
        adapter.visibleText = visibleV2
        adapter.currentDocumentIdentity = identityV2
        let gen2 = store.passageSelection.attachAdapter(adapter, identity: identityV2, isReady: true)
        await controller.waitForPendingTasks()
        await controller.refresh()

        let existingAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: visibleV2,
                range: (visibleV2 as NSString).range(of: "Beta"),
                surface: .htmlVisibleText,
                revision: loadedV2.contentRevision
            )
        )
        let createdNote = try await store.privateNoteStore.createNote(
            documentID: docID,
            anchor: existingAnchor,
            body: "Needs reattach"
        )
        await controller.refresh()

        // Propose a different passage so applying it by mistake changes the stored anchor.
        let proposedQuote = "passage"
        adapter.selectionRange = (visibleV2 as NSString).range(of: proposedQuote)
        adapter.selectionSource = .live
        store.passageSelection.adapterDidUpdateSelection(
            adapter,
            generation: gen2,
            utf16Range: nil,
            previewText: proposedQuote,
            source: .live
        )

        let noteTarget = ReviewAnnotationTarget(id: createdNote.id, kind: .privateNote)
        draftStore.beginReattach(target: noteTarget, documentID: docV1.documentID, operations: controller.state.operations)

        adapter.onCapturePassageSnapshot = { [self] in
            do {
                _ = try self.writeUTF8(htmlV3, to: "report.html", in: libraryDir)
                _ = try await self.reconcileLibrary(library, into: store, previousSnapshot: unwrappedSnap2)
            } catch {
                XCTFail("Couldn’t reload the report during capture. \(error)")
            }
            await self.flushDocumentWork(store)
        }

        let reattachOp = UUID()
        let reattachAction = try XCTUnwrap(
            draftStore.prepareReattachAction(target: noteTarget, state: controller.state, operationID: reattachOp)
        )
        let capturesBeforeReattach = adapter.captureSnapshotCalls
        controller.send(reattachAction)
        await controller.waitForPendingTasks()

        XCTAssertEqual(adapter.captureSnapshotCalls, capturesBeforeReattach + 1, "The reload happens during capture")
        XCTAssertEqual(store.loadedDocument?.contentRevision, sha256(htmlV3))

        XCTAssertFalse(controller.state.operations.inFlightOperationIDs.contains(reattachOp))
        XCTAssertFalse(controller.state.operations.isCompleted(reattachOp))
        XCTAssertEqual(controller.state.operations.failure?.operationID, reattachOp)

        draftStore.reconcile(with: controller.state)
        let reattachDraft = draftStore.bucket(for: docV1.documentID).activeReattach
        XCTAssertEqual(reattachDraft?.target, noteTarget)
        XCTAssertNil(reattachDraft?.pendingOperationID)
        let persistedNotes = try await store.privateNoteStore.notes(for: docID)
        XCTAssertEqual(persistedNotes.map(\.id), [createdNote.id])
        XCTAssertEqual(persistedNotes.first?.anchor, existingAnchor)
    }

    // MARK: - 4. Stale RenderedDocument Guard & Targeted Refresh After Markdown Render (Editor Unmounted)

    func testReloadedMarkdownSkipsStaleRenderAndRefreshesWhenRenderCompletesWithEditorUnmounted() async throws {
        let tempRoot = try makeTempDirectory(prefix: "DocReviewRenderRefresh")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let (libraryDir, appSupportDir) = try makeReviewFolders(in: tempRoot, library: "Docs")

        let v1 = "# Plan\n\nUnique v1 paragraph.\n"
        let v2 = "# Plan\n\nReplaced v2 paragraph.\n"
        _ = try writeUTF8(v1, to: "plan.md", in: libraryDir)

        let library = LibraryRecord(displayName: "Docs", rootPath: libraryDir.path)
        let docID = DocumentID(libraryID: library.id, relativePath: "plan.md")
        let (store, _) = try makeStore(appSupportDir: appSupportDir, libraries: [library])
        _ = try await reconcileLibrary(library, into: store)

        store.selectedInspectorTab = .review
        store.showOutline = true
        store.openDocument(docID, recordHistory: false, userInitiated: false)
        await flushDocumentWork(store)

        let renderedV1 = try XCTUnwrap(store.renderedDocument)
        let rev1 = try XCTUnwrap(store.loadedDocument?.contentRevision)
        let v1Text = renderedV1.attributedString.string
        let noteAnchor = try XCTUnwrap(
            TextQuoteAnchor.capture(
                in: v1Text,
                range: (v1Text as NSString).range(of: "Unique v1 paragraph."),
                surface: .renderedMarkdown,
                revision: rev1
            )
        )
        let note = try await store.privateNoteStore.createNote(
            documentID: docID,
            anchor: noteAnchor,
            body: "Track across edit"
        )

        let controller = store.documentReview
        await controller.refresh()
        await controller.waitForPendingTasks()

        func currentItem() -> ReviewPrivateNoteItem? {
            controller.state.document?.items.compactMap { item -> ReviewPrivateNoteItem? in
                if case .privateNote(let value) = item, value.id == note.id { return value }
                return nil
            }.first
        }
        XCTAssertEqual(currentItem()?.canNavigate, true)

        // Enter Editor mode (no SelectableReaderView mounted -> zero PassageBridge surfaceReady events).
        store.sourceEditor.beginEditing()
        let openedEditor = await waitUntil {
            store.sourceEditor.isEditing && store.sourceEditor.paneState != nil
        }
        XCTAssertTrue(openedEditor)
        XCTAssertTrue(store.sourceEditor.isEditing)

        // Write v2 and simulate the mid-render window where loadedDocument is v2 while renderedDocument is still v1.
        _ = try writeUTF8(v2, to: "plan.md", in: libraryDir)
        let loadedV2 = try DocumentLoader.load(documentID: docID, in: library)
        store.loadedDocument = loadedV2
        store.currentDocumentRevision = loadedV2.contentRevision
        store.isRenderingDocument = true

        await controller.refresh()
        XCTAssertTrue(controller.state.isLoading)
        let pendingItem = currentItem()
        XCTAssertEqual(pendingItem?.canNavigate, false)
        XCTAssertEqual(pendingItem?.anchorStatus, .attached(locationLabel: "Locating…"))

        // Even if isRenderingDocument transiently drops to false while renderedDocument is still v1, never use v1.
        store.isRenderingDocument = false
        await controller.refresh()
        XCTAssertTrue(controller.state.isLoading)

        // Running startRender for v2 completes with no reader mounted and triggers the targeted review refresh.
        store.reRenderPreservingAnchor()
        await store.renderTask?.value
        await controller.waitForPendingTasks()

        XCTAssertFalse(store.isRenderingDocument)
        XCTAssertFalse(controller.state.isLoading)
        XCTAssertTrue(store.renderedDocument?.attributedString !== renderedV1.attributedString)

        let resolvedV2Item = currentItem()
        XCTAssertEqual(resolvedV2Item?.anchorStatus.isMissing, true)
        XCTAssertEqual(resolvedV2Item?.canNavigate, false)

        // Confirm zero-annotation renders do not trigger redundant review refreshes on render completion.
        try await store.privateNoteStore.deleteNote(documentID: docID, noteID: note.id)
        await controller.refresh()
        await controller.waitForPendingTasks()
        let diskCounter = installDiskVerifyCounter(on: controller)
        // A refresh can reuse the last disk check, so count refreshes separately.
        var refreshCount = 0
        controller.onPerformRefreshForTesting = { refreshCount += 1 }
        let renderedBefore = try XCTUnwrap(store.renderedDocument?.attributedString)
        store.reRenderPreservingAnchor()
        await store.renderTask?.value
        await controller.waitForPendingTasks()
        let renderedAfter = try XCTUnwrap(store.renderedDocument?.attributedString)
        XCTAssertFalse(renderedAfter === renderedBefore, "The render must finish")
        XCTAssertEqual(refreshCount, 0)
        let postEmptyRenderVerifyCount = await diskCounter.count
        XCTAssertEqual(postEmptyRenderVerifyCount, 0)
    }
}
