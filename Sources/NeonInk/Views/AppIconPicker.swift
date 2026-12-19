import AppKit
import SwiftUI

enum AppIcon: String, CaseIterable {
    case neon = "Neon"
    case aurora = "Aurora"
    case ember = "Ember"
    case porcelain = "Porcelain"
    case silver = "Silver"

    static let preferenceKey = "NeonInk.dockIcon"

    static var current: Self {
        UserDefaults.standard.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .neon
    }

    var image: NSImage? {
        // The release packager places the icons beside Info.plist's Finder icon.
        let url = Bundle.main.bundleURL.pathExtension == "app"
            ? Bundle.main.url(forResource: rawValue, withExtension: "icns")
            : Bundle.module.url(forResource: rawValue, withExtension: "icns", subdirectory: "AppIcons")
        return url.flatMap(NSImage.init(contentsOf:))
    }

    @MainActor func apply() {
        NSApp.applicationIconImage = image ?? AppIcon.neon.image
    }
}

struct AppIconPicker: View {
    @AppStorage(AppIcon.preferenceKey) private var selected: AppIcon = .neon

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("App Icon")
                .font(.headline)
            Text("Changes the Dock icon while Neon Ink is running. Finder always shows Neon.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                ForEach(AppIcon.allCases, id: \.self) { icon in
                    let active = selected == icon
                    Button {
                        selected = icon
                        icon.apply()
                    } label: {
                        VStack(spacing: 5) {
                            if let image = icon.image {
                                Image(nsImage: image)
                                    .resizable()
                                    .frame(width: 80, height: 80)
                                    .frame(maxWidth: .infinity)
                                    .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
                                    .overlay {
                                        if active {
                                            RoundedRectangle(cornerRadius: 12)
                                                .strokeBorder(Color.accentColor, lineWidth: 3)
                                        }
                                    }
                            }
                            Text(icon.rawValue)
                                .fontWeight(active ? .semibold : .regular)
                                .foregroundStyle(active ? .primary : .secondary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(icon.rawValue)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
        }
        .padding(14)
        .background(Color.primary.opacity(0.035), in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }
}
