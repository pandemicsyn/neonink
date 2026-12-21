// Local paste target for Computer Use when the client returns screenshot bytes
// without a file path. It has no capture, automation or networking privileges.
import AppKit
import ImageIO

func saveFrame(_ message: String, in folder: URL) -> String {
    let parts = message.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
    guard parts.count == 3, parts[0] == "Neon Ink screenshot",
          parts[1].wholeMatch(of: /[a-z][a-z0-9-]{0,62}/) != nil,
          let bytes = Data(base64Encoded: String(parts[2])),
          let source = CGImageSourceCreateWithData(bytes as CFData, nil),
          CGImageSourceGetCount(source) == 1,
          let type = CGImageSourceGetType(source) as String?,
          let ext = ["public.jpeg": "jpg", "public.png": "png"][type],
          let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
          CGImageSourceGetStatus(source) == .statusComplete
    else {
        return "Expected a named JPEG or PNG from Computer Use."
    }
    let name = String(parts[1])
    if ["jpg", "jpeg", "png"].contains(where: {
        FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(name).\($0)").path)
    }) {
        return "Already saved \(name). Use a different name."
    }
    do {
        let file = folder.appendingPathComponent("\(name).\(ext)")
        try bytes.write(to: file, options: .withoutOverwriting)
        return "Saved \(file.lastPathComponent) · \(image.width) × \(image.height) · \(bytes.count) B"
    } catch {
        return "Could not save \(name). \(error.localizedDescription)"
    }
}

final class Receiver: NSTextView {
    override func paste(_ sender: Any?) {
        let folder = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("captures")
        guard let message = NSPasteboard.general.string(forType: .string) else { return }
        string = saveFrame(message, in: folder)
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let menu = NSMenu()
for (title, action, key) in [
    ("Quit", #selector(NSApplication.terminate(_:)), "q"),
    ("Paste", #selector(NSText.paste(_:)), "v"),
] {
    let item = menu.addItem(withTitle: title, action: nil, keyEquivalent: "")
    item.submenu = NSMenu(title: title)
    item.submenu?.addItem(withTitle: title, action: action, keyEquivalent: key)
}
app.mainMenu = menu
let window = NSWindow(
    contentRect: NSRect(x: 30, y: 80, width: 390, height: 110),
    styleMask: [.titled, .closable, .resizable],
    backing: .buffered, defer: false
)
let receiver = Receiver(frame: window.contentView!.bounds)
receiver.font = .systemFont(ofSize: 13)
receiver.textContainerInset = NSSize(width: 10, height: 10)
receiver.isRichText = false
receiver.string = "Paste a named screenshot to save the original in this audit’s captures folder."
window.title = "Neon Ink Audit Receiver"
window.contentView = receiver
window.makeKeyAndOrderFront(nil)
window.makeFirstResponder(receiver)
app.run()
