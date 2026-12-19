import NeonInkCore
import SwiftUI

/// Themed backlinks inspector panel showing documents that link to the currently open document.
/// Designed to match `ReaderContainerView`'s right-hand `outlinePanel` styling.
public struct BacklinksPanelView: View {
    private let targetDocumentID: DocumentID?
    private let targetDocumentTitle: String?
    private let state: BacklinksPanelState
    private let selectedSourceDocumentID: DocumentID?
    private let colors: ThemePaletteColors
    private let onOpenBacklink: (BacklinkRowItem) -> Void
    private let onRefresh: (() -> Void)?

    @State private var filterQuery: String = ""
    @State private var keyboardSelectedIndex: Int = 0
    @FocusState private var isFilterFocused: Bool

    public init(
        targetDocumentID: DocumentID?,
        targetDocumentTitle: String? = nil,
        state: BacklinksPanelState,
        selectedSourceDocumentID: DocumentID? = nil,
        colors: ThemePaletteColors,
        onOpenBacklink: @escaping (BacklinkRowItem) -> Void,
        onRefresh: (() -> Void)? = nil
    ) {
        self.targetDocumentID = targetDocumentID
        self.targetDocumentTitle = targetDocumentTitle
        self.state = state
        self.selectedSourceDocumentID = selectedSourceDocumentID
        self.colors = colors
        self.onOpenBacklink = onOpenBacklink
        self.onRefresh = onRefresh
    }

    private var allItems: [BacklinkRowItem] {
        state.items
    }

    private var filteredItems: [BacklinkRowItem] {
        BacklinksPresentation.filter(allItems, query: filterQuery)
    }

    private var sourceGroups: [BacklinkSourceGroup] {
        BacklinksPresentation.groupedSources(from: filteredItems)
    }

    private var flattenedMentions: [BacklinkRowItem] {
        sourceGroups.flatMap(\.mentions)
    }

    private var showFilterField: Bool {
        if case .loaded(let items) = state {
            return items.count >= 4 || !filterQuery.isEmpty
        }
        return false
    }

    public var body: some View {
        let mentions = flattenedMentions
        let groups = sourceGroups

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

            contentArea(groups: groups, flattenedMentions: mentions)
        }
        .background(colors.sidebarBackground.swiftUIColor)
        .onChange(of: targetDocumentID) { _, _ in
            filterQuery = ""
            keyboardSelectedIndex = 0
        }
        .onChange(of: filterQuery) { _, _ in
            keyboardSelectedIndex = 0
        }
        .onChange(of: mentions.count) { _, newCount in
            keyboardSelectedIndex = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: newCount) ?? 0
        }
        .onKeyPress(.upArrow) {
            guard !mentions.isEmpty else { return .ignored }
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: keyboardSelectedIndex,
                delta: -1,
                count: mentions.count
            )
            return .handled
        }
        .onKeyPress(.downArrow) {
            guard !mentions.isEmpty else { return .ignored }
            keyboardSelectedIndex = M2KeyboardNavigation.movedIndex(
                current: keyboardSelectedIndex,
                delta: 1,
                count: mentions.count
            )
            return .handled
        }
        .onKeyPress(.return) {
            guard let idx = M2KeyboardNavigation.clampedIndex(keyboardSelectedIndex, count: mentions.count) else {
                return .ignored
            }
            onOpenBacklink(mentions[idx])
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

            if case .loading = state {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Loading backlinks")
            } else if case .loaded = state {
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
        HStack(spacing: 6) {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(colors.mutedText.swiftUIColor)
                .accessibilityHidden(true)

            TextField("Filter backlinks…", text: $filterQuery)
                .textFieldStyle(.plain)
                .autocorrectionDisabled(true)
                .font(.system(size: 11.5))
                .foregroundStyle(colors.text.swiftUIColor)
                .focused($isFilterFocused)
                .accessibilityLabel("Filter backlinks")

            if !filterQuery.isEmpty {
                Button {
                    filterQuery = ""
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
                Text("Finding backlinks…")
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
                        filterQuery = ""
                    } label: {
                        M2SecondaryButtonLabel("Clear Filter", colors: colors)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                let selectedMentionID: String? = M2KeyboardNavigation
                    .clampedIndex(keyboardSelectedIndex, count: flattenedMentions.count)
                    .map { flattenedMentions[$0].id }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(groups) { group in
                                BacklinkSourceGroupCard(
                                    group: group,
                                    selectedMentionID: selectedMentionID,
                                    isSourceOpenInReader: selectedSourceDocumentID == group.sourceDocumentID,
                                    colors: colors
                                ) { mention in
                                    if let idx = flattenedMentions.firstIndex(where: { $0.id == mention.id }) {
                                        keyboardSelectedIndex = idx
                                    }
                                    onOpenBacklink(mention)
                                }
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: keyboardSelectedIndex) { _, newIndex in
                        if flattenedMentions.indices.contains(newIndex) {
                            proxy.scrollTo(flattenedMentions[newIndex].id, anchor: .center)
                        }
                    }
                }
            }
        }
    }
}

// MARK: - Grouped Source Card

private struct BacklinkSourceGroupCard: View {
    let group: BacklinkSourceGroup
    let selectedMentionID: String?
    let isSourceOpenInReader: Bool
    let colors: ThemePaletteColors
    let onOpenMention: (BacklinkRowItem) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            // Source document header
            HStack(alignment: .center, spacing: 5) {
                Image(systemName: M2FormatIcons.systemImage(for: group.sourceFormat))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(
                        isSourceOpenInReader
                            ? colors.accent.swiftUIColor
                            : (group.sourceFormat == .html ? colors.link.swiftUIColor : colors.mutedText.swiftUIColor)
                    )
                    .frame(width: 14)
                    .accessibilityHidden(true)

                Text(group.sourceTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(colors.text.swiftUIColor)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                if group.totalOccurrences > 1 {
                    Text("\(group.totalOccurrences)")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill(colors.windowBackground.swiftUIColor)
                        )
                        .accessibilityLabel("\(group.totalOccurrences) links")
                }
            }

            // Relative path (+ library badge if cross-library or duplicate filename)
            HStack(spacing: 5) {
                if group.isCrossLibrary {
                    M2LibraryBadge(name: group.libraryName, emphasized: true, colors: colors)
                }

                Text(group.sourceRelativePath)
                    .font(.system(size: 10.5, weight: group.isDuplicateFileName ? .medium : .regular))
                    .foregroundStyle(
                        group.isDuplicateFileName
                            ? colors.text.swiftUIColor.opacity(0.8)
                            : colors.mutedText.swiftUIColor
                    )
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .padding(.leading, 19)

            // Individual mentions inside this source document
            VStack(alignment: .leading, spacing: 3) {
                ForEach(group.mentions) { mention in
                    BacklinkMentionRow(
                        mention: mention,
                        isSelected: mention.id == selectedMentionID,
                        colors: colors
                    ) {
                        onOpenMention(mention)
                    }
                    .id(mention.id)
                }
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(colors.windowBackground.swiftUIColor.opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(colors.border.swiftUIColor.opacity(0.85), lineWidth: 1)
        )
    }
}

private struct BacklinkMentionRow: View {
    let mention: BacklinkRowItem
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
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 4) {
                if let heading = mention.sourceHeading, !heading.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "number")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(colors.accent.swiftUIColor)
                            .accessibilityHidden(true)

                        Text(heading)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(colors.text.swiftUIColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                if let snippet = mention.contextSnippet, !snippet.isEmpty {
                    Text(snippet)
                        .font(.system(size: 11))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let linkText = mention.linkText, !linkText.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "link")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(colors.link.swiftUIColor)
                            .accessibilityHidden(true)

                        Text(linkText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(colors.link.swiftUIColor)
                            .underline(true, color: colors.link.swiftUIColor.opacity(0.7))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                } else {
                    Text("Open linking document")
                        .font(.system(size: 11))
                        .foregroundStyle(colors.link.swiftUIColor)
                }
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(
                        isSelected ? colors.accent.swiftUIColor.opacity(0.45) : Color.clear,
                        lineWidth: 1
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
        .accessibilityLabel(accessibilityLabelText)
        .accessibilityHint("Open \(mention.sourceTitle) at this link")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var backgroundColor: Color {
        if isSelected {
            return colors.selection.swiftUIColor
        }
        if isHovered {
            return colors.selection.swiftUIColor.opacity(0.45)
        }
        return Color.clear
    }
}
