import Accessibility
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct NoteTagPicker: View {
    let store: AppStore
    let request: NoteTagRequest
    let added: () -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var typing: Bool
    @State private var note: CommandDestination?
    @State private var options: NoteTagOptions?
    @State private var input = ""
    @State private var index = 0
    @State private var hovered: String?
    @State private var adding: String?
    @State private var problem: String?
    @AppStorage(NoteTagRequest.learnedKey) private var learnedTags = false

    private var colors: ThemePaletteColors { store.activeColors }

    /// Reset selection with the edit. A delayed reset can undo a Down Arrow
    /// pressed before the next redraw.
    private var query: Binding<String> {
        Binding(get: { input }, set: { value in
            guard input != value else { return }
            input = value
            index = 0
        })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Tag \(request.id.fileName)").font(.headline).lineLimit(1).truncationMode(.middle)
                    .help(request.id.relativePath)
                Spacer()
                Button("Close", systemImage: "xmark.circle.fill") { dismiss() }
                    .buttonStyle(.plain).labelStyle(.iconOnly).foregroundStyle(colors.mutedText.swiftUIColor)
                    .keyboardShortcut(.cancelAction).disabled(adding != nil)
            }
            if let problem {
                Text(problem).fixedSize(horizontal: false, vertical: true)
            } else if let options {
                choices(options)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 76)
            }
        }
        .padding(16)
        .frame(width: 318, alignment: .leading)
        .controlSize(.regular)
        .foregroundStyle(colors.text.swiftUIColor)
        .background(colors.windowBackground.swiftUIColor.mix(with: colors.text.swiftUIColor, by: 0.05))
        .tint(colors.accent.swiftUIColor)
        .interactiveDismissDisabled(adding != nil)
        .onChange(of: problem) {
            if let problem { AccessibilityNotification.Announcement(problem).post() }
        }
        .task {
            do {
                (note, options) = try await request.load(in: store)
                input = request.initialTag
            } catch {
                if !Task.isCancelled { problem = error.localizedDescription }
            }
        }
        .task(id: adding) {
            guard let adding, let note else { return }
            do {
                try await note.addTag(adding, in: store) { !Task.isCancelled }
                learnedTags = true
                added()
            } catch {
                guard !Task.isCancelled else { return }
                self.adding = nil
                problem = error.localizedDescription
            }
        }
    }

    @ViewBuilder private func choices(_ options: NoteTagOptions) -> some View {
        let (rows, hint) = options.suggestions(input)
        let selected = rows.indices.contains(index) ? rows[index] : rows.first
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if !input.hasPrefix("#") {
                    Text("#").foregroundStyle(colors.mutedText.swiftUIColor).accessibilityHidden(true)
                }
                TextField("Find or create a tag", text: query)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .focused($typing)
                    .onAppear { typing = true }
                    .onSubmit {
                        // The field can retain its submit handler across arrow
                        // presses. Read the current selection at Return.
                        let current = options.suggestions(input).rows
                        if current.indices.contains(index) { add(current[index]) }
                    }
                    .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                        let count = options.suggestions(input).rows.count
                        guard count > 0, (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText() != true else { return .ignored }
                        index = (index + (press.key == .upArrow ? count - 1 : 1)) % count
                        return .handled
                    }
                    .accessibilityHint("Use the arrow keys to choose a tag, then press Return to add it.")
            }
            .padding(.horizontal, 9).frame(height: 30)
            .background(colors.readerBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(typing ? colors.accent.swiftUIColor : colors.border.swiftUIColor))
            if let hint {
                Text(hint).foregroundStyle(colors.mutedText.swiftUIColor).padding(.vertical, 4)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 2) {
                    ForEach(rows, id: \.name) { row in
                        choice(row, selected: row == selected)
                    }
                }
            }
        }
        .disabled(adding != nil)
        .onChange(of: selected) {
            guard let selected, let position = rows.firstIndex(of: selected) else { return }
            let name = selected.isNew ? "Create #\(selected.name)" : "#\(selected.name)"
            AccessibilityNotification.Announcement("\(name), \(position + 1) of \(rows.count)").post()
        }
        .onChange(of: hint) {
            if let hint { AccessibilityNotification.Announcement(hint).post() }
        }
        Divider()
        Group {
            if let selected {
                Text("Adds #\(selected.name) at the end of the note. You can also type it as you write.")
            } else {
                Text("You can also type #travel directly in a note.")
            }
        }
        .font(.callout).foregroundStyle(colors.mutedText.swiftUIColor)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func choice(_ row: NoteTagOptions.Choice, selected: Bool) -> some View {
        Button { add(row) } label: {
            HStack(spacing: 8) {
                Image(systemName: row.isNew ? "plus" : "tag")
                    .foregroundStyle(selected ? colors.accent.swiftUIColor : colors.mutedText.swiftUIColor)
                    .frame(width: 15)
                Text(row.isNew ? "Create #\(row.name)" : "#\(row.name)").lineLimit(1).truncationMode(.middle)
                Spacer()
                if selected { Image(systemName: "return").font(.caption).accessibilityHidden(true) }
            }
            .padding(.horizontal, 9).frame(height: 28)
            .background(selected ? colors.accent.swiftUIColor.opacity(0.18) : colors.text.swiftUIColor.opacity(hovered == row.name ? 0.06 : 0),
                        in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Results can move under a stationary pointer. Only a click chooses
        // a different row from the one marked for Return.
        .onHover { inside in
            if inside { hovered = row.name } else if hovered == row.name { hovered = nil }
        }
        .help("Add #\(row.name) to \(request.id.fileName)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func add(_ row: NoteTagOptions.Choice) {
        guard adding == nil else { return }
        adding = row.name
    }
}
