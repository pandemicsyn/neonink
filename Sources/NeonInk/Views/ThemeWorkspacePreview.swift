import NeonInkCore
import NeonInkRendering
import SwiftUI

enum ThemeColorSection: String, CaseIterable {
    case reader = "Reader"
    case navigation = "Navigation"
    case code = "Code"
    case selection = "Selection"

    var roles: [ThemeColorRole] {
        switch self {
        case .reader: [.readerBackground, .text, .mutedText, .link, .tableHeaderBackground, .tableBorder, .blockquoteBar, .blockquoteText]
        case .navigation: [.windowBackground, .sidebarBackground, .listBackground, .border]
        case .code: [.codeBackground, .codeText, .inlineCodeBackground, .inlineCodeText]
        case .selection: [.selection, .accent]
        }
    }

    static func parseValue(_ value: String) -> HexColor? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let hex = trimmed.hasPrefix("#") ? trimmed : "#" + trimmed
        guard hex.count == 7 || hex.count == 9 else { return nil }
        return HexColor(hex)
    }
}

struct ThemeWorkspacePreview: View {
    let colors: ThemePaletteColors
    let extended: Bool
    let role: ThemeColorRole?

    private enum Surface {
        case window, sidebar, list, selected, completed, reader, code
    }

    private var activeSurface: Surface? {
        switch role {
        case nil: nil
        case .windowBackground, .border: .window
        case .sidebarBackground: .sidebar
        case .listBackground: .list
        case .selection: .selected
        case .accent: .completed
        case .codeBackground, .codeText, .inlineCodeBackground, .inlineCodeText, .syntaxKeyword,
             .syntaxString, .syntaxType, .syntaxCall, .syntaxNumber, .syntaxComment, .syntaxProperty, .syntaxPreprocessing: .code
        default: .reader
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Libraries").font(.caption).foregroundStyle(colors.mutedText.swiftUIColor)
                Text("Field Notes").fontWeight(.semibold)
                Text("Studio")
                Text("Journal")
                Spacer(minLength: 0)
            }
            .padding(10).frame(width: 104, alignment: .leading)
            .background(colors.sidebarBackground.swiftUIColor)
            .overlay { outline(.sidebar) }
            rule
            VStack(alignment: .leading, spacing: 6) {
                Text("Documents").font(.caption).foregroundStyle(colors.mutedText.swiftUIColor)
                    .padding(.leading, 6)
                Text("Aurora").fontWeight(.semibold)
                    .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                    .background(colors.selection.swiftUIColor, in: .rect(cornerRadius: 5))
                    .overlay { outline(.selected) }
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle").foregroundStyle(colors.accent.swiftUIColor)
                    Text("Lagoon")
                }
                .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                .overlay { outline(.completed) }
                Text("Shoot-Plan").padding(6)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 10).frame(width: 116)
            .background(colors.listBackground.swiftUIColor)
            .overlay { outline(.list) }
            rule
            VStack(alignment: .leading, spacing: 10) {
                Text("Blue hour").font(.title3.bold())
                    .foregroundStyle((extended ? colors.heading1 : colors.text).swiftUIColor)
                Text("A ribbon of light curved over the ridge.")
                Text("Open Lagoon").underline().foregroundStyle(colors.readerLink(useExtendedPalette: extended).swiftUIColor)
                Text("20 mm · f/1.8 · 3 sec")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle((isInline ? colors.inlineCodeText : colors.codeText).swiftUIColor)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background((isInline ? colors.inlineCodeBackground : colors.codeBackground).swiftUIColor, in: .rect(cornerRadius: 5))
                    .overlay { outline(.code) }
                Spacer(minLength: 0)
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(colors.readerBackground.swiftUIColor)
            .overlay { outline(.reader) }
        }
        .foregroundStyle(colors.text.swiftUIColor)
        .frame(height: 174)
        .padding(7)
        .background(colors.windowBackground.swiftUIColor, in: .rect(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(colors.border.swiftUIColor))
        .overlay { outline(.window) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Workspace preview")
        .accessibilityValue(role.map { "Highlighting \($0.displayName)" } ?? "")
    }

    private var isInline: Bool { role == .inlineCodeText || role == .inlineCodeBackground }

    private var rule: some View {
        Rectangle().fill(colors.border.swiftUIColor).frame(width: 1)
    }

    @ViewBuilder
    private func outline(_ surface: Surface) -> some View {
        if activeSurface == surface {
            RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor, lineWidth: 2)
        }
    }
}
