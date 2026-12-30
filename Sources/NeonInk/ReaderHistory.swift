import Foundation
import NeonInkCore
import NeonInkKit
import NeonInkLinks
import NeonInkRendering
import Observation

public struct NavigationEntry: Equatable {
    public fileprivate(set) var documentID: DocumentID
    public let anchor: ReadingAnchor?
    var mode: MarkdownWorkspaceMode?
    var revision: String?
    var selection: NSRange?
    var viewport: NSRect?
    var editorViewport: MarkdownViewport?
    struct Inspector: Equatable {
        let tab: ReaderInspectorTab
        let visible: Bool
        let filter: String
        let mentionID: String?
    }

    var inspector: Inspector?
    var backlink: BacklinkOccurrence?
    var linkHeading: NoteLink.Heading?

    mutating func remap(_ renamed: [DocumentID: DocumentID]) {
        if let target = renamed[documentID] { documentID = target }
    }
}

@MainActor @Observable final class ReaderHistory {
    private(set) var backHistory: [NavigationEntry] = []
    private(set) var forwardHistory: [NavigationEntry] = []

    func record(_ entry: NavigationEntry) {
        backHistory.append(entry)
        forwardHistory.removeAll()
    }

    func discardReturn(to id: DocumentID) {
        if backHistory.last?.documentID == id { backHistory.removeLast() }
    }

    func removeLibrary(_ id: UUID) {
        backHistory.removeAll { $0.documentID.libraryID == id }
        forwardHistory.removeAll { $0.documentID.libraryID == id }
    }

    func remap(_ renamed: [DocumentID: DocumentID]) {
        func update(_ entry: NavigationEntry) -> NavigationEntry {
            var updated = entry
            updated.remap(renamed)
            return updated
        }
        backHistory = backHistory.map(update)
        forwardHistory = forwardHistory.map(update)
    }

    func destination(_ direction: DocumentOpenRequest.Direction, steps: Int) -> NavigationEntry? {
        let stack = direction == .back ? backHistory : forwardHistory
        guard steps > 0, stack.count >= steps else { return nil }
        return stack[stack.count - steps]
    }

    /// Move the cursor only when the target is available. Repeated commands
    /// can pass a slow or failed entry without losing it on the return trip.
    func commit(_ direction: DocumentOpenRequest.Direction, entry: NavigationEntry, steps: Int, current: @autoclosure () -> NavigationEntry?) -> Bool {
        let stack = direction == .back ? backHistory : forwardHistory
        guard destination(direction, steps: steps) == entry else { return false }
        let skipped = stack.suffix(steps - 1).reversed()
        switch direction {
        case .back:
            backHistory.removeLast(steps)
            if let current = current() { forwardHistory.append(current) }
            forwardHistory.append(contentsOf: skipped)
        case .forward:
            forwardHistory.removeLast(steps)
            if let current = current() { backHistory.append(current) }
            backHistory.append(contentsOf: skipped)
        }
        return true
    }
}
