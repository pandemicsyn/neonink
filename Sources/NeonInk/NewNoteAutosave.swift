import Foundation
import NeonInkCore
import Observation

/// Only an edit in this workspace can start a new file. Restoring a recovery
/// record, scanning a library or reopening a window is never a write request.
@MainActor @Observable
final class NewNoteAutosave {
    private struct Pending {
        let firstEdit: ContinuousClock.Instant
        let task: Task<Void, Never>
    }

    private weak var store: AppStore?
    private let delay: Duration
    private var pending: [UUID: Pending] = [:]
    private var writing: [UUID: Task<Void, Never>] = [:]

    init(store: AppStore, delay: Duration) {
        self.store = store
        self.delay = delay
    }

    var hasWork: Bool { !pending.isEmpty || !writing.isEmpty }

    func hasWork(for draft: NoteDraft) -> Bool {
        pending[draft.id] != nil || writing[draft.id] != nil
    }

    func edited(_ draft: NoteDraft) {
        guard !draft.saving, writing[draft.id] == nil else { return }
        let now = ContinuousClock.now
        let first = pending[draft.id]?.firstEdit ?? now
        cancel(draft)
        guard draft.canAutosave else { return }
        let deadline = min(now + delay, first + .seconds(5))
        let task = Task { [weak self, weak draft] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let self, let draft, !Task.isCancelled else { return }
            // A slow iCloud preflight deliberately leaves this editor active.
            // Navigation and Quit can still force a write via finishEditing.
            if self.store?.noteDrafts.active === draft, self.store?.hasPendingReaderOpen == true {
                self.pending[draft.id] = nil
                self.edited(draft)
                return
            }
            self.begin(draft)
        }
        pending[draft.id] = Pending(firstEdit: first, task: task)
    }

    func cancel(_ draft: NoteDraft) {
        pending.removeValue(forKey: draft.id)?.task.cancel()
    }

    func finishEditing(_ draft: NoteDraft) {
        if pending[draft.id] != nil {
            cancel(draft)
            begin(draft)
        }
    }

    func saveNow(_ draft: NoteDraft) async {
        // Explicit saves must leave the writer in place just like the timer
        // when a pending open still needs its original navigation request.
        if store?.noteDrafts.active === draft, store?.hasPendingReaderOpen == true, draft.canSaveToCurrentFolder {
            // ⌘S is also an explicit decision to publish a recovered draft.
            draft.editingPath = false
            draft.requestAutosave()
            return
        }
        cancel(draft)
        begin(draft, automatically: false)
        await writing[draft.id]?.value
    }

    /// Snapshot only earlier visits. Never wait on a write whose own
    /// handoff is trying to open the current note.
    var precedingWrites: [Task<Void, Never>] {
        store?.noteDrafts.history.compactMap { visit in
            guard case .draft(let id) = visit else { return nil }
            return writing[id]
        } ?? []
    }

    private func begin(_ draft: NoteDraft, automatically: Bool = true) {
        pending[draft.id] = nil
        guard let store, store.noteDrafts.items.contains(where: { $0 === draft }),
              writing[draft.id] == nil, !draft.saving, !draft.confirmingDiscard,
              !automatically || draft.canAutosave else { return }
        if draft.editor?.hasMarkedText() == true {
            edited(draft)
            return
        }
        let buffer = draft.buffer
        // Save consecutive notes in visit order, even if the writer presses
        // ⌘N twice and leaves the second note before either timer fires.
        let earlier = precedingWrites
        writing[draft.id] = Task {
            for task in earlier { await task.value }
            await store.createNoteFile(draft, automatically: automatically)
            self.writing[draft.id] = nil
            // A failed attempt may have suppressed edits made while awaiting
            // the disk. Retry only a new edit, never spin on the same error.
            if store.noteDrafts.items.contains(where: { $0 === draft }), draft.canAutosave,
               buffer.name != draft.buffer.name || !SourceTextCodec.utf8BytesEqual(buffer.text, draft.buffer.text) || draft.editor?.hasMarkedText() == true {
                self.edited(draft)
            }
        }
    }

    func flush() async {
        guard let store else { return }
        for draft in store.noteDrafts.items { finishEditing(draft) }
        for task in Array(writing.values) { await task.value }
    }
}
