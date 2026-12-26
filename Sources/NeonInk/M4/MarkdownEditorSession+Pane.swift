import Foundation
import NeonInkCore
import NeonInkKit

extension MarkdownEditorSession {
    /// Current `EditorPaneState` snapshot for binding directly to `EditorPane`.
    public var paneState: EditorPaneState {
        guard let documentID, let documentTitle, let encodingProfile else {
            return EditorPaneState(
                documentID: "",
                documentTitle: "",
                relativePath: nil,
                isEditable: false,
                saveState: .clean,
                canSave: false,
                canReturnToReader: false,
                draftRecovery: nil,
                conflict: nil,
                lineEndingDisplayLabel: nil,
                statusMessage: statusMessage,
                undoResetRevision: undoResetRevision
            )
        }

        return EditorPaneState(
            // A file rename keeps the same editing session and Undo history.
            documentID: "\(documentID.libraryID.uuidString)::\(sessionGeneration)",
            documentTitle: documentTitle,
            relativePath: documentID.relativePath,
            isEditable: isEditable,
            savesAutomatically: savesAutomatically && !hasRecoverableDraft && !hasActiveConflict &&
                (!hasUnsavedChanges || hasPendingAutosave || saveState.isSaving),
            saveState: saveState,
            canSave: isEditable && hasUnsavedChanges && !saveState.isSaving && conflict == nil,
            canReturnToReader: true,
            draftRecovery: draftRecovery,
            conflict: conflict,
            lineEndingDisplayLabel: Self.lineEndingLabel(for: encodingProfile),
            statusMessage: statusMessage,
            undoResetRevision: undoResetRevision
        )
    }

    private static func lineEndingLabel(for profile: SourceEncodingProfile) -> String {
        let ending: String
        if profile.hasMixedLineEndings {
            ending = "Mixed"
        } else {
            switch profile.preferredLineEnding {
            case .lf: ending = "LF"
            case .crlf: ending = "CRLF"
            case .cr: ending = "CR"
            }
        }
        return profile.hasUTF8BOM ? "BOM · \(ending)" : ending
    }
}
