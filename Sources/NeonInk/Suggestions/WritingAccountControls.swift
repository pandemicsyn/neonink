import NeonInkKit
import SwiftUI

/// Setup and Settings both show only models the current account can use. Keep a saved
/// choice that has gone away unselected until the person picks its replacement.
struct WritingModelPicker: View {
    let kind: SuggestionServiceKind
    let models: [String]
    @Binding var choice: WritingChoice?

    var body: some View {
        Picker("Model", selection: Binding(get: {
            models.first { $0 == choice?.tool }
        }, set: { choice?.tool = $0 })) {
            Text("Choose a model…").tag(String?.none)
            ForEach(models, id: \.self) { model in
                Text(WritingChoice(kind: kind, tool: model).name).tag(Optional(model))
            }
        }.labelsHidden()
    }
}

struct WritingAccountHelp: View {
    let kind: SuggestionServiceKind
    let status: WritingAccountStatus
    let retry: () -> Void
    @State private var loginFailure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch status {
            case .unsupported, .ready:
                Text("You’re signed in, but \(kind.title) didn’t list any supported models. Try updating \(kind.title), then check again.")
            case .checking:
                Text("Checking sign-in…").foregroundStyle(.secondary)
            case .missing:
                Text("Install \(kind.title) on this Mac or choose another service.")
                Button("Install \(kind.title)…") { WritingAccountSetup.install(kind) }
            case .otherAccount, .signedOut, .unconfirmedPlan:
                let account = kind == .codex ? "ChatGPT" : "Claude"
                if status == .unconfirmedPlan {
                    Text("You’re signed in, but we couldn’t confirm your Claude plan. Check again or switch accounts.")
                } else {
                    Text(status == .otherAccount
                        ? "\(kind.title) is using another account or billing method. Switch to your \(account) account in Terminal."
                        : "Sign in with your \(account) account in Terminal, then return here.")
                }
                Text("\(kind.title) will use this account everywhere on this Mac.").foregroundStyle(.secondary)
                Button(status == .signedOut ? "Sign in to \(kind.title)…" : "Switch account…") {
                    loginFailure = nil
                    WritingAccountSetup.signIn(kind) { message in
                        loginFailure = message
                        AccessibilityNotification.Announcement(message).post()
                    }
                }
                if let loginFailure { Text(loginFailure).foregroundStyle(.orange).textSelection(.enabled) }
            case .unknown:
                Text("We couldn’t check whether you’re signed in to \(kind.title).")
            }
            if status != .checking {
                Button("Check again", action: retry).buttonStyle(.link)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }
}
