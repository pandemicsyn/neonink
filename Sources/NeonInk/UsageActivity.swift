import AppKit
import NeonInkKit
import SwiftUI

extension String {
    var usageWords: Int {
        var count = 0
        enumerateSubstrings(in: startIndex..<endIndex, options: [.byWords, .substringNotRequired]) { _, _, _, _ in count += 1 }
        return count
    }
}

extension EnvironmentValues {
    @Entry var writingHistory: UsageHistory?
}

struct ReadingActivity: ViewModifier {
    let store: AppStore
    @Environment(\.controlActiveState) private var activity

    func body(content: Content) -> some View {
        let document = store.isPresentingWhatsNew || store.noteDrafts.active != nil ? nil : store.loadedDocument?.id
        let reading = document != nil && store.sourceEditor.mode != .source && activity == .key && store.usage.enabled
        content
            .task(id: reading) {
                guard reading else { return }
                while !Task.isCancelled {
                    let sequence = store.sourceEditor.session.localEditSequence
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                    guard !Task.isCancelled, NSApp.isActive, sequence == store.sourceEditor.session.localEditSequence,
                          [CGEventType.mouseMoved, .scrollWheel, .keyDown, .leftMouseDown].contains(where: { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) < 120 }) else { continue }
                    store.usage.record([.readingSeconds: 10])
                }
            }
    }
}
