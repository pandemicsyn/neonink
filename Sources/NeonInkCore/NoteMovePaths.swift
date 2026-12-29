import Foundation

/// Stores use exact document IDs. A move must also protect retained data for
/// other spellings of the same path on a case-insensitive volume.
package struct NoteMovePaths: Sendable {
    package let libraryID: UUID
    package let source: String
    package let destination: String
    package let affected: Set<String>
    package let caseSensitive: Bool
    private let keys: Set<String>
    private let destinationKey: String

    init(libraryID: UUID, source: String, destination: String, repairs: Set<String>, caseSensitive: Bool) {
        self.libraryID = libraryID
        self.source = source
        self.destination = destination
        self.caseSensitive = caseSensitive
        self.affected = repairs.union([source, destination])
        self.keys = caseSensitive ? affected : Set(affected.map { $0.lowercased() })
        self.destinationKey = caseSensitive ? destination : destination.lowercased()
    }

    package func contains(_ path: String) -> Bool {
        keys.contains(caseSensitive ? path : path.lowercased())
    }

    package func occupiesDestination(_ path: String) -> Bool {
        // During a case-only rename, the source's own history follows it.
        path != source && (caseSensitive ? path : path.lowercased()) == destinationKey
    }

    package func occupiesDestination(_ id: DocumentID) -> Bool {
        id.libraryID == libraryID && occupiesDestination(id.relativePath)
    }
}
