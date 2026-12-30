import NeonInkCore
import NeonInkRendering
import SwiftUI

extension AppearanceStore {
    var appliedThemeDescription: String {
        if let livePreviewOverride { return "Previewing \(livePreviewOverride.theme.name)" }
        let name = usualThemeSnapshot.theme.name
        return appearance.mode == .system ? "Using \(name) · follows system" : "Using \(name)"
    }
}

struct ReadingSettingsView: View {
    let store: AppearanceStore
    let chooseThemes: () -> Void

    private var typography: ReadingTypographySettings { store.appearance.typography }

    private func binding<Value>(_ key: WritableKeyPath<ReadingTypographySettings, Value>) -> Binding<Value> {
        Binding(get: { typography[keyPath: key] }, set: { value in
            store.updateTypography { $0[keyPath: key] = value }
        })
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    Text("Reading").font(.title2.bold())
                    Spacer()
                    Button("Reset Text Settings") {
                        store.updateTypography { $0 = .default }
                    }.buttonStyle(.link).disabled(typography == .default)
                        .help("Reset the typeface, text size, line spacing and column width, including your custom width.")
                }

                sample

                Grid(horizontalSpacing: 24, verticalSpacing: 16) {
                    GridRow {
                        Text("Typeface").gridColumnAlignment(.leading)
                        Picker("Typeface", selection: binding(\.typeface)) {
                            ForEach(ReadingTypeface.allCases) { type in
                                Text(type.displayName).tag(type)
                            }
                        }.labelsHidden().frame(maxWidth: 260)
                            .gridCellColumns(2).gridCellAnchor(.trailing)
                    }
                    slider("Text size", key: \.fontSize, range: ReadingTypographySettings.fontSizeRange, step: 1,
                           value: "\(Int(typography.fontSize.rounded())) pt")
                    slider("Line spacing", key: \.lineSpacingMultiple, range: ReadingTypographySettings.lineSpacingRange, step: 0.05,
                           value: typography.lineSpacingMultiple.formatted(.number.precision(.fractionLength(1...2))) + "×")
                    GridRow {
                        Text("Column width")
                        Picker("Column width", selection: binding(\.measure)) {
                            Text("Comfortable").tag(ReadingMeasure.comfortable)
                            Text("Custom").tag(ReadingMeasure.custom)
                        }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 260)
                            .gridCellColumns(2).gridCellAnchor(.trailing)
                    }
                    if typography.measure == .custom {
                        slider("Custom width", key: \.columnWidth, range: ReadingTypographySettings.columnWidthRange, step: 20,
                               value: "\(Int(typography.columnWidth.rounded())) pt")
                    }
                }
                if typography.measure == .comfortable {
                    Text("About 70 characters per line. Images, code and wide tables can use more space.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }

                Divider()
                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(store.appliedThemeDescription).font(.headline)
                        Text("Light — \(store.appearance.resolvedTheme(for: .light).name)  /  Dark — \(store.appearance.resolvedTheme(for: .dark).name)")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Choose Themes…", systemImage: "paintpalette", action: chooseThemes)
                }
            }.padding(24)
        }
    }

    private var sample: some View {
        let colors = store.usualThemeSnapshot.colors
        let size = typography.fontSize
        return VStack(alignment: .leading, spacing: 6) {
            Text("Blue hour")
                .font(Font(typography.typeface.nsFont(size: size * 1.24, weight: .semibold)))
            Text("By midnight, a ribbon of green light curved over the ridge. We switched off our headlamps.")
                .font(Font(typography.typeface.nsFont(size: size)))
                .lineSpacing(max(0, (typography.lineSpacingMultiple - 1.2) * size))
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: typography.proseWidth, alignment: .leading)
        }
        .foregroundStyle(colors.text.swiftUIColor)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(colors.readerBackground.swiftUIColor, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(colors.border.swiftUIColor))
    }

    private func slider(_ label: String, key: WritableKeyPath<ReadingTypographySettings, Double>,
                        range: ClosedRange<Double>, step: Double, value: String) -> some View {
        GridRow {
            Text(label)
            Slider(value: binding(key), in: range, step: step) { Text(label) }
                .labelsHidden().accessibilityValue(value)
            Text(value).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 60, alignment: .trailing).accessibilityHidden(true)
        }
    }
}
