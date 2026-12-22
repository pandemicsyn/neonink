import AppKit
import NeonInkCore
import SwiftUI

enum AppIcon: String, CaseIterable {
    case paper = "Paper"
    case parchment = "Parchment"
    case seaGlass = "SeaGlass"
    case daybreak = "Daybreak"
    case porcelain = "Porcelain"
    case midnight = "Midnight"
    case ember = "Ember"
    case deepWater = "DeepWater"
    case neon = "Neon"
    case aurora = "Aurora"
    case silver = "Silver"

    var displayName: String {
        switch self {
        case .seaGlass: "Sea Glass"
        case .deepWater: "Deep Water"
        default: rawValue
        }
    }

    static func matching(_ theme: ThemeDefinition) -> Self? {
        allCases.first { $0.displayName.lowercased().replacingOccurrences(of: " ", with: "-") == theme.basePaletteID }
    }

    static let preferenceKey = "NeonInk.dockIcon"

    static var current: Self {
        UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .neon
    }

    /// Keep the picker from decoding every ICNS again after each selection.
    @MainActor private static var images: [Self: NSImage] = [:]

    @MainActor var image: NSImage? {
        if let cached = Self.images[self] { return cached }

        // The release packager places the icons beside Info.plist's Finder icon.
        let url = Bundle.main.bundleURL.pathExtension == "app"
            ? Bundle.main.url(forResource: rawValue, withExtension: "icns")
            : Bundle.module.url(forResource: rawValue, withExtension: "icns", subdirectory: "AppIcons")
        let image = url.flatMap(NSImage.init(contentsOf:))
        Self.images[self] = image
        return image
    }

    @MainActor func apply() {
        guard let image else { return }
        NSApp.applicationIconImage = image
        NSApp.dockTile.display()
    }
}

struct AppIconPicker: View {
    @AppStorage(AppIcon.preferenceKey) private var selected: AppIcon = .neon

    let theme: ThemeDefinition

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("App Icon").font(.headline).accessibilityAddTraits(.isHeader)
                Text(selected.displayName).foregroundStyle(.secondary)
                Spacer()
                if let match = AppIcon.matching(theme) {
                    Button("Use Current Theme’s Icon") { choose(match) }
                        .controlSize(.small)
                        .disabled(selected == match)
                        .help("Use the \(match.displayName) icon once. Changing themes keeps your icon.")
                }
            }
            HStack(spacing: 4) {
                ForEach(AppIcon.allCases, id: \.self) { icon in
                    let active = selected == icon
                    Button {
                        choose(icon)
                    } label: {
                        Group {
                            if let image = icon.image {
                                Image(nsImage: image).resizable().scaledToFit()
                            } else {
                                Image(systemName: "app.dashed")
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .padding(2)
                        .background(active ? Color.accentColor.opacity(0.12) : .clear, in: .rect(cornerRadius: 11))
                        .overlay {
                            if active {
                                RoundedRectangle(cornerRadius: 11).strokeBorder(Color.accentColor, lineWidth: 2)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(icon.displayName)
                    .accessibilityLabel(icon.displayName)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            Text("The Dock shows your choice while Neon Ink is running. Finder always shows Neon.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func choose(_ icon: AppIcon) {
        selected = icon
        icon.apply()
    }
}
