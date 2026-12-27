import Foundation
import NeonInkCore
import Observation

@MainActor @Observable public final class ReaderScroll {
    public enum Target: Equatable {
        case anchor(ReadingAnchor)
        case characterOffset(Int)
        case headingSlug(String)
        case headingID(String)
        case diagram(String)
        case range(NSRange)
    }

    var target: Target?
    var revision = 0
}

@MainActor @Observable final class ReaderFindStore {
    let scroll = ReaderScroll()
    @ObservationIgnored var searchableText: () -> String? = { nil }
    /// The reader asked to see a match. Searching again after a render doesn't count.
    @ObservationIgnored var willNavigate: () -> Void = {}
    var isPresented: Bool = false
    private(set) var query: String = ""
    private(set) var caseSensitive: Bool = false
    private(set) var task: Task<Void, Never>?
    var canNavigate: Bool { task != nil || !matches.isEmpty }
    @ObservationIgnored private var pendingSteps = 0
    @ObservationIgnored private var requestedRevision: Int?
    @ObservationIgnored private var targetRevision: Int?
    @ObservationIgnored var runSearch: @Sendable (ReaderFind) async -> [NSRange] = { await $0.backgroundMatches() }
    private(set) var matches: [NSRange] = []
    private(set) var currentIndex: Int = 0

    /// Changes only when replacing the result set. Navigation observes the index separately.
    private(set) var revision: Int = 0
    /// Belongs to the match set, so cycling a single result keeps its styling.
    private(set) var isBacklinkHighlight = false

    var hasSearchState: Bool { !matches.isEmpty || requestedRevision != nil }

    func highlight(_ range: NSRange, backlink: Bool) {
        close()
        matches = [range]
        currentIndex = 0
        revision &+= 1
        isBacklinkHighlight = backlink
    }

    /// Passive layout advances the scroll revision without superseding a Find jump.
    func advanceScrollRevision(preservingFind: Bool) {
        let prior = scroll.revision
        scroll.revision &+= 1
        guard preservingFind else { return }
        if task != nil, requestedRevision == prior { requestedRevision = scroll.revision }
        if targetRevision == prior, case .range = scroll.target { targetRevision = scroll.revision }
    }

    func close() {
        isPresented = false
        clearMatches()
    }

    func clearMatches() {
        task?.cancel()
        task = nil
        requestedRevision = nil
        pendingSteps = 0
        // Search results and backlinks also use range targets. Leave their jumps intact.
        if targetRevision == self.scroll.revision, case .range = self.scroll.target {
            self.scroll.target = nil
        }
        targetRevision = nil
        guard !matches.isEmpty else { return }
        isBacklinkHighlight = false
        matches = []
        currentIndex = 0
        revision &+= 1
    }

    func updateQuery(_ query: String) {
        self.query = query
        if !query.isEmpty { willNavigate() }
        recompute()
    }

    func toggleCaseSensitive() {
        caseSensitive.toggle()
        if !query.isEmpty { willNavigate() }
        recompute()
    }

    func recompute() {
        clearMatches()
        guard !query.isEmpty, let text = searchableText() else { return }
        let search = ReaderFind(text: text, query: query, caseSensitive: caseSensitive)
        // Keep this revision even for a completed scan with zero results.
        requestedRevision = self.scroll.revision
        if text.utf8.count < 65536 {
            install(search.matches())
            return
        }
        task = Task { [weak self, runSearch] in
            let matches = await runSearch(search)
            guard !Task.isCancelled, let self else { return }
            self.task = nil
            self.install(matches)
        }
    }

    private func install(_ matches: [NSRange]) {
        defer { pendingSteps = 0 }
        guard !matches.isEmpty else { return }
        self.matches = matches
        revision &+= 1
        navigate(by: pendingSteps, scroll: requestedRevision == self.scroll.revision)
    }

    func next() {
        if canNavigate { willNavigate() }
        navigate(by: 1)
    }

    func previous() {
        if canNavigate { willNavigate() }
        navigate(by: -1)
    }

    private func navigate(by steps: Int, scroll: Bool = true) {
        if task != nil {
            requestedRevision = self.scroll.revision
            pendingSteps += steps
            return
        }
        let count = matches.count
        guard count > 0 else { return }
        currentIndex = ((currentIndex + steps) % count + count) % count
        if scroll {
            self.scroll.target = .range(matches[currentIndex])
            self.scroll.revision &+= 1
            targetRevision = self.scroll.revision
        }
    }
}
