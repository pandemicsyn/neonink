import SwiftUI

struct QuickOpenFeedbackComparison: View {
    let input: QuickOpenFeedbackInput

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            QuickOpenReviewField(title: "Shared comment", text: input.comment)
            QuickOpenReviewField(title: "Earlier passage", text: input.earlier)
            QuickOpenReviewField(title: "Current passage", text: input.current)
                .padding(.leading, 10)
                .overlay(alignment: .leading) {
                    Capsule().fill(.tint).frame(width: 2).accessibilityHidden(true)
                }
        }
    }
}

struct QuickOpenFeedbackChooser: View {
    let store: AppStore
    let title: String
    let previousChoice: UUID?
    let back: () -> Void
    let cancel: () -> Void
    let advance: (_ input: QuickOpenFeedbackInput, _ showedChooser: Bool) -> Void

    @State private var inputs: [QuickOpenFeedbackInput] = []
    @State private var omitted: String?
    @State private var selected = 0
    @State private var issue: String?
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).font(.headline).lineLimit(1).accessibilityAddTraits(.isHeader)
            if let issue {
                Text(issue).fixedSize(horizontal: false, vertical: true)
            } else if inputs.isEmpty {
                ProgressView("Finding shared comments…").controlSize(.small)
            } else {
                if inputs.count > 1 {
                    Picker("Choose a comment", selection: $selected) {
                        ForEach(inputs.indices, id: \.self) { index in
                            Text("\(index + 1). \(label(inputs[index].comment))").tag(index)
                        }
                    }
                    .pickerStyle(.menu)
                }
                ScrollView {
                    QuickOpenFeedbackComparison(input: inputs[selected])
                }
                .frame(minHeight: 100, maxHeight: 300)
                if let omitted {
                    Text(omitted)
                        .font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("You’re comparing these passages on this Mac. Nothing has been sent.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Back", action: back).keyboardShortcut(.cancelAction)
                Spacer()
                Button("Cancel", action: cancel)
                if issue != nil {
                    Button("Try Again") {
                        guard !QuickOpenSheet.repeatingKey else { return }
                        inputs = []
                        issue = nil
                        attempt += 1
                    }.keyboardShortcut(.defaultAction)
                } else if !inputs.isEmpty {
                    Button("Use This Comment") {
                        guard !QuickOpenSheet.repeatingKey else { return }
                        let input = inputs[selected]
                        guard input.stillCurrent(in: store) else {
                            issue = QuickOpenFeedbackInput.Unavailable.changed.localizedDescription
                            return
                        }
                        advance(input, true)
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding()
        .task(id: attempt) {
            do {
                let choices = try await QuickOpenFeedbackInput.choices(in: store)
                try Task.checkCancellation()
                omitted = choices.omitted.summary
                // With nothing to choose, go straight to the local comparison or the
                // explicit send screen. Both show the full comment and both passages.
                if previousChoice == nil, omitted == nil, choices.inputs.count == 1, let only = choices.inputs.first {
                    advance(only, false)
                    return
                }
                inputs = choices.inputs
                // The list can be reordered while the approval screen is open.
                selected = inputs.firstIndex { $0.threadID == previousChoice } ?? 0
            } catch is CancellationError {
            } catch let error as QuickOpenFeedbackInput.Unavailable {
                issue = error.localizedDescription
            } catch {
                issue = "We couldn’t read shared comments. Open Review to check them."
            }
        }
    }

    /// Menu items show one line, so keep a comment's line breaks out.
    private func label(_ comment: String) -> String {
        let line = comment.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > 60 ? line.prefix(59) + "…" : line
    }
}
