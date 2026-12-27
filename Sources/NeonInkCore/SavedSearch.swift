import Foundation

package struct ReadingFilter: Codable, Equatable, Sendable {
    package enum Status: String, Codable, CaseIterable, Sendable {
        case any, unread, changedSinceLastRead, read
    }

    package var status: Status
    package var favoritesOnly: Bool

    package init(status: Status = .any, favoritesOnly: Bool = false) {
        self.status = status
        self.favoritesOnly = favoritesOnly
    }
}

package struct SavedSearch: Codable, Equatable, Sendable, Identifiable {
    package let id: UUID
    package var name: String
    package var query: String
    package var scope: FullTextSearchScope
    package var reading: ReadingFilter

    package init(id: UUID = UUID(), name: String, query: String, scope: FullTextSearchScope = .allLibraries, reading: ReadingFilter = .init()) {
        self.id = id
        self.name = name
        self.query = query
        self.scope = scope
        self.reading = reading
    }

    /// The snapshot save cache must notice even canonically equivalent edits.
    package static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.query.utf8.elementsEqual(rhs.query.utf8) &&
            lhs.scope == rhs.scope && lhs.reading == rhs.reading
    }

    package var hasFilters: Bool {
        scope != .allLibraries || reading != ReadingFilter() || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    package func valid(among searches: [Self]) -> Bool {
        hasFilters && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !searches.contains { $0.id != id && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
    }
}

package struct SavedSearchQueryChange: Sendable {
    package let id: UUID
    package let expectedQuery: String
    package let newQuery: String

    package init(id: UUID, expectedQuery: String, newQuery: String) {
        self.id = id
        self.expectedQuery = expectedQuery
        self.newQuery = newQuery
    }
}

package enum SavedSearchError: LocalizedError, Equatable {
    case conflicts(Set<UUID>)
    case invalid

    package var errorDescription: String? {
        switch self {
        case .conflicts: "A collection changed. Check the collections and try again."
        case .invalid: "Choose a unique name and add at least one filter."
        }
    }
}
