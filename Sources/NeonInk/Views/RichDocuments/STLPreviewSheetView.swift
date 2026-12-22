import AppKit
import NeonInkCore
import NeonInkRendering
import SwiftUI

struct STLPreviewSheetView: View {
    let request: STLPreviewRequest
    let libraryLookup: @MainActor (UUID) -> LibraryRecord?
    let isContextValid: @MainActor () -> Bool
    let themeSnapshot: ResolvedThemeSnapshot
    let onClose: () -> Void

    @State private var controller = STLPreviewController()
    @AppStorage("hasLearnedSTLRotation") private var hasLearnedRotation = false
    private var colors: ThemePaletteColors { themeSnapshot.colors }
    private var metalAppearance: STLMetalAppearance {
        let bg = colors.codeBackground, isDark = themeSnapshot.isDarkSurface
        return .custom(background: SIMD4<Float>(Float(bg.red), Float(bg.green), Float(bg.blue), 1), isDark: isDark)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(request.displayTitle).font(.headline).foregroundStyle(colors.text.swiftUIColor).lineLimit(1)
                    Text(request.subtitle).font(.caption).foregroundStyle(colors.mutedText.swiftUIColor).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                if case .loaded = controller.state {
                    if !controller.isWatchingFile {
                        Button("Reload", systemImage: "arrow.clockwise", action: controller.reload)
                            .labelStyle(.iconOnly)
                            .help("This model won’t update automatically. Reload it to see changes.")
                    }
                    Picker("View Mode", selection: $controller.viewMode) {
                        Text("Preview").tag(STLPreviewController.ViewMode.thumbnail)
                        Text("3D").tag(STLPreviewController.ViewMode.interactive)
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 136).accessibilityLabel("STL preview mode")
                }
                Button(request.sourceDocumentID == nil ? "Done" : "Show in Document", action: onClose)
                    .keyboardShortcut(.cancelAction)
            }.padding(.horizontal, 16).padding(.vertical, 10)
            Divider().overlay(colors.border.swiftUIColor)
            viewport.frame(maxWidth: .infinity, maxHeight: .infinity).padding(14)
            Divider().overlay(colors.border.swiftUIColor)
            footerBar.padding(.horizontal, 16).padding(.vertical, 10)
        }
        .background(colors.windowBackground.swiftUIColor)
        .frame(minWidth: 620, idealWidth: 740, minHeight: 480, idealHeight: 580)
        .task(id: request) { controller.start(request: request, libraryLookup: libraryLookup, appearance: metalAppearance, isContextValid: isContextValid) }
        .onChange(of: request.libraryID.flatMap(libraryLookup)) { old, new in
            if STLPreviewController.scopeChanged(old, new) {
                controller.release()
                onClose()
            }
        }
        .onChange(of: controller.camera) { old, new in
            if old.yaw != new.yaw || old.pitch != new.pitch { hasLearnedRotation = true }
        }
        .onChange(of: metalAppearance) { _, updated in controller.updateAppearance(updated) }
        .onDisappear { controller.release() }
    }

    private var viewport: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(colors.codeBackground.swiftUIColor)
            switch controller.state {
            case .loading: ProgressView("Loading STL model…").foregroundStyle(colors.mutedText.swiftUIColor)
            case .failed(let msg): fallback("exclamationmark.triangle", "Could Not Open STL Model", msg, reload: true)
            case .loaded(let loaded):
                let dims = STLDisplayUnit.formatDimensions(bounds: loaded.mesh.bounds, unit: controller.selectedUnit)
                if controller.viewMode == .interactive {
                    STLMetalView(mesh: loaded.mesh, appearance: metalAppearance, camera: $controller.camera)
                        .help("Drag or use arrow keys to rotate. Scroll or pinch to zoom. Double-click or press 0 to reset.")
                        .overlay(alignment: .bottom) {
                            if !hasLearnedRotation {
                                HStack {
                                    Label("Drag or use arrow keys to rotate · 0 resets", systemImage: "move.3d")
                                    Button("Dismiss", systemImage: "xmark") { hasLearnedRotation = true }
                                        .labelStyle(.iconOnly).buttonStyle(.plain)
                                }.font(.callout).padding(.vertical, 7).padding(.horizontal, 12)
                                    .background(.regularMaterial, in: Capsule()).padding(12)
                            }
                        }
                } else if let img = controller.thumbnailImage {
                    Image(nsImage: img).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                        .accessibilityLabel("STL thumbnail for \(request.displayTitle), \(loaded.mesh.triangleCount) triangles, \(dims)")
                } else if controller.thumbnailState == .rendering {
                    ProgressView("Generating thumbnail…").foregroundStyle(colors.mutedText.swiftUIColor)
                } else {
                    let detail = if case .failed(let reason) = controller.thumbnailState { reason } else { "\(loaded.mesh.triangleCount) triangles · \(dims)" }
                    fallback("cube.transparent", "Preview Thumbnail Unavailable", detail, reload: false)
                }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(colors.border.swiftUIColor, lineWidth: 1))
    }

    private func fallback(_ icon: String, _ title: String, _ detail: String, reload: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 26)).foregroundStyle(colors.mutedText.swiftUIColor).accessibilityHidden(true)
            Text(title).font(.headline).foregroundStyle(colors.text.swiftUIColor)
            Text(detail).font(.callout).foregroundStyle(colors.mutedText.swiftUIColor).multilineTextAlignment(.center).frame(maxWidth: 380)
            if reload { Button("Reload") { controller.reload() } }
        }.padding(18)
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            if case .loaded(let loaded) = controller.state {
                let unit = controller.selectedUnit
                let dims = STLDisplayUnit.formatDimensions(bounds: loaded.mesh.bounds, unit: unit)
                let interactive = controller.viewMode == .interactive
                VStack(alignment: .leading, spacing: 2) {
                    Text(unit.isPhysical ? "Assumed size · \(dims)" : dims)
                        .font(.callout.monospacedDigit()).foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(1).help(dims)
                    Text("\(loaded.mesh.triangleCount.formatted()) triangles · \(loaded.mesh.format.rawValue.uppercased())")
                        .font(.caption).foregroundStyle(colors.mutedText.swiftUIColor)
                }
                Picker("Units", selection: $controller.selectedUnit) {
                    ForEach(STLDisplayUnit.allCases) { Text($0.label).tag($0) }
                }.pickerStyle(.menu).labelsHidden().fixedSize()
                    .help("STL has no physical units. This only labels the measurements.")
                Spacer(minLength: 0)
                VStack(alignment: .trailing, spacing: 3) {
                    HStack(spacing: 6) {
                        Button("Zoom Out", systemImage: "minus.magnifyingglass") { controller.camera.zoom(by: 1 / 1.18) }
                            .labelStyle(.iconOnly).help("Zoom out (−)").disabled(controller.camera.zoom <= STLMetalCamera.minZoom)
                        Button("100%") { controller.camera.zoom = 1 }.help("Fit the model without changing its rotation")
                        Button("Zoom In", systemImage: "plus.magnifyingglass") { controller.camera.zoom(by: 1.18) }
                            .labelStyle(.iconOnly).help("Zoom in (+)").disabled(controller.camera.zoom >= STLMetalCamera.maxZoom)
                        Button("Reset") { controller.camera.reset() }.help("Reset camera (0)")
                    }.disabled(!interactive)
                    Text(interactive ? controller.camera.descriptionForReader : "Preview · Fixed camera")
                        .font(.caption.monospacedDigit()).foregroundStyle(colors.mutedText.swiftUIColor)
                }.fixedSize()
            } else {
                Text("STL model preview").font(.caption).foregroundStyle(colors.mutedText.swiftUIColor)
                Spacer()
            }
        }.controlSize(.small).frame(height: 42)
    }
}
