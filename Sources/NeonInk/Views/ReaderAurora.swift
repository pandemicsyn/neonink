import SwiftUI

/// Mount once for a pending document, across file I/O, parsing and first paint.
/// Removing the view cancels the delay without slowing down the document itself.
struct ReaderAurora: View {
    let accent: Color
    var label: LocalizedStringKey = "Loading document"
    var delay: Duration = Self.delay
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
                    try await Task.sleep(for: delay)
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
            let phase: CGFloat = reduceMotion ? 0 : (drift ? 1 : -1)
            ZStack(alignment: .top) {
                if !reduceTransparency {
                    // Fade to clear inside each ellipse, without a blur pass on every frame.
                    glow(violet, strength: dark ? 0.36 : 0.24)
                        .frame(width: width * 0.54, height: 46)
                        .offset(x: width * (-0.13 + 0.08 * phase), y: -25 + 4 * phase)
                    glow(blue, strength: dark ? 0.38 : 0.25)
                        .frame(width: width * 0.38, height: 56)
                        .offset(x: width * (0.02 + 0.07 * phase), y: -31 - 4 * phase)
                    glow(mint, strength: dark ? 0.28 : 0.20)
                        .frame(width: width * 0.34, height: 42)
                        .offset(x: width * (0.15 + 0.05 * phase), y: -23 + 3 * phase)
                }
                Capsule()
                    .fill(ribbon)
                    .frame(width: width * 0.76, height: contrast == .increased ? 3 : 2)
                    .opacity(contrast == .increased ? 1 : 0.85)
                    .offset(x: width * 0.085 * phase)
            }
            .frame(width: width, alignment: .top)
            .animation(reduceMotion ? nil : .easeInOut(duration: 3.2).repeatForever(autoreverses: true), value: drift)
        }
        .frame(height: 30)
        .clipped()
        .onChange(of: reduceMotion, initial: true) { _, reduced in drift = !reduced }
    }

    private func glow(_ color: Color, strength: Double) -> some View {
        EllipticalGradient(
            colors: [color.opacity(strength), color.opacity(strength * 0.65), color.opacity(strength * 0.18), color.opacity(0)],
            center: .center, startRadiusFraction: 0, endRadiusFraction: 0.5
        )
    }
}
