import Charts
import NeonInkKit
import SwiftUI

struct UsageSettingsView: View {
    let history: UsageHistory
    enum Period: String, CaseIterable {
        case week = "7 days", month = "30 days", year = "This year"

        func start(_ now: Date) -> Date {
            let calendar = Calendar(identifier: .gregorian)
            if self == .year { return calendar.dateInterval(of: .year, for: now)?.start ?? now }
            return calendar.date(byAdding: .day, value: self == .week ? -6 : -29, to: calendar.startOfDay(for: now)) ?? now
        }
    }

    @State private var period = Period.week
    @State private var loadedPeriod: Period?
    @State private var rows: [UsageRow] = []
    @State private var confirming = false
    @State private var now = Date.now
    @State private var clearing = false

    private func total(_ metric: UsageMetric) -> Int { rows.total(metric) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Usage").font(.title2.bold())
                    Spacer()
                    Picker("Period", selection: $period) {
                        ForEach(Period.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                }
                if history.failed { Text("Neon Ink couldn’t read or update all usage data. Check available disk space. If the problem continues, Clear History removes all saved totals so you can start over.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                if loadedPeriod != period { ProgressView() } else if rows.isEmpty && history.failed {
                    Text("Usage totals are unavailable.").foregroundStyle(.secondary)
                } else if rows.isEmpty {
                    ContentUnavailableView("No activity for this period", systemImage: "chart.bar",
                                           description: Text(history.enabled ? "Totals appear as you read, write and use services on this Mac." : "Usage tracking is off."))
                } else {
                    spending
                    activity
                }
                Divider()
                Toggle("Keep usage history on this Mac", isOn: Binding(get: { history.enabled }, set: history.setEnabled))
                    .toggleStyle(.switch)
                Text("Neon Ink saves daily totals without note names, text or recordings. Turning this off keeps earlier totals. Clearing history leaves your research budget unchanged.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("Clear History…") { confirming = true }
                    .disabled(clearing)
                    .alert("Clear all usage history?", isPresented: $confirming) {
                        Button("Cancel", role: .cancel) {}
                        Button("Clear History", role: .destructive) {
                            clearing = true
                            Task {
                                await history.clear()
                                rows = []
                                clearing = false
                            }
                        }
                    } message: { Text("This removes every period on this Mac. You can’t undo this.") }
            }.padding(24)
        }
        .task(id: clearing ? nil : period) {
            guard !clearing else { return }
            repeat {
                let date = Date.now
                let result = await history.rows(from: period.start(date), through: date)
                guard !Task.isCancelled else { return }
                loadedPeriod = period
                now = date
                rows = result
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            } while !Task.isCancelled
        }
    }

    private var spending: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Estimated spend").font(.headline)
            Text(rows.cost).font(.system(size: 30, weight: .semibold, design: .rounded)).monospacedDigit()
            if total(.nanoDollars) > 0 {
                Chart(bars, id: \.date) { item in
                    BarMark(x: .value("Date", item.date, unit: period == .year ? .month : .day),
                            y: .value("USD", item.cost))
                        .foregroundStyle(Color.accentColor.gradient).cornerRadius(3)
                }
                .chartYAxis(.hidden).frame(height: 88)
            }
            ForEach(providers, id: \.self) { name in
                let data = rows.filter { $0.provider == name }
                let count = data.total(.suggestions) + data.total(.voice) + data.total(.utility) + data.total(.searches) + data.total(.previews)
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(name).fontWeight(.medium).textSelection(.enabled)
                        Text("Requests \(count.formatted())" + (data.contains { $0.metric == .tokens } ? " · Tokens \(data.total(.tokens).formatted())" : ""))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if data.contains(where: { $0.metric == .nanoDollars }) { Text(data.cost).monospacedDigit() }
                }
            }
            Text("Includes reported OpenRouter costs and Exa estimates. Subscription fees are excluded. Token counts include only reported usage.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if total(.unpriced) > 0 {
                Text("OpenRouter requests missing a price: \(total(.unpriced)). The total may be low.").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(16).background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 12))
    }

    private var providers: [String] { Set(rows.map(\.provider)).subtracting([""]).sorted() }

    private var bars: [(date: Date, cost: Double)] {
        let calendar = Calendar(identifier: .gregorian)
        let monthly = period == .year
        let start = period.start(now)
        let costs = Dictionary(grouping: rows.filter { $0.metric == .nanoDollars }, by: { monthly ? $0.day / 100 : $0.day })
        return (0..<(monthly ? 12 : period == .week ? 7 : 30)).compactMap { offset in
            guard let date = calendar.date(byAdding: monthly ? .month : .day, value: offset, to: start), date <= now else { return nil }
            let key = UsageHistory.day(date) / (monthly ? 100 : 1)
            return (date, Double(costs[key]?.total(.nanoDollars) ?? 0) / 1e9)
        }
    }

    private func duration(_ metric: UsageMetric) -> String {
        Duration.seconds(total(metric)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated))
    }

    private var activity: some View {
        let days = Set(rows.filter { [.words, .notes, .accepted, .recordings, .edits].contains($0.metric) }.map(\.day)).count
        let shown = total(.shown)
        let rate = shown > 0 ? (Double(total(.accepted)) / Double(shown)).formatted(.percent.precision(.fractionLength(0))) : "—"
        return VStack(alignment: .leading, spacing: 10) {
            Text("Activity").font(.headline)
            LabeledContent("Writing days", value: days.formatted())
            LabeledContent("Words typed (estimated)", value: total(.words).formatted())
            LabeledContent("Notes created", value: total(.notes).formatted())
            LabeledContent("Documents opened", value: total(.opens).formatted())
            LabeledContent("Active reading", value: duration(.readingSeconds))
            Divider()
            LabeledContent("Suggestion requests", value: total(.suggestions).formatted())
            LabeledContent("Suggestions accepted", value: "\(total(.accepted)) of \(shown) shown · \(rate)")
            LabeledContent("Words accepted", value: total(.acceptedWords).formatted())
            LabeledContent("Recordings", value: "\(total(.recordings)) · \(duration(.seconds))")
            LabeledContent("Words transcribed", value: total(.spokenWords).formatted())
            LabeledContent("Voice edits applied", value: "\(total(.edits)) of \(total(.voice)) requests")
            LabeledContent("Question and rewrite requests", value: total(.utility).formatted())
            Divider()
            LabeledContent("Research searches", value: total(.searches).formatted())
            LabeledContent("Articles saved", value: total(.articles).formatted())
        }.labeledContentStyle(UsageLabelStyle()).monospacedDigit()
    }
}

private extension [UsageRow] {
    func total(_ metric: UsageMetric) -> Int { reduce(0) { $0 + ($1.metric == metric ? $1.value : 0) } }
    var cost: String {
        let dollars = Double(total(.nanoDollars)) / 1e9
        return dollars > 0 && dollars < 0.01 ? "< $0.01" : dollars.formatted(.currency(code: "USD"))
    }
}

private struct UsageLabelStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label.foregroundStyle(.secondary)
            Spacer()
            configuration.content
        }
    }
}
