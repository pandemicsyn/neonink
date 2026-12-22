import NeonInkCore
import SwiftUI

private struct FolderFrames: PreferenceKey {
    static let defaultValue: [DocumentID: CGRect] = [:]
    static func reduce(value: inout [DocumentID: CGRect], nextValue: () -> [DocumentID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

extension View {
    func folderFrame(_ id: DocumentID) -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: FolderFrames.self, value: [id: geometry.frame(in: .named("libraryTree"))])
            }
        }
    }
}

/// Keep folder drags local to the tree. SwiftUI can start an item-provider drag
/// on a sidebar button without delivering the drop to another button in that pane.
struct SidebarFolderDrag: ViewModifier {
    let store: AppStore
    @State private var frames: [DocumentID: CGRect] = [:]
    @State private var size = CGSize.zero
    private struct Drag {
        let source: DocumentID?
        var location: CGPoint
    }

    // GestureState resets before onEnded on macOS. Retain the source through
    // release, and clear it on cancellation as well as successful drops.
    @State private var drag: Drag?
    @GestureState private var dragging = false

    func body(content: Content) -> some View {
        content.coordinateSpace(name: "libraryTree")
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
            .onPreferenceChange(FolderFrames.self) { frames = $0 }
            .simultaneousGesture(DragGesture(minimumDistance: 5, coordinateSpace: .named("libraryTree"))
                .updating($dragging) { _, active, _ in active = true }
                .onChanged { value in
                    if drag == nil {
                        let source = frames.first { $0.value.contains(value.startLocation) }?.key
                        drag = Drag(source: source, location: value.location)
                    }
                    drag?.location = value.location
                }
                .onEnded { value in
                    defer { drag = nil }
                    guard let source = drag?.source, let target = Self.destination(for: source, at: value.location, frames: frames, size: size) else { return }
                    store.organize(source, action: .move, directory: target.relativePath)
                })
            .onChange(of: dragging) { _, active in if !active { drag = nil } }
            .overlay(alignment: .topLeading) {
                if let drag, let source = drag.source,
                   let target = Self.destination(for: source, at: drag.location, frames: frames, size: size), let frame = frames[target] {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .frame(width: frame.width, height: frame.height)
                        .offset(x: frame.minX, y: frame.minY)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }

    static func destination(for source: DocumentID, at point: CGPoint, frames: [DocumentID: CGRect], size: CGSize) -> DocumentID? {
        guard CGRect(origin: .zero, size: size).contains(point), frames[source] != nil,
              let target = frames.first(where: { $0.value.contains(point) })?.key,
              source.libraryID == target.libraryID, !source.relativePath.isEmpty,
              source != target, source.directoryPath != target.relativePath,
              !LibraryItemPlan.isDescendant(target.relativePath, of: source.relativePath, caseSensitive: true) else { return nil }
        return target
    }
}
