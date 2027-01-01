import AppKit
import Combine
import RecorderCapture
import SwiftUI

/// A window that is looked at while its data changes. Nothing is brought to
/// the front, and nobody types or clicks: the lists are scrolled from inside.
/// Helper
@MainActor
final class Reading {
    let day: Day, live: Live, shell: Shell, window: NSWindow
    var store: DesktopStore { shell.store }
    var problems = [String]()
    /// The least height the page had while it was watched.
    private(set) var lowest = CGFloat.infinity

    /// Helper
    init(_ parent: URL, recording: Bool = false, _ fill: (Day) throws -> Void) throws {
        day = Day(parent)
        try FileManager.default.createDirectory(at: day.live, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fill(day)
        live = day.app
        live.agents = { nil }
        live.launch = ({ false }, { _ in false })
        live.keeper = { .works }
        let allowed = CapturePermissions(accessibilityTrusted: recording, secureInput: false, inputMonitoring: recording)
        live.access.read = { _ in allowed }
        live.access.source = .inProcess(bundleIdentifier: "example.none", permissionProvider: { allowed })
        live.selectDaily()
        // Never the clipboard: there is only the one of the user.
        (live.computer, live.clipboardEnabled, live.everyApp, live.selectedApps) = (recording, false, false, ["example.none"])
        live.start()
        DesktopOptions.defaults(for: live.root).set("chinese", forKey: "ui.language")
        let summaries = Summaries(live: live.root, memory: parent.appendingPathComponent("Mac History/Data.noindex/Memory"),
                                  choice: (saved: { false }, save: { _ in }))
        live.summaries = summaries
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 600), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.ignoresMouseEvents = true
        shell = Shell(window, live: live, summaries: summaries)
    }
    /// Helper
    func close() {
        shell.close()
        window.close()
        live.finish()
        for key in DesktopOptions.keys.values { store.defaults.removeObject(forKey: key) }
    }
    /// Helper
    func expect(_ ok: Bool, _ about: String) {
        print((ok ? "PASS " : "FAIL ") + about)
        if !ok { problems.append(about) }
    }
    private var scroller: NSScrollView? { store.scroller }
    var height: CGFloat { scroller?.documentView?.frame.height ?? 0 }
    var y: CGFloat {
        get { scroller?.contentView.bounds.minY ?? -1 }
        set {
            guard let scroller else { return }
            scroller.contentView.scroll(to: NSPoint(x: 0, y: newValue))
            scroller.reflectScrolledClipView(scroller.contentView)
        }
    }
    func canScroll(to offset: CGFloat) -> Bool {
        guard let scroller else { return false }
        return height >= scroller.contentSize.height + offset
    }
    /// How far below the upper edge a row is.
    func depth(_ id: String?) -> CGFloat? { id.flatMap { store.rowFrames[$0] }.map { $0.minY - y } }
    /// The first row that is wholly in view.
    var top: String? { store.rowFrames.filter { $0.value.minY >= y && $0.value.minY < y + 300 }.min { $0.value.minY < $1.value.minY }?.key }
    /// Lets the window work, and watches it.
    func pass(_ seconds: Double = 1.4) async throws {
        lowest = .infinity
        for _ in 0..<Int(seconds / 0.02) {
            try await Task.sleep(nanoseconds: 20_000_000)
            window.contentView?.layoutSubtreeIfNeeded()
            lowest = min(lowest, height)
        }
    }
    /// A missed intermediate state must fail the check even if a later
    /// action succeeds. Let the caller finish its observation and cleanup.
    func until(_ ready: () -> Bool, file: String = #fileID, line: Int = #line) async throws {
        for _ in 0..<100 {
            if ready() { return }
            try await pass(0.02)
        }
        if !ready() { expect(false, "refresh: timed out at \(file):\(line)") }
    }

    /// Wait for setup or a completed read to survive two more layouts.
    /// Tests that watch for a brief collapse keep the full observation window.
    func ready(line: Int = #line, _ available: () -> Bool) async throws {
        var previous: (CGFloat, CGFloat)?
        var stable = 0
        for _ in 0..<100 {
            try await pass(0.02)
            let size = (height, y)
            if size.0 > 0 && size.1 >= 0 && available() {
                if let previous, size == previous {
                    stable += 1
                    if stable == 2 { return }
                } else { stable = 0 }
                previous = size
            } else {
                previous = nil
                stable = 0
            }
        }
        expect(false, "refresh: setup or read did not settle at line \(line)")
        throw PrivateFile.invalid
    }
    /// The colours of the bar at the bottom, as they are drawn.
    func bar() async throws -> (orange: Bool, green: Bool) {
        try await pass(0.5)
        guard let view = window.contentView, let image = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { throw PrivateFile.invalid }
        view.cacheDisplay(in: view.bounds, to: image)
        let scale = CGFloat(image.pixelsHigh) / view.bounds.height
        var found = (orange: false, green: false)
        // The dot and what may stand after it.
        for x in 0 ..< Int(180 * scale) {
            for y in image.pixelsHigh - Int(34 * scale) ..< image.pixelsHigh {
                guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.9 else { continue }
                let (red, green, blue) = (color.redComponent, color.greenComponent, color.blueComponent)
                if red > 0.8, green > 0.35, green < 0.75, blue < 0.35 { found.orange = true }
                if green > 0.6, red < 0.5, blue < 0.6 { found.green = true }
            }
        }
        return found
    }
    /// The user comes back to this app from another one.
    func comeBack() async throws {
        // Told inside this process alone. The system and other apps get nothing.
        NotificationQueue.default.enqueue(Notification(name: NSApplication.didBecomeActiveNotification, object: NSApp), postingStyle: .now)
        try await pass()
    }
    /// What an AI asks for, and the user agrees to.
    func ask(_ method: String, _ sent: [String: Any]) async throws -> String {
        var last = ""
        for more in [[:], ["confirmed": true]] as [[String: Any]] {
            let reply = live.answer(method, try JSONSerialization.data(withJSONObject: sent.merging(more) { own, _ in own }))
            switch await Task.detached(operation: { reply.whole }).value {
            case .ok(let data): return String(decoding: data, as: UTF8.self)
            case .failed(let text): last = text
            case .inspect, .later: throw PrivateFile.invalid
            }
        }
        return "refused: " + last
    }
}

/// Inspect only this test process's own hidden windows. SwiftUI exposes
/// the attributes without always declaring the accessibility protocol.
/// Helper
@MainActor
private func walk(_ view: NSView, until visit: (NSObject, (String) -> Any?) -> Bool) -> Bool {
    var queue: [Any] = [view], seen = 0
    while let next = queue.popLast(), seen < 5000 {
        seen += 1
        guard let item = next as? NSObject else { continue }
        func ask(_ name: String) -> Any? { item.responds(to: Selector(name)) ? item.perform(Selector(name))?.takeUnretainedValue() : nil }
        if visit(item, ask) { return true }
        queue += ask("accessibilityChildren") as? [Any] ?? []
    }
    return false
}

/// AppKit's typed accessibility API has no setter for this test-host
/// attribute. It affects only our own hidden application.
/// Helper
@MainActor
func fixtureAccessibility(_ enabled: Bool) {
    NSApp.accessibilitySetValue(enabled, forAttribute: NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface"))
}

/// Helper
@MainActor
func words(_ view: NSView) -> String {
    var found = [String]()
    _ = walk(view) { _, ask in
        found += ["accessibilityLabel", "accessibilityValue"].compactMap { ask($0) as? String }
        return false
    }
    return found.joined(separator: "\n")
}

/// Helper
@MainActor
func checkbox(_ view: NSView, _ label: String) -> (enabled: Bool, checked: Bool)? {
    var result: (Bool, Bool)?
    _ = walk(view) { item, ask in
        guard ask("accessibilityLabel") as? String == label,
              ask("accessibilityRole") as? String == "AXCheckBox",
              item.responds(to: #selector(NSAccessibilityProtocol.isAccessibilityEnabled)),
              let enabled = item.value(forKey: "accessibilityEnabled") as? Bool,
              let value = ask("accessibilityValue") as? NSNumber else { return false }
        result = (enabled, value.boolValue)
        return true
    }
    return result
}

/// Helper
@MainActor
func press(_ view: NSView, _ label: String) -> Bool {
    let action = #selector(NSAccessibilityButton.accessibilityPerformPress)
    return walk(view) { item, ask in
        guard ask("accessibilityLabel") as? String == label,
              let role = ask("accessibilityRole") as? String, role == "AXButton" || role == "AXLink" || role == "AXCheckBox",
              item.responds(to: action) else { return false }
        if item.responds(to: #selector(NSAccessibilityProtocol.isAccessibilityEnabled)),
           item.value(forKey: "accessibilityEnabled") as? Bool == false { return false }
        _ = item.perform(action)
        return true
    }
}
