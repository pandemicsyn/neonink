import NeonInkCore
import SwiftUI

/// The query as it was when Choose Dates opened. Cancel leaves it untouched.
struct DateFilterDraft: Identifiable {
    let id = UUID()
    let query: String
    let input: TagInput
}

struct DateFilterSheet: View {
    /// Either `modified:` or `-modified:`.
    let prefix: String
    let insert: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var hasStart = true
    @State private var hasEnd = true
    @State private var start = Calendar.current.date(byAdding: .day, value: -6, to: Date()) ?? Date()
    @State private var end = Date()

    static func filter(prefix: String, start: Date?, end: Date?, calendar: Calendar = SearchTime.live.calendar) -> String? {
        SearchModification.filterValue(from: start, through: end, calendar: calendar).map { prefix + $0 }
    }

    var body: some View {
        let filter = Self.filter(prefix: prefix, start: hasStart ? start : nil, end: hasEnd ? end : nil)
        VStack(alignment: .leading, spacing: 14) {
            Text(prefix.hasPrefix("-") ? "Exclude Dates" : "Choose Dates").font(.headline)
            Text(prefix.hasPrefix("-") ? "Skip files last changed on these dates." : "Find files last changed on these dates.")
                .foregroundStyle(.secondary)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 10) {
                row("From", accessibility: "Start date", isOn: $hasStart, date: $start)
                row("Through", accessibility: "End date", isOn: $hasEnd, date: $end)
            }
            if let filter {
                Text(filter).font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    .accessibilityLabel("Filter, \(filter)")
            } else {
                Text(hasStart || hasEnd ? "The start date is after the end date." : "Choose a start, an end or both.")
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Dates") { if let filter { insert(filter) } }
                    .keyboardShortcut(.defaultAction).disabled(filter == nil)
            }
        }
        .padding(20).frame(width: 340)
        // A focused date field keeps Return from reaching the default button.
        .onKeyPress(keys: [.return, KeyEquivalent("\u{3}")]) { press in
            guard press.modifiers.isDisjoint(with: [.command, .control, .option, .shift]) else { return .ignored }
            if let filter { insert(filter) }
            return .handled
        }
    }

    private func row(_ title: String, accessibility: String, isOn: Binding<Bool>, date: Binding<Date>) -> some View {
        GridRow {
            Toggle(title, isOn: isOn).accessibilityLabel("Use \(accessibility.lowercased())")
            DatePicker(accessibility, selection: date, displayedComponents: .date)
                .datePickerStyle(.compact).labelsHidden().disabled(!isOn.wrappedValue)
        }
    }
}
