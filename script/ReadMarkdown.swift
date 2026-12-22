import Foundation
import NeonInkDocuments

/// Compile as a client outside the package, with access only to public declarations.
func readMarkdown(in authorizedRoot: URL) throws -> (text: String, revision: String, truncated: Bool) {
    let library = LibraryRecord(displayName: "Notes", rootPath: authorizedRoot.path)
    let id = DocumentID(libraryID: library.id, relativePath: "README.md")
    let source = try DocumentSource.load(documentID: id, in: library)
    return (source.sourceText, source.contentRevision, source.isTruncatedExcerpt)
}
