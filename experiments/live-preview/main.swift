import AppKit

let sampleURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../demo/Field Notes/Iceland/Aurora.md").standardizedFileURL

let sample = """
# Chasing the aurora

Meet at the *south shore* by **six**. Watch the gap between the peaks.

![Aurora above the ridge](sky.png)

## Tonight’s route

```mermaid
flowchart LR
    A[Reykjavík] --> B[Waterfalls] --> C[South shore] --> D[Glacier lagoon]
```

- [x] Charge the **camera** batteries
- [ ] Pack a tripod and a *spare lens*
- [ ] Check `forecast.md` before leaving

| Lens | Exposure | ISO |
| :--- | :---: | ---: |
| 20 mm | 3 sec | 1600 |
| 35 mm | 5 sec | 2000 |

Click a box to toggle it. Click a table cell, the image or the diagram to edit its Markdown. Move away to see the preview. Switch to **Source** to see the whole file.
"""

@MainActor
final class Playground: NSObject, NSApplicationDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 700),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
    var editor: Editor!

    func show(_ source: String, document: URL) {
        window.title = "Live Preview · \(document.deletingPathExtension().lastPathComponent) · Edits aren’t saved"
        window.contentMinSize = NSSize(width: 460, height: 240)
        window.isReleasedWhenClosed = false
        editor = Editor(window, source: source, preview: true, document: document)
        editor.view.setSelectedRange(NSRange(location: (source as NSString).paragraphRange(for: .init()).length, length: 0))
        let toggle = NSSegmentedControl(labels: ["Live Preview", "Source"], trackingMode: .selectOne,
                                        target: self, action: #selector(changeMode))
        toggle.selectedSegment = 0
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = toggle
        accessory.layoutAttribute = .right
        window.addTitlebarAccessoryViewController(accessory)
        let menu = NSMenu()
        let application = NSMenu()
        menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = application
        application.addItem(withTitle: "Quit Live Preview", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        let edit = NSMenu(title: "Edit")
        menu.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = edit
        for (title, key) in [("Undo", "z"), ("Redo", "Z"), ("Cut", "x"), ("Copy", "c"), ("Paste", "v"), ("Select All", "a")] {
            let action = title == "Select All" ? "selectAll:" : title.lowercased() + ":"
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        NSApp.mainMenu = menu
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        NSApp.run()
    }

    @objc func changeMode(_ sender: NSSegmentedControl) {
        editor.setPreview(sender.selectedSegment == 0)
        window.makeFirstResponder(editor.view)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
let args = Array(CommandLine.arguments.dropFirst())
do {
    if args == ["--captions"] {
        Task { @MainActor in
            await benchmarkTableCaptions()
            exit(0)
        }
        RunLoop.main.run()
    } else if args == ["--check"] || (args.first == "--bench" && args.count == 3) {
        try benchmark(args)
    } else if args.count <= 1 && args.first?.hasPrefix("--") != true {
        let source = try args.first.map { try String(contentsOfFile: $0, encoding: .utf8) } ?? sample
        app.setActivationPolicy(.regular)
        let playground = Playground()
        app.delegate = playground
        playground.show(source, document: args.first.map { URL(fileURLWithPath: $0) } ?? sampleURL)
    } else {
        print("Usage: experiments/live-preview/run [file.md | --check | --captions | --bench [fixture.md ...]]")
        exit(args == ["--help"] ? 0 : 2)
    }
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
