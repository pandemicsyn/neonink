import SwiftUI

/// Mount once for a pending document, across file I/O, parsing and first paint.
/// Removing the view cancels the delay without slowing down the document itself.
struct ReaderAurora: View {
    let accent: Color
    var label: LocalizedStringKey = "Loading document"
    var returnToReader: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible = false

    static let delay: Duration = .milliseconds(350)

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .overlay(alignment: .top) {
                if visible {
                    AuroraRibbon(accent: accent)
                        .allowsHitTesting(false)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(label)
                        .transition(.opacity)
                }
            }
            .overlay {
                if visible, let returnToReader {
                    Button("Return to Reader", action: returnToReader)
                        .controlSize(.small)
                }
            }
            .task {
                do {
                    try await Task.sleep(for: Self.delay)
                    try Task.checkCancellation()
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                        visible = true
                    }
                } catch {
                    // The page arrived or the selection changed before the reveal.
                }
            }
    }
}

private struct AuroraRibbon: View {
    let accent: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var scheme
    @State private var drift = false

    var body: some View {
        let dark = scheme == .dark
        let mint = dark ? Color(red: 0.34, green: 1, blue: 0.79) : Color(red: 0, green: 0.66, blue: 0.58)
        let blue = dark ? Color(red: 0.26, green: 0.79, blue: 1) : Color(red: 0.08, green: 0.53, blue: 0.93)
        let violet = Color(red: 0.61, green: 0.4, blue: 1)
        let ribbon = LinearGradient(
            colors: [.clear, accent.opacity(0.55), violet, blue, mint, blue.opacity(0.6), .clear],
            startPoint: .leading, endPoint: .trailing
        )

        GeometryReader { bounds in
            let width = bounds.size.width
            let offset = reduceMotion ? 0 : width * (drift ? 0.085 : -0.085)
            ZStack(alignment: .top) {
                if !reduceTransparency {
                    Capsule()
                        .fill(ribbon)
                        .frame(width: width * 0.8, height: 12)
                        .blur(radius: 7)
                        .opacity(dark ? 0.32 : 0.22)
                        .offset(x: offset, y: -6)
                }
                Capsule()
                    .fill(ribbon)
                    .frame(width: width * 0.76, height: contrast == .increased ? 3 : 2)
                    .opacity(contrast == .increased ? 1 : 0.85)
                    .offset(x: offset)
            }
            .frame(width: width, alignment: .top)
            .animation(reduceMotion ? nil : .easeInOut(duration: 3.2).repeatForever(autoreverses: true), value: drift)
        }
        .frame(height: 22)
        .clipped()
        .onChange(of: reduceMotion, initial: true) { _, reduced in drift = !reduced }
    }
}
