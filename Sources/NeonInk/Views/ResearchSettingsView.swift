import NeonInkCore
import NeonInkKit
import SwiftUI

struct ResearchSettingsView: View {
    let store: AppStore
    @State private var confirmingReset = false
    @State private var key = ""
    @State private var limit = ""
    @State private var message: String?

    private var service: ExaResearchService { store.researchService }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("Research").font(.title2.bold())
                Text("Search the web from a passage or preview a page in Collect. Exa receives the search you send or the public web address you choose. Collect also works on your Mac without a key.")
                    .foregroundStyle(.secondary)
                if service.storageFailed {
                    Text(ExaError.storage.localizedDescription).foregroundStyle(.red)
                }
                if let message {
                    Text(message).foregroundStyle(.red)
                }
                card("Exa API key") {
                    if service.storageFailed {
                        Button("Reset Research Settings…", role: .destructive) { confirmingReset = true }
                            .alert("Reset Research settings?", isPresented: $confirmingReset) {
                                Button("Cancel", role: .cancel) {}
                                Button("Reset", role: .destructive) {
                                    Task {
                                        do {
                                            try await service.reset()
                                            resetLimit()
                                            message = nil
                                        } catch { message = error.localizedDescription }
                                    }
                                }
                            } message: {
                                Text("This removes the Exa key, turns off research for all libraries and agents, and clears the spending estimate. The monthly limit will be zero. If library settings can’t be recovered, saving a new key turns on Exa for all libraries. Charges from Exa still apply.")
                            }
                    } else if service.hasKey {
                        HStack {
                            Label(service.changingKey ? "Updating Keychain…" : service.removalFailed ? "Key change incomplete" : "Saved in Keychain", systemImage: "key")
                            Spacer()
                            Button("Remove Key", role: .destructive) { changeKey(nil) }
                        }
                        if service.changingKey {
                            detail("Exa is paused while your key changes.")
                        } else if service.removalFailed {
                            detail("Exa is paused. Choose Remove Key to clear any saved key. You can then add it again.")
                        } else {
                            detail("Removing the key turns off Exa everywhere. Your notes stay on your Mac.")
                        }
                    } else {
                        HStack {
                            SecureField("Paste your Exa API key", text: $key)
                                .onSubmit { if !key.isEmpty { changeKey(key) } }
                            Button("Save in Keychain") { changeKey(key) }.disabled(key.isEmpty)
                        }
                        Link("Get a key from Exa", destination: URL(string: "https://dashboard.exa.ai/api-keys")!)
                    }
                }.disabled(service.changingKey)
                card("Monthly spending") {
                    HStack {
                        TextField("Limit in US dollars", text: $limit)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 260)
                            .onSubmit(saveLimit)
                        Button("Apply", action: saveLimit)
                    }
                    TimelineView(.periodic(from: .now, by: 60)) { _ in
                        let spent = Double(service.estimatedMills) / 1000
                        let budget = Double(service.limitCents) / 100
                        ProgressView(value: min(spent, budget), total: max(budget, 0.01)) {
                            Text("\(spent.formatted(.currency(code: "USD").precision(.fractionLength(3)))) estimated of \(budget.formatted(.currency(code: "USD")))")
                        }
                        if spent >= budget { Text("Paid requests are paused.").fontWeight(.medium) }
                    }
                    detail("This Mac shares one limit across libraries and agents. We count at least $0.007 per search and $0.001 per preview, even if the request fails. Estimates reset on the first of each month (UTC). Exa’s bill may differ.")
                }.disabled(service.storageFailed)
                card("Libraries") {
                    detail("With a saved key, Exa is on for all current and future libraries unless you turn it off here. Agents need separate permission to spend credits.")
                    ForEach(store.libraries) { library in
                        libraryRow(library)
                        if library.id != store.libraries.last?.id { Divider() }
                    }
                }.disabled(!service.hasKey || service.removalFailed || service.changingKey || service.storageFailed)
            }.padding(24)
        }
        .onAppear { resetLimit() }
        .onDisappear { key = "" }
    }

    @ViewBuilder
    private func libraryRow(_ library: LibraryRecord) -> some View {
        let id = library.id
        Toggle(isOn: Binding(get: { service.enabled(for: id) }, set: { value in
            apply { try service.setEnabled(value, for: id) }
        })) {
            VStack(alignment: .leading) {
                Text("Use Exa in \(library.displayName)").fontWeight(.medium)
                detail(library.rootPath)
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.toggleStyle(.switch)
        if service.enabled(for: id) {
            let shared = store.mcpAccessLevel(for: id) != .off
            Toggle("Let agents spend my Exa credits", isOn: Binding(get: { service.agentsEnabled(for: id) }, set: { value in
                apply { try service.setAgents(value, for: id) }
            }))
            .accessibilityLabel("Let agents spend my Exa credits in \(library.displayName)")
            .disabled(!shared && !service.agentsEnabled(for: id))
            detail(shared ? "With this on, any connected agent can spend your credits and send note text to Exa without asking. This includes Claude Desktop and agents with Read Only access. Saving notes still requires Read & Write." : "Share this library in Agents before allowing agents to search.")
        }
    }

    private func card(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 10, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
        }
    }

    private func detail(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func apply(_ action: () throws -> Void) {
        do {
            try action()
            message = nil
        } catch { message = error.localizedDescription }
    }

    private func changeKey(_ value: String?) {
        key = ""
        Task {
            do {
                try await service.replaceKey(with: value)
                message = nil
            } catch { message = error.localizedDescription }
        }
    }

    private func resetLimit() {
        limit = (Double(service.limitCents) / 100).formatted(.number.grouping(.never).precision(.fractionLength(2)))
    }

    static func limitCents(_ limit: String, locale: Locale) -> Int? {
        let input = limit.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
        var normalized = ""
        for scalar in input.unicodeScalars {
            if scalar.properties.numericType == .decimal, let digit = Character(scalar).wholeNumberValue {
                normalized += String(digit)
            } else {
                normalized.unicodeScalars.append(scalar)
            }
        }
        guard normalized.wholeMatch(of: /[0-9]{1,5}(\.[0-9]{1,2})?/) != nil,
              let dollars = Double(normalized), dollars <= 10000 else { return nil }
        return Int((dollars * 100).rounded())
    }

    private func saveLimit() {
        guard let cents = Self.limitCents(limit, locale: .current) else {
            message = "Enter an amount from 0 to 10,000 with up to two decimal places."
            return
        }
        apply { try service.setLimit(cents: cents) }
        resetLimit()
    }
}
