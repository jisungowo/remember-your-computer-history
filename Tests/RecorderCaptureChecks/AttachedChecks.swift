import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

/// The Dock and input methods take input without coming to the front. The
/// hidden host plays both parts. No port or observer is installed.
/// Spec: capture.md 记哪些窗口, 记录项, 不记什么, 排除
@MainActor
func attachedChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    func drain(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    func item(_ role: String, _ title: String, _ parent: Any? = nil, window: NSWindow? = nil) -> NSAccessibilityElement {
        let item = NSAccessibilityElement()
        item.setAccessibilityRole(NSAccessibility.Role(rawValue: role))
        item.setAccessibilityTitle(title)
        item.setAccessibilityParent(parent)
        item.setAccessibilityWindow(window)
        return item
    }

    try withHiddenWindow(app) { fixture in
        let window = fixture.window, list = NSView(frame: fixture.button.frame)
        window.contentView!.addSubview(list)
        defer { list.removeFromSuperview() }
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.list)
        list.setAccessibilityLabel("Words")
        let words = ["你", "你好", ""].map { item("AXButton", $0, list, window: window) }
        list.setAccessibilityChildren(words)
        var found: AXUIElement?
        app.fixtureHit = list
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(getpid()), 0, 0, &found) == .success,
              let reference = found else { throw Failed(label: "missing list") }
        app.fixtureHit = nil
        for mode in ["settles", "closes at once", "apart", "empty", "private", "excluded", "secure field", "secure input",
                     "typing off", "stop"] {
            var secure = false
            window.title = mode == "private" ? "Private Browsing" : mode == "excluded" ? "Restricted" : "Synthetic"
            app.fixtureFocus = fixture.text
            fixture.text.setAccessibilitySubrole(mode == "secure field" ? .secureTextField : nil)
            let sink = Sink()
            let session = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                excludedWindowTitlePatterns: ["^Restricted"], recordKeyboard: true, recordKeyboardText: mode != "typing off"),
                sink: sink, source: .inProcess(bundleIdentifier: bundle) {
                    CapturePermissions(accessibilityTrusted: true, secureInput: secure, inputMonitoring: true)
                })
            try session.start(pollingInterval: nil)
            _ = try session.watchOwnPress()
            let announce = try session.watchOwnCandidates()
            @MainActor func choose(_ chosen: [NSAccessibilityElement]) {
                list.setAccessibilitySelectedChildren(chosen)
                announce(reference)
            }
            choose([words[mode == "empty" ? 2 : 0]])
            if mode == "apart" { drain(0.8) }
            if mode != "empty" { choose([words[1]]) }
            // The candidate window goes away with the last key.
            if mode == "closes at once" { choose([]) }
            if mode == "secure input" { secure = true }
            if mode == "stop" { try session.stop() }
            var focusReads = 0
            app.fixtureFocusRead = { focusReads += 1; return fixture.text }
            // The callback intentionally keeps the original reader alive.
            // Cancelling must prevent even a late verification of focus.
            withExtendedLifetime(announce) { drain(0.9) }
            app.fixtureFocusRead = nil
            if mode == "stop" || mode == "settles" {
                try check("\(mode) governs the delayed focus read as well as the write", (focusReads > 0) == (mode == "settles"))
            }
            let rows = sink.events.filter { $0.kind == "selection.changed" }
            func titles(_ row: Event) -> [String] {
                guard case let .array(items)? = row.body["selection"]?["selectedItems"] else { return [] }
                return items.compactMap { $0["title"]?.text }
            }
            switch mode {
            case "settles", "closes at once":
                try check("\(mode): one row names the input method and its last word, without a review or a tree",
                          rows.count == 1 && titles(rows[0]) == ["你好"] && rows[0].mode == nil &&
                          rows[0].body["app"]?["bundleIdentifier"] == .string("invalid.example.inputmethod.Synthetic") &&
                          rows[0].body["selection"]?["target"]?["role"] == .string("AXList"))
            case "apart":
                try check("words chosen one after another are separate rows", rows.map(titles) == [["你"], ["你好"]])
            default:
                let leaked = try sink.contains("你")
                try check("\(mode) writes no word", rows.isEmpty && !leaked)
            }
            if mode != "stop" { try session.stop() }
        }
        fixture.text.setAccessibilitySubrole(nil)
        window.title = "Synthetic"

        let dock = "com.apple.dock", old = app.fixtureWindow
        app.fixtureWindow = nil
        app.fixtureFocus = nil
        defer { app.fixtureWindow = old; app.fixtureHit = nil; app.fixtureFocus = fixture.text }
        for (mode, title, subrole, kept) in [("an icon", "Sample", "AXApplicationDockItem", true),
                                             ("a minimized window", "Notes", "AXMinimizedWindowDockItem", true),
                                             ("a private window", "Sample (Incognito)", "AXMinimizedWindowDockItem", false),
                                             ("a window under website rules", "Notes", "AXMinimizedWindowDockItem", false)] {
            let sink = Sink(), icon = item("AXDockItem", title)
            icon.setAccessibilitySubrole(NSAccessibility.Subrole(rawValue: subrole))
            app.fixtureHit = icon
            let rules = mode.contains("rules") ? try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["bank.invalid"]) : nil
            let session = CaptureSession(configuration: .init(bundleIdentifiers: [dock], recordContent: true, recordActions: true,
                                                              websitePolicy: rules),
                sink: sink, source: .inProcess(bundleIdentifier: dock, name: "Dock") {
                    CapturePermissions(accessibilityTrusted: true, secureInput: false)
                })
            try session.start(pollingInterval: nil)
            let press = try session.watchOwnPress()
            for (down, up) in [(CGEventType.leftMouseDown, CGEventType.leftMouseUp), (.rightMouseDown, .rightMouseUp)] {
                press(down, try mouseValue(down))
                press(up, try mouseValue(up))
            }
            drain(0.6)
            let rows = sink.events.filter { $0.kind.hasPrefix("mouse.") }
            if kept {
                try check("a click and a right click on \(mode) keep its name", rows.map(\.kind) == ["mouse.click", "mouse.context_menu"] &&
                          rows.allSatisfy { $0.body["mouse"]?["target"]?["title"] == .string(title) &&
                              $0.body["mouse"]?["target"]?["subrole"] == .string(subrole) &&
                              $0.body["app"]?["bundleIdentifier"] == .string(dock) })
            } else {
                let leaked = try sink.contains(title)
                try check("\(mode) is never named", rows.isEmpty && !leaked)
            }
            try session.stop()
        }
    }
}
