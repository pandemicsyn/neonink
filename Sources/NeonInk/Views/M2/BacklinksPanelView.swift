import NeonInkCore
import NeonInkRendering
import SwiftUI

/// Kept outside the transient split view so Focus and Find preserve the chosen reference.
@MainActor @Observable
final class BacklinkNavigation {
    var filter = "" { didSet { if oldValue != filter { selectedID = nil } } }
    var selectedID: String?

    func reset() {
        filter = ""
        selectedID = nil
    }
}

/// Themed backlinks inspector panel showing documents that link to the currently open document.
/// Designed to match `ReaderContainerView`'s right-hand `outlinePanel` styling.
public struct BacklinksPanelView: View {
    private let targetDocumentID: DocumentID?
    private let targetDocumentTitle: String?
    private let state: BacklinksPanelState
    private let selectedSourceDocumentID: DocumentID?
    private let location: (DocumentID) -> String
    private let colors: ThemePaletteColors
    private let onOpenBacklink: (BacklinkRowItem) -> Void
    private let onRefresh: (() -> Void)?

    @Environment(AppStore.self) private var store: AppStore?
    @State private var fallbackNavigation = BacklinkNavigation()
    private var navigation: BacklinkNavigation { store?.backlinkNavigation ?? fallbackNavigation }

    @FocusState private var focusedMentionID: String?
    @FocusState private var isFilterFocused: Bool

    public init(
        targetDocumentID: DocumentID?,
        targetDocumentTitle: String? = nil,
        state: BacklinksPanelState,
        selectedSourceDocumentID: DocumentID? = nil,
        location: @escaping (DocumentID) -> String = { $0.directoryPath },
        colors: ThemePaletteColors,
        onOpenBacklink: @escaping (BacklinkRowItem) -> Void,
        onRefresh: (() -> Void)? = nil
    ) {
        self.targetDocumentID = targetDocumentID
        self.targetDocumentTitle = targetDocumentTitle
        self.state = state
        self.selectedSourceDocumentID = selectedSourceDocumentID
        self.location = location
        self.colors = colors
        self.onOpenBacklink = onOpenBacklink
        self.onRefresh = onRefresh
    }

    private var indexingProgress: SearchIndexProgress? {
        guard let targetDocumentID else { return nil }
        switch state {
        case .loading, .loaded: return store?.indexingProgress(for: targetDocumentID.libraryID)
        case .noDocumentSelected, .unavailable: return nil
        }
    }

    private var allItems: [BacklinkRowItem] {
        state.items
    }

    private var filteredItems: [BacklinkRowItem] {
        BacklinksPresentation.filter(allItems, query: navigation.filter)
    }

    private var sourceGroups: [BacklinkSourceGroup] {
        BacklinksPresentation.groupedSources(from: filteredItems)
    }

    private var flattenedMentions: [BacklinkRowItem] {
        sourceGroups.flatMap(\.mentions)
    }

    private var showFilterField: Bool {
        if case .loaded(let items) = state {
            return items.count >= 4 || !navigation.filter.isEmpty
        }
        return false
    }

    public var body: some View {
        let mentions = flattenedMentions
        let groups = sourceGroups
        let selectedIndex = mentions.firstIndex { $0.id == navigation.selectedID } ?? 0

        VStack(alignment: .leading, spacing: 0) {
            header(sourceCount: BacklinksPresentation.groupedSources(from: allItems).count)

            Rectangle()
                .fill(colors.border.swiftUIColor)
                .frame(height: 1)

            if showFilterField {
                filterBar

                Rectangle()
                    .fill(colors.border.swiftUIColor)
                    .frame(height: 1)
            }

            if let progress = indexingProgress, let store {
                IndexingProgressView(progress: progress, libraryName: store.libraryLabel(for: progress.libraryID), colors: colors)
                    .frame(maxHeight: allItems.isEmpty ? .infinity : nil)
            }
            if indexingProgress == nil || !allItems.isEmpty {
                contentArea(groups: groups, flattenedMentions: mentions)
            }
        }
        .background(colors.sidebarBackground.swiftUIColor)
        .onChange(of: targetDocumentID) { _, _ in fallbackNavigation.reset() }
        .onChange(of: focusedMentionID) { _, id in
            if let id { navigation.selectedID = id }
        }
        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
            guard !mentions.isEmpty, isFilterFocused || focusedMentionID != nil else { return .ignored }
            let index = M2KeyboardNavigation.movedIndex(
                current: selectedIndex, delta: key.key == .upArrow ? -1 : 1, count: mentions.count
            )
            navigation.selectedID = mentions[index].id
            if !isFilterFocused { focusedMentionID = mentions[index].id }
            return .handled
        }
        .onKeyPress(.return) {
            guard isFilterFocused || focusedMentionID != nil, mentions.indices.contains(selectedIndex) else { return .ignored }
            onOpenBacklink(mentions[selectedIndex])
            return .handled
        }
    }

    // MARK: - Header & Filter

    private func header(sourceCount: Int) -> some View {
        HStack(spacing: 6) {
            Text("BACKLINKS")
                .font(.system(size: 10, weight: .semibold))
                .tracking(0.6)
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 4)

            if case .loading = state, indexingProgress == nil {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Loading backlinks")
            } else if case .loaded = state, sourceCount > 0 || indexingProgress == nil {
                Text("\(sourceCount)")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                    .accessibilityLabel(sourceCount == 1 ? "1 linking document" : "\(sourceCount) linking documents")
            }

            if let onRefresh {
                Button {
                    onRefresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .frame(width: 20, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Refresh Backlinks")
                .accessibilityLabel("Refresh Backlinks")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var filterBar: some View {
        @Bindable var navigation = navigation
        return HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .accessibilityHidden(true)

            TextField("Filter backlinks…", text: $navigation.filter)
                .textFieldStyle(.plain)
                .autocorrectionDisabled(true)
                .font(.system(size: 11.5))
                .foregroundStyle(colors.text.swiftUIColor)
                .focused($isFilterFocused)
                .accessibilityLabel("Filter backlinks")

            if !navigation.filter.isEmpty {
                Button {
                    navigation.filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear backlink filter")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(colors.windowBackground.swiftUIColor)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .stroke(colors.border.swiftUIColor, lineWidth: 1)
        )
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    // MARK: - Content

    @ViewBuilder
    private func contentArea(groups: [BacklinkSourceGroup], flattenedMentions: [BacklinkRowItem]) -> some View {
        switch state {
        case .noDocumentSelected:
            M2EmptyStateView(
                systemImage: "arrow.uturn.left.circle",
                title: "No document open",
                message: "Open a document to see which notes link to it.",
                colors: colors,
                maxMessageWidth: 190
            )

        case .loading:
            VStack(spacing: 10) {
                Spacer()
                ProgressView()
                    .controlSize(.small)
                Text("Looking for links to this document…")
                    .font(.system(size: 12))
                    .foregroundStyle(colors.mutedText.swiftUIColor)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(16)

        case .unavailable(let reason):
            M2EmptyStateView(
                systemImage: "exclamationmark.triangle.fill",
                tint: .orange,
                title: "Backlinks unavailable",
                message: reason,
                colors: colors,
                maxMessageWidth: 200
            ) {
                if let onRefresh {
                    Button {
                        onRefresh()
                    } label: {
                        M2SecondaryButtonLabel("Retry", systemImage: "arrow.clockwise", colors: colors)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Retry loading backlinks")
                }
            }

        case .loaded(let items):
            if items.isEmpty {
                let targetLabel = targetDocumentTitle ?? targetDocumentID?.fileName ?? "this document"
                M2EmptyStateView(
                    systemImage: "link",
                    title: "No backlinks yet",
                    message: "Notes that link to “\(targetLabel)” will appear here.",
                    colors: colors,
                    maxMessageWidth: 195
                )
            } else if groups.isEmpty {
                M2EmptyStateView(
                    systemImage: "line.3.horizontal.decrease.circle",
                    title: "No matching backlinks",
                    message: "Try a different filter term or clear the filter.",
                    colors: colors,
                    maxMessageWidth: 195
                ) {
                    Button {
                        navigation.filter = ""
                    } label: {
                        M2SecondaryButtonLabel("Clear Filter", colors: colors)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                let selectedMentionID = flattenedMentions.first { $0.id == navigation.selectedID }?.id
                    ?? (isFilterFocused ? flattenedMentions.first?.id : nil)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(flattenedMentions) { mention in
                                BacklinkMentionRow(mention: mention, location: location(mention.sourceDocumentID),
                                                   isSelected: mention.id == selectedMentionID, colors: colors) {
                                    navigation.selectedID = mention.id
                                    onOpenBacklink(mention)
                                }
                                .focused($focusedMentionID, equals: mention.id)
                                .id(mention.id)
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: selectedMentionID, initial: true) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
            }
        }
    }
}

extension BacklinkRowItem {
    var linkedRange: NSRange? {
        guard let contextSnippet, let linkText, !linkText.isEmpty else { return nil }
        let start = min(max(0, linkOffset ?? 0), contextSnippet.utf16.count)
        let range = (contextSnippet as NSString).range(of: linkText, range: NSRange(location: start, length: contextSnippet.utf16.count - start))
        return range.location == NSNotFound ? nil : range
    }

    var highlightedExcerpt: AttributedString? {
        guard let text = contextSnippet ?? linkText, !text.isEmpty else { return nil }
        guard let linkedRange, let range = Range(linkedRange, in: text) else { return AttributedString(text) }
        let before = text[..<range.lowerBound]
        let tail = before.suffix(22)
        let prefix: String
        if before.count > tail.count, let space = tail.firstIndex(where: \.isWhitespace) {
            prefix = "…" + tail[tail.index(after: space)...]
        } else {
            prefix = String(tail)
        }
        var result = AttributedString(prefix)
        var phrase = AttributedString(text[range])
        phrase.inlinePresentationIntent = .stronglyEmphasized
        result += phrase
        result += AttributedString(text[range.upperBound...])
        return result
    }
}

private struct BacklinkMentionRow: View {
    let mention: BacklinkRowItem
    let location: String
    let isSelected: Bool
    let colors: ThemePaletteColors
    let onSelect: () -> Void

    @State private var isHovered: Bool = false

    private var accessibilityLabelText: String {
        var parts: [String] = [
            "Backlink from \(mention.sourceTitle)",
            "path \(mention.sourceRelativePath)"
        ]
        if let heading = mention.sourceHeading, !heading.isEmpty {
            parts.append("under heading \(heading)")
        }
        if let linkText = mention.linkText, !linkText.isEmpty {
            parts.append("link text \(linkText)")
        }
        if let snippet = mention.contextSnippet, !snippet.isEmpty {
            parts.append(snippet)
        }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let filename = mention.sourceFileName == mention.sourceTitle ? nil : mention.sourceFileName
        let heading = mention.sourceHeading == mention.sourceTitle ? nil : mention.sourceHeading
        let detail = [filename, heading].compactMap { $0 }.joined(separator: " · ")
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    if mention.sourceFormat == .html { HTMLFileIcon() }
                    Text(mention.sourceTitle).font(.headline).lineLimit(1)
                    Spacer(minLength: 0)
                }
                if !detail.isEmpty {
                    Text(detail).font(.caption).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
                if mention.isDuplicateFileName || mention.isCrossLibrary || detail.isEmpty {
                    Text(location).font(.caption).lineLimit(1).truncationMode(.middle)
                }
                if let excerpt = mention.highlightedExcerpt {
                    Text(excerpt).font(.callout).lineLimit(2).multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .foregroundStyle(colors.text.swiftUIColor)
            .padding(9).contentShape(Rectangle())
            .background(colors.rowBackground(selected: isSelected, hovered: isHovered), in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain).onHover { isHovered = $0 }
        .help(mention.sourceRelativePath).accessibilityLabel(accessibilityLabelText)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

extension SearchResultRowItem {
    /// Excerpts collapse whitespace during indexing. Capture the linked words
    /// inside the full context so repeated labels still map to the right UTF-16 range.
    func backlinkRange(in text: NSString, from start: Int) -> NSRange? {
        guard let hit = highlights.first, hit.length > 0,
              hit.location <= snippet.utf16.count, hit.length <= snippet.utf16.count - hit.location,
              start >= 0, start < text.length else { return nil }
        let excerpt = snippet as NSString
        let range = NSRange(location: hit.location, length: hit.length)
        func pattern(_ part: String) -> String {
            NSRegularExpression.escapedPattern(for: part).replacingOccurrences(of: " ", with: #"\s++"#)
        }
        let prefix = pattern(excerpt.substring(to: range.location))
        let words = pattern(excerpt.substring(with: range))
        let suffix = pattern(excerpt.substring(from: NSMaxRange(range)))
        let expression = try? NSRegularExpression(pattern: prefix + "(" + words + ")" + suffix)
        let scope = NSRange(location: start, length: text.length - start)
        return expression?.firstMatch(in: text as String, range: scope)?.range(at: 1)
    }
}
