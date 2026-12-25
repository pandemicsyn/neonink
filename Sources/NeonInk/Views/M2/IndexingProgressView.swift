import NeonInkCore
import NeonInkRendering
import SwiftUI

@MainActor
@Observable
final class LibraryIndexingStatus {
    private(set) var current: SearchIndexProgress?

    /// The serial index writer can publish without waiting for the main thread.
    /// Enqueue updates in order so a late count cannot resurrect a finished job.
    nonisolated func receive(_ progress: SearchIndexProgress?) {
        DispatchQueue.main.async { [weak self] in self?.current = progress }
    }
}

extension AppStore {
    func indexingProgress(for libraryID: UUID?) -> SearchIndexProgress? {
        guard let progress = indexingStatus.current,
              libraryID == nil || libraryID == progress.libraryID,
              !offlineLibraryIDs.contains(progress.libraryID),
              library(for: progress.libraryID) != nil else { return nil }
        return progress
    }
}

extension SearchIndexProgress {
    var countLabel: String {
        "\(completed.formatted()) of \(total.formatted()) \(total == 1 ? "document" : "documents")"
    }
}

struct IndexingProgressView: View {
    let progress: SearchIndexProgress
    let libraryName: String
    let colors: ThemePaletteColors

    static func title(for libraryName: String) -> String {
        "Updating search in \(libraryName)…"
    }

    var body: some View {
        let heading = Self.title(for: libraryName)
        VStack(spacing: 8) {
            Text(heading)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(colors.text.swiftUIColor)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            ProgressView(value: progress.fraction)
                .progressViewStyle(.linear)
                .tint(colors.accent.swiftUIColor)
            Text(progress.countLabel)
                .font(.system(size: 12))
                .monospacedDigit()
                .foregroundStyle(colors.mutedText.swiftUIColor)
        }
        .frame(maxWidth: 220)
        .padding(16)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(heading)
        .accessibilityValue(progress.countLabel)
    }
}
