import AppKit
import NeonInkCore

@MainActor
final class MoveDestination: NSObject, NSOpenSavePanelDelegate {
    let library: LibraryRecord
    let source: DocumentID
    private let label: String
    private let caseSensitive: Bool

    init(library: LibraryRecord, source: DocumentID, label: String? = nil) {
        self.library = library
        self.label = label ?? library.displayName
        self.source = source
        caseSensitive = (try? library.rootURL.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?.volumeSupportsCaseSensitiveNames ?? true
    }

    struct Restriction: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    private func samePath(_ a: String, _ b: String) -> Bool {
        caseSensitive ? a == b : a.lowercased() == b.lowercased()
    }

    func directory(_ url: URL, committing: Bool = true) throws -> String {
        let parts = url.standardizedFileURL.pathComponents
        let root = library.rootURL.standardizedFileURL.pathComponents
        guard url.isFileURL, parts.starts(with: root) else {
            throw Restriction(reason: "Choose a folder inside \(label).")
        }
        let path = parts.dropFirst(root.count).joined(separator: "/")
        if !path.isEmpty {
            if LibraryItemPlan.excludedFolder(path, in: library, caseSensitive: caseSensitive) {
                throw Restriction(reason: "“\(path)” is excluded from \(label).")
            }
            if samePath(path, source.relativePath) || LibraryItemPlan.isDescendant(path, of: source.relativePath, caseSensitive: caseSensitive) {
                throw Restriction(reason: "“\(source.fileName)” can’t move inside itself.")
            }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .isHiddenKey])
            guard values.isDirectory == true, values.isSymbolicLink != true, values.isPackage != true, values.isHidden != true else {
                throw Restriction(reason: "Choose a regular folder that isn’t hidden, a package, or a symbolic link.")
            }
        }
        if committing, samePath(path, source.directoryPath) {
            throw Restriction(reason: "“\(source.fileName)” is already here. Choose another folder.")
        }
        return path
    }

    func panel(_: Any, shouldEnable url: URL) -> Bool {
        (try? directory(url, committing: false)) != nil
    }

    func panel(_: Any, validate url: URL) throws {
        _ = try directory(url)
    }

    func panelSelectionDidChange(_ sender: Any?) {
        guard let panel = sender as? NSOpenPanel else { return }
        update(panel)
    }

    func panel(_ sender: Any, didChangeToDirectoryURL _: URL?) {
        guard let panel = sender as? NSOpenPanel else { return }
        update(panel)
    }

    func update(_ panel: NSOpenPanel) {
        let visible = library.exclusions.filter { !$0.hasPrefix(".") }
        let defaults = Set(LibraryRecord.defaultExclusions)
        let names = visible.filter { !defaults.contains($0) } + visible.filter { defaults.contains($0) }
        var detail = names.isEmpty ? "" : "Excluded folders include \(names.joined(separator: ", "))."
        if let url = panel.url ?? panel.directoryURL {
            do { _ = try directory(url) } catch { detail = error.localizedDescription + " " + detail }
        }
        panel.message = "Move \(source.fileName) to…\nFrom \(label) / \(source.relativePath)\n\(detail)"
    }
}
