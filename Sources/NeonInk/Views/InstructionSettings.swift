import NeonInkKit
import SwiftUI

struct InstructionSettings: View {
    private enum Section: String, CaseIterable {
        case general = "General Agent"
        case ask = "Ask My Notes"
        case voice = "Write by Voice"

        var key: WritableKeyPath<WritingInstructions, String> {
            switch self {
            case .general: \.general
            case .ask: \.ask
            case .voice: \.voice
            }
        }

        var detail: String {
            switch self {
            case .general: "Used by Claude Code and Codex in agent conversations and voice edits with tools."
            case .ask: "Guides the read-only agent in Ask My Notes. Choosing passages yourself skips these instructions."
            case .voice: "Applies to every voice edit. Neon Ink adds your saved writing style and the required edit format."
            }
        }
    }

    let service: SuggestionService
    @Environment(\.dismiss) private var dismiss
    @State private var draft: WritingInstructions
    @State private var section = Section.general
    @State private var preview = false
    @State private var error: String?

    init(service: SuggestionService) {
        self.service = service
        _draft = State(initialValue: service.writingInstructions)
    }

    private var fullText: String {
        if section == .ask { return draft.readOnlyPrompt }
        return section == .voice ? draft.voicePrompt(style: service.voiceInstructions, tools: service.voiceUsesTools, localTools: service.voiceUsesTools && service.voiceChoice?.kind == .openRouter) : draft.chatPrompt
    }

    private var previewTitle: String {
        if section == .ask { return "Ask My Notes" }
        if section == .general { return "Work with an Agent" }
        return service.voiceUsesTools ? "Write by Voice with agent tools" : "Write by Voice without agent tools"
    }

    private var validation: String? {
        guard let invalid = Section.allCases.first(where: { !WritingInstructions.isValid(draft[keyPath: $0.key]) }) else { return nil }
        let text = draft[keyPath: invalid.key]
        if text.utf8.count > 12000 { return "Shorten the instructions in \(invalid.rawValue) to 12,000 bytes or fewer." }
        if text.contains("\0") { return "Remove null characters from \(invalid.rawValue)." }
        return "Enter instructions in \(invalid.rawValue) or choose Restore Default."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Agent Instructions").font(.title2.bold())
            Picker("Instructions", selection: $section) {
                ForEach(Section.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            Text(section.detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                DisclosureGroup("View Full Instructions", isExpanded: $preview) { EmptyView() }
                    .fixedSize().fontWeight(.medium)
                Spacer()
                if preview {
                    Text(previewTitle).font(.callout).foregroundStyle(.secondary)
                } else {
                    Button("Restore Default") {
                        draft[keyPath: section.key] = WritingInstructions()[keyPath: section.key]
                    }.disabled(draft[keyPath: section.key] == WritingInstructions()[keyPath: section.key])
                }
            }
            Group {
                if preview {
                    ScrollView {
                        Text(verbatim: fullText).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }.accessibilityLabel("Full instructions for \(previewTitle)")
                } else {
                    TextEditor(text: $draft[dynamicMember: section.key])
                        .scrollContentBackground(.hidden).padding(9)
                        .accessibilityLabel("\(section.rawValue) instructions")
                }
            }
            .id(section)
            .font(.body).lineSpacing(3)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.background, in: .rect(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
            if let problem = validation ?? error {
                Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(preview ? "This is the text Neon Ink adds. Your provider may include its own instructions." :
                    "New conversations and voice edits send these instructions to your chosen service. Keep secrets out of them.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Changes") {
                    error = nil
                    do {
                        try service.saveInstructions(draft)
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                    .help("Save changes (⌘↩)").disabled(!draft.valid || draft == service.writingInstructions)
            }
        }
        .padding(22).frame(width: 610, height: 510)
        .onChange(of: draft) { error = nil }
    }
}
