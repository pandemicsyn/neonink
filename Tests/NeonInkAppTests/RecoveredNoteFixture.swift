import Foundation
@testable import NeonInk
import NeonInkCore

extension AppStore {
    /// Simulates resuming a private pre-upgrade (beta 8) note draft.
    @discardableResult
    func resumeTestDraft(at destination: SidebarSelection? = nil) -> NoteDraft {
        let draft = NoteDraft(NoteBuffer(id: UUID(), location: noteDestination(for: destination)))
        draft.owner = noteDrafts
        noteDrafts.items.insert(draft, at: 0)
        showNote(draft)
        return draft
    }
}
