import SwiftUI

struct WelcomeUpdates: View {
    let motionAvailable: Bool
    let flow: WelcomeFlow
    let finish: (Bool) -> Void
    @State private var email = ""
    @State private var error: String?
    @State private var sending = false
    @State private var left = false

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                VStack(spacing: 18) {
                    HStack(spacing: 8) {
                        Image(nsImage: AppIcon.neon.image ?? NSApp.applicationIconImage)
                            .resizable().frame(width: 38, height: 38).accessibilityHidden(true)
                        Text("Neon Ink").font(.system(size: 22, weight: .semibold))
                    }
                    Spacer()
                    if motionAvailable {
                        WelcomeMotionButton(flow: flow).buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 40)
                .frame(width: geometry.size.width / 3)
                ScrollView {
                    form
                        .frame(maxWidth: 430, alignment: .leading)
                        .padding(.horizontal, 44).padding(.vertical, 24)
                        .frame(maxWidth: .infinity, minHeight: geometry.size.height)
                }
                .background(WritingSetupStyle.navy)
            }
        }
        .foregroundStyle(.white)
        .tint(WritingSetupStyle.mint)
        .environment(\.colorScheme, .dark)
        .onDisappear { left = true }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Stay in the loop.").font(.system(size: 46, design: .serif)).accessibilityAddTraits(.isHeader)
            Text("We’ll send occasional emails about new releases and major milestones.")
                .font(.system(size: 17)).lineSpacing(3).foregroundStyle(.white.opacity(0.88))
            TextField("Email address (optional)", text: $email)
                .textContentType(.emailAddress)
                .textFieldStyle(.plain)
                .font(.system(size: 16))
                .padding(13)
                .background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.white.opacity(0.35)))
                .disabled(sending)
                .onChange(of: email) { error = nil }
                .padding(.top, 8)
            if let error { Text(error).foregroundStyle(.orange) }
            HStack(spacing: 12) {
                Button {
                    sending = true
                    error = nil
                    Task { await submit() }
                } label: {
                    WritingSetupStyle.action(sending ? "Signing up…" : "Get email updates")
                }
                .keyboardShortcut(.defaultAction)
                .disabled(sending || email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button {
                    left = true
                    finish(false)
                } label: {
                    Text(sending ? "Open library" : "Skip").fontWeight(.semibold)
                        .frame(minWidth: 100, minHeight: 36)
                        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.white.opacity(0.5)))
                }
                .keyboardShortcut(.cancelAction)
            }
            .buttonStyle(.plain)
            Text("You can use Neon Ink without signing up. Unsubscribe anytime.")
                .foregroundStyle(.white.opacity(0.76))
            Link("Follow @pandemicsyn on X ↗", destination: URL(string: "https://x.com/pandemicsyn")!)
                .foregroundStyle(WritingSetupStyle.mint)
                .padding(.top, 15)
        }
    }

    private func submit() async {
        defer { sending = false }
        do {
            let request = try UpdateSignup.request(email: email)
            let (_, response) = try await URLSession.shared.data(for: request)
            if let message = UpdateSignup.errorMessage(status: (response as? HTTPURLResponse)?.statusCode) {
                error = message
            } else {
                if !left { finish(true) }
            }
        } catch {
            self.error = "We couldn’t sign you up. Check your connection and try again."
        }
    }
}

enum UpdateSignup {
    static func request(email: String) throws -> URLRequest {
        var request = URLRequest(url: URL(string: "https://neonink.app/api/onboarding/signup")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["email": email.trimmingCharacters(in: .whitespacesAndNewlines)])
        return request
    }

    static func errorMessage(status: Int?) -> String? {
        switch status {
        case 202: nil
        case 400: "Check your email address and try again."
        case 429: "Please wait a minute before trying again."
        default: "We couldn’t sign you up. Please try again later."
        }
    }
}
