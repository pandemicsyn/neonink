import AppKit
import NeonInkCore
import SwiftUI

/// Files the editor copied into a library, from the completed write.
struct AttachmentReceipt: Identifiable, Equatable {
    let id = UUID()
    let context: WikiLibrary
    /// Library paths with their final names and folder spelling.
    let copies: [String]
    /// Items in the same batch that needed no copy.
    var reused = 0
    /// False when the note changed before the links could be added.
    var linked = true

    var folder: String { (copies.first.map { $0 as NSString })?.deletingLastPathComponent ?? "" }

    var title: String {
        guard copies.count == 1, let copy = copies.first else { return "Copied \(copies.count) files into “\(folder)”" }
        return "Copied “\((copy as NSString).lastPathComponent)” into “\(folder)”"
    }

    var detail: String {
        let oneLink = copies.count + reused == 1
        guard linked else {
            let retained = copies.count == 1 ? "The file is" : "The files are"
            return "The note changed before we could add the \(oneLink ? "link" : "links"). \(retained) still in the folder."
        }
        let undo = oneLink ? "Undo removes the link and keeps the file." : "Undo removes the links and keeps the files."
        guard reused > 0 else { return undo }
        return undo + (reused == 1 ? " 1 file was already in this library." : " \(reused) files were already in this library.")
    }

    var recallLabel: String { copies.count == 1 ? "Copied File" : "Copied Files" }
}

/// Keeps the latest copy available after its message closes. Owned by the
/// editor or draft, so it survives a visit to Read without touching the library.
@MainActor @Observable
final class AttachmentReceipts {
    private(set) var latest: AttachmentReceipt?
    private(set) var isExpanded = false
    @ObservationIgnored private var closesItself = true
    @ObservationIgnored private var pointerInside = false
    @ObservationIgnored private(set) var dismissal: Task<Void, Never>?
    private let delay: Duration

    init(delay: Duration = .seconds(12)) { self.delay = delay }

    isolated deinit { dismissal?.cancel() }

    func record(_ receipt: AttachmentReceipt, voiceOverEnabled: Bool = NSWorkspace.shared.isVoiceOverEnabled) {
        guard !receipt.copies.isEmpty else { return }
        latest = receipt
        isExpanded = true
        // Leave it open for VoiceOver. Moving to a control that disappears is disorienting.
        closesItself = !voiceOverEnabled
        scheduleDismissal()
    }

    func receipt(for source: DocumentID?) -> AttachmentReceipt? {
        latest?.context.source == source ? latest : nil
    }

    /// Someone who asks for the message decides when to close it.
    func toggle() {
        closesItself = false
        dismissal?.cancel()
        isExpanded.toggle()
    }

    /// Give someone reaching for a button all the time they need.
    func pointer(inside: Bool) {
        pointerInside = inside
        scheduleDismissal()
    }

    private func scheduleDismissal() {
        dismissal?.cancel()
        dismissal = nil
        guard isExpanded, closesItself, !pointerInside else { return }
        dismissal = Task { [weak self, delay] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled else { return }
            self?.isExpanded = false
        }
    }
}

extension AppStore {
    /// Check the current library and each file again before opening Finder.
    /// Someone may have moved the copy or changed the library since.
    func showInFinder(_ receipt: AttachmentReceipt,
                      using finder: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }) async {
        let context = receipt.context
        func current() -> Bool {
            guard let live = library(for: context.library.id), !offlineLibraryIDs.contains(live.id) else { return false }
            return WikiLibrary(library: live, source: context.source) == context
        }
        let copies = receipt.copies
        let drive = ICloudDrive.current
        let files = current() ? await Task.detached(priority: .userInitiated) {
            ICloudDrive.$current.withValue(drive) { copies.compactMap { context.file($0)?.url } }
        }.value : []
        guard current() else {
            showBanner("This library changed or is offline. Open it again to find the copied \(copies.count == 1 ? "file" : "files").", kind: .warning)
            return
        }
        if files.count < copies.count {
            let missing = copies.count == 1 ? "“\((copies[0] as NSString).lastPathComponent)”" : "\(copies.count - files.count) of \(copies.count) files"
            showBanner("We can’t find \(missing) in “\(receipt.folder)” on this Mac. Check whether anything was moved, renamed or deleted.", kind: .warning)
        }
        if !files.isEmpty { finder(files) }
    }
}

struct AttachmentReceiptCard: View {
    let receipt: AttachmentReceipt
    let receipts: AttachmentReceipts
    let colors: ThemePaletteColors
    let reveal: () -> Void

    var body: some View {
        AdaptiveRecoveryBannerLayout(horizontalPadding: EditorPaneLayout.bannerHorizontalPadding) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "folder")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(colors.accent.swiftUIColor)
                    .accessibilityHidden(true)
                // Avoid a fixed height. The split view measures this at zero width.
                VStack(alignment: .leading, spacing: 2) {
                    Text(receipt.title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(colors.text.swiftUIColor)
                        .lineLimit(2).truncationMode(.middle)
                        .help(receipt.copies.prefix(10).joined(separator: "\n"))
                    Text(receipt.detail)
                        .font(.system(size: 11.5))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .lineLimit(3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                // System buttons follow the Mac's appearance, which can differ from the theme.
                Button(action: reveal) {
                    Text("Show in Finder")
                        .font(.system(size: 11.5, weight: .medium))
                        .frame(height: 24)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(EditorChromeButtonStyle.neutral(colors: colors))
                .fixedSize()
                .accessibilityIdentifier("editor.attachments.showInFinder")
                Button { receipts.toggle() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(colors.mutedText.swiftUIColor)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Close. Choose \(receipt.recallLabel) below to see this again.")
                .accessibilityLabel("Close copied file message")
                .accessibilityIdentifier("editor.attachments.close")
            }
        }
        .padding(.horizontal, EditorPaneLayout.bannerHorizontalPadding)
        .padding(.vertical, 8)
        .background(colors.windowBackground.swiftUIColor)
        .onHover { receipts.pointer(inside: $0) }
        .onDisappear { receipts.pointer(inside: false) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(receipt.recallLabel)
        .accessibilityIdentifier("editor.attachments.receipt")
    }
}

struct AttachmentReceiptButton: View {
    let receipt: AttachmentReceipt
    let receipts: AttachmentReceipts
    let colors: ThemePaletteColors
    var showsTitle = true

    var body: some View {
        Button { receipts.toggle() } label: {
            HStack(spacing: 4) {
                Image(systemName: "folder")
                if showsTitle { Text(receipt.recallLabel).lineLimit(1) }
            }
            .font(.system(size: 11))
            .foregroundStyle(colors.mutedText.swiftUIColor)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help(receipts.isExpanded ? "Hide details" : receipt.title)
        .accessibilityLabel(receipt.recallLabel)
        .accessibilityValue(receipts.isExpanded ? "Details shown" : receipt.title)
        .accessibilityIdentifier("editor.attachments.recall")
    }
}
