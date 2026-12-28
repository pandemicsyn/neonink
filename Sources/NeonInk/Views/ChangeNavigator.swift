import NeonInkCore
import SwiftUI

struct ChangeNavigation {
    let previous: () -> Void
    let next: () -> Void
}

extension FocusedValues {
    @Entry var changeNavigation: ChangeNavigation?
}

struct ChangeCursor: Equatable {
    var index = 0

    func clamped(to count: Int) -> Int { max(0, min(count - 1, index)) }

    func stepping(_ offset: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return (clamped(to: count) + offset + count) % count
    }
}

extension DiffHunk {
    private var changeHeading: String? {
        guard let heading = sectionHeading?.components(separatedBy: " › ").last, !heading.isEmpty else { return nil }
        return heading
    }

    var changeTitle: String { changeHeading ?? "Line \(jumpTargetCurrentLineNumber)" }

    func changeMenuTitle(number: Int) -> String {
        let suffix = changeHeading == nil ? "" : " · line \(jumpTargetCurrentLineNumber)"
        return "\(number). \(changeTitle)\(suffix)"
    }
}

/// Used by both saved-revision comparisons and draft recovery. The selection is owned
/// by the host, so switching layouts or editing the draft does not reset it.
struct ChangeNavigator: View {
    let hunks: [DiffHunk]
    @Binding var cursor: ChangeCursor
    let scroll: (String) -> Void
    var focusFirst = false
    @FocusState private var focused: Bool
    @AccessibilityFocusState private var accessibilityFocused: Bool

    private var position: Int { cursor.clamped(to: hunks.count) }

    var body: some View {
        if !hunks.isEmpty {
            HStack(spacing: 8) {
                Button("Previous Change", systemImage: "chevron.up") { step(-1) }
                    .labelStyle(.iconOnly).help("Previous Change (⌥⌘[)")
                Text("\(position + 1) of \(hunks.count)").monospacedDigit().fixedSize()
                    .accessibilityLabel("Change \(position + 1) of \(hunks.count)")
                Button("Next Change", systemImage: "chevron.down") { step(1) }
                    .labelStyle(.iconOnly).help("Next Change (⌥⌘])")
                    .focused($focused).accessibilityFocused($accessibilityFocused)
                Menu {
                    ForEach(Array(hunks.enumerated()), id: \.element.id) { index, hunk in
                        Button(hunk.changeMenuTitle(number: index + 1)) {
                            select(index)
                        }
                    }
                } label: {
                    Text(hunks[position].changeTitle).lineLimit(1).truncationMode(.middle)
                }
                .menuStyle(.borderlessButton)
                .frame(maxWidth: 220)
                .accessibilityLabel("Jump to change")
                .accessibilityValue(hunks[position].changeTitle)
            }
            .controlSize(.small)
            .font(.callout)
            .focusedSceneValue(\.changeNavigation, ChangeNavigation(previous: { step(-1) }, next: { step(1) }))
            .onAppear {
                if focusFirst {
                    focused = true
                    accessibilityFocused = true
                    announce(position)
                }
                if position > 0 { scroll(hunks[position].id) }
            }
        }
    }

    private func step(_ offset: Int) { select(cursor.stepping(offset, count: hunks.count)) }

    private func select(_ index: Int) {
        guard hunks.indices.contains(index) else { return }
        cursor.index = index
        scroll(hunks[index].id)
        announce(index)
    }

    private func announce(_ index: Int) {
        AccessibilityNotification.Announcement("Change \(index + 1) of \(hunks.count), \(hunks[index].changeTitle)").post()
    }
}

struct ChangeRangeDetails: View {
    let hunk: DiffHunk
    @State private var expanded = false

    var body: some View {
        Button("Patch details", systemImage: "info.circle") { expanded.toggle() }
            .labelStyle(.iconOnly).buttonStyle(.plain)
            .help(hunk.headerRangeLabel)
            .popover(isPresented: $expanded) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(hunk.sectionHeading ?? hunk.changeTitle).font(.headline)
                    Text(hunk.headerRangeLabel).font(.body.monospaced()).textSelection(.enabled)
                }.padding()
            }
    }
}
