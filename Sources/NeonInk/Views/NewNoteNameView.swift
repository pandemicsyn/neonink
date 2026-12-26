import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct NewNoteNameView: View {
    let store: AppStore
    @Bindable var title: NewNoteTitle
    @FocusState private var focused: Bool
    @State private var selection: TextSelection?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            TextField("Note title", text: $title.name, selection: $selection)
                .textFieldStyle(.plain)
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(store.activeColors.text.swiftUIColor)
                .focused($focused)
                .accessibilityLabel("Note title")
                .accessibilityHint("Press Return to write, or Escape to keep the original name.")
                .disabled(title.submitting)
                .onAppear {
                    focused = true
                    selection = TextSelection(range: title.name.startIndex..<title.name.endIndex)
                }
                .onSubmit {
                    store.submitNewNoteTitle(title)
                    focusBody()
                }
                .onExitCommand {
                    store.newNoteTitle = nil
                    focusBody()
                }
                .onChange(of: focused) { _, active in
                    if !active, title.error == nil { store.submitNewNoteTitle(title) }
                }
            if let error = title.error {
                Text(error).font(.callout).foregroundStyle(store.activeColors.mutedText.swiftUIColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func focusBody() {
        if let view = store.sourceEditor.readingPosition.view { view.window?.makeFirstResponder(view) }
    }
}
