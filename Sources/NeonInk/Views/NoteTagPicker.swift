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
    @State private var adding: String?
    @State private var problem: String?

    private var colors: ThemePaletteColors { store.activeColors }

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
                UserDefaults.standard.set(true, forKey: NoteTagRequest.learnedKey)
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
                TextField("Find or create a tag", text: $input)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .focused($typing)
                    .onAppear { typing = true }
                    .onChange(of: input) { index = 0 }
                    .onSubmit {
                        // The field can retain its submit handler across arrow
                        // presses. Read the current selection at Return.
                        let current = options.suggestions(input).rows
                        if current.indices.contains(index) { add(current[index]) }
                    }
                    .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                        guard !rows.isEmpty else { return .ignored }
                        index = (index + (press.key == .upArrow ? rows.count - 1 : 1)) % rows.count
                        let active = rows[index]
                        let name = active.isNew ? "Create #\(active.name)" : "#\(active.name)"
                        AccessibilityNotification.Announcement("\(name), \(index + 1) of \(rows.count)").post()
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
                    ForEach(Array(rows.enumerated()), id: \.element.name) { position, row in
                        choice(row, selected: row == selected)
                            .onHover { if $0 { index = position } }
                    }
                }
            }
        }.disabled(adding != nil)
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
            .background(colors.accent.swiftUIColor.opacity(selected ? 0.18 : 0), in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Add #\(row.name) to \(request.id.fileName)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func add(_ row: NoteTagOptions.Choice) {
        guard adding == nil else { return }
        adding = row.name
    }
}
