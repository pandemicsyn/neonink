import AppKit
import SwiftUI
import XCTest

@MainActor
enum TestAccessibility {
    private static let attribute: NSString = "AXEnhancedUserInterface"

    static var isEnabled: Bool {
        get {
            let value = NSApplication.shared.perform(NSSelectorFromString("accessibilityAttributeValue:"), with: attribute)
            return (value?.takeUnretainedValue() as? NSNumber)?.boolValue ?? false
        }
        set {
            NSApplication.shared.perform(
                NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: NSNumber(value: newValue), with: attribute
            )
        }
    }
}

@MainActor
extension XCTestCase {
    func makeKeyEvent(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = [],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: characters,
            isARepeat: false,
            keyCode: keyCode
        ), file: file, line: line)
    }

    /// Hosts content in an ordered, invisible window. The caller closes the window.
    func hiddenWindow(_ content: some View, size: CGSize) -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        let host = NSHostingView(rootView: content)
        host.sizingOptions = []
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return window
    }

    /// Fails the test and closes any modal alert, so an unattended run can’t wait for a click.
    /// Invalidate the timer once nothing can show an alert. It stops itself after `limit`,
    /// so a stuck operation can’t leave it to close another test’s alert.
    func failOnModalAlert(limit: Duration = .seconds(60), file: StaticString = #filePath, line: UInt = #line) -> Timer {
        let deadline = ContinuousClock.now + limit
        // Tasks can’t run while an alert blocks the main actor. A timer in the modal mode still can.
        let timer = Timer(timeInterval: 0.05, repeats: true) { timer in
            guard ContinuousClock.now < deadline else { return timer.invalidate() }
            MainActor.assumeIsolated {
                guard let app = NSApp, let alert = app.modalWindow else { return }
                var views = [alert.contentView].compactMap(\.self), message: [String] = []
                while let view = views.popLast() {
                    if let field = view as? NSTextField { message.append(field.stringValue) }
                    views += view.subviews
                }
                XCTFail("Unexpected alert: \(message.joined(separator: " "))", file: file, line: line)
                app.stopModal(withCode: .abort)
                // The modal loop only notices the stop after another event.
                if let event = NSEvent.otherEvent(
                    with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                    windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0
                ) { app.postEvent(event, atStart: true) }
            }
        }
        // The common modes let it expire even when no alert appears.
        RunLoop.main.add(timer, forMode: .common)
        RunLoop.main.add(timer, forMode: .modalPanel)
        return timer
    }

    func bitmap(of view: NSView) throws -> NSBitmapImageRep {
        let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        return image
    }

    /// Counts pixels that changed inside a rectangle measured in points from the top left.
    func changedPixels(_ before: NSBitmapImageRep, _ after: NSBitmapImageRep, in rect: CGRect) throws -> Int {
        let a = try XCTUnwrap(before.bitmapData), b = try XCTUnwrap(after.bitmapData)
        XCTAssertEqual(before.bytesPerRow, after.bytesPerRow)
        XCTAssertEqual(before.pixelsHigh, after.pixelsHigh)
        XCTAssertEqual(before.bitsPerPixel, after.bitsPerPixel)
        XCTAssertEqual(after.bitsPerSample, 8)
        XCTAssertFalse(after.isPlanar)
        guard before.bytesPerRow == after.bytesPerRow, before.pixelsHigh == after.pixelsHigh,
              before.bitsPerPixel == after.bitsPerPixel, after.bitsPerSample == 8, !after.isPlanar else { return 0 }
        let scale = CGFloat(after.pixelsWide) / after.size.width
        let columns = max(0, Int(rect.minX * scale))..<min(after.pixelsWide, max(0, Int(rect.maxX * scale)))
        let rows = max(0, Int(rect.minY * scale))..<min(after.pixelsHigh, max(0, Int(rect.maxY * scale)))
        var count = 0
        for y in rows {
            for x in columns {
                let start = y * after.bytesPerRow + x * after.bitsPerPixel / 8
                let change = (0..<after.samplesPerPixel).reduce(0) { $0 + abs(Int(a[start + $1]) - Int(b[start + $1])) }
                if change > 15 { count += 1 }
            }
        }
        return count
    }

    func subviews<T: NSView>(of type: T.Type, in root: NSView) -> [T] {
        ([root] + root.subviews.flatMap { subviews(of: NSView.self, in: $0) }).compactMap { $0 as? T }
    }

    /// SwiftUI publishes its accessibility elements only after an assistive app connects.
    /// Announces one for the rest of the test, as VoiceOver would.
    func publishAccessibility() {
        let previous = TestAccessibility.isEnabled
        TestAccessibility.isEnabled = true
        addTeardownBlock { @MainActor in TestAccessibility.isEnabled = previous }
    }

    /// Screen frames of the buttons VoiceOver finds by name. Call `publishAccessibility()` and order the window in first.
    func accessibleButtons(_ label: String, in root: NSView) -> [CGRect] {
        var frames: [CGRect] = []
        visitAccessibility(under: root) { element in
            guard element.role == .button, element.label == label else { return true }
            // A control and its cell can both report the same button.
            if !frames.contains(element.frame) { frames.append(element.frame) }
            return false
        }
        return frames
    }

    /// Everything VoiceOver would read as plain text. SwiftUI draws its text without AppKit views,
    /// so its accessibility elements are the only trace. Call `publishAccessibility()` first.
    func accessibilityStaticText(under root: NSView) -> [String] {
        var texts: [String] = []
        visitAccessibility(under: root) { element in
            if element.role == .staticText, let text = element.text ?? element.label { texts.append(text) }
            return true
        }
        return texts
    }

    /// Walks each element once. Return false to skip its children.
    private func visitAccessibility(under root: NSView, _ visit: (AccessibilityElement) -> Bool) {
        // Hold every element while walking so an identifier can’t be reused.
        var pending = [AccessibilityElement(object: root)], seen: Set<ObjectIdentifier> = []
        var next = 0
        while next < pending.count, next < 2_000 {
            let element = pending[next]
            next += 1
            guard seen.insert(ObjectIdentifier(element.object)).inserted, visit(element) else { continue }
            pending += element.children
        }
    }

    func screenFrame(of view: NSView) throws -> CGRect {
        try XCTUnwrap(view.window).convertToScreen(view.convert(view.bounds, to: nil))
    }

    /// Mounts a host and gives it keyboard focus. The caller closes the window.
    func mountFocused(_ host: NSView, size: CGSize, file: StaticString = #filePath, line: UInt = #line) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(window.makeFirstResponder(host), file: file, line: line)
        return window
    }
}

/// SwiftUI’s elements answer the accessibility getters without adopting `NSAccessibilityProtocol`, so read them by name.
@MainActor
private struct AccessibilityElement {
    let object: NSObject

    private func value(_ getter: String) -> Any? {
        object.responds(to: NSSelectorFromString(getter)) ? object.value(forKey: getter) : nil
    }

    var role: NSAccessibility.Role? {
        value("accessibilityRole").flatMap { $0 as? NSAccessibility.Role ?? ($0 as? String).map(NSAccessibility.Role.init(rawValue:)) }
    }

    var label: String? { value("accessibilityLabel") as? String }

    var text: String? {
        let content = value("accessibilityValue")
        return content as? String ?? (content as? NSAttributedString)?.string
    }

    var frame: CGRect { (value("accessibilityFrame") as? NSValue)?.rectValue ?? .zero }

    var children: [AccessibilityElement] {
        NSAccessibility.unignoredChildren(from: value("accessibilityChildren") as? [Any] ?? [])
            .compactMap { ($0 as? NSObject).map(AccessibilityElement.init) }
    }
}
