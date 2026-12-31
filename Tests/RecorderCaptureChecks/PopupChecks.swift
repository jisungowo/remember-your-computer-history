import AppKit
import ApplicationServices
import Carbon.HIToolbox
import RecorderCapture

/// Hidden AX menu nodes and a real focus notice. No popup or input dispatch.
/// Spec: capture.md 记录项
/// Mechanism: waiting for a menu that closes.
@MainActor
func popupChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, other = Fixture()
        let field = NSTextField(string: "Original")
        window.contentView?.addSubview(field)
        let popup = NSView(frame: NSRect(x: 12, y: 25, width: 100, height: 50))
        popup.setAccessibilityElement(true)
        popup.setAccessibilityRole(.menu)
        let item = NSAccessibilityElement()
        item.setAccessibilityElement(true)
        item.setAccessibilityRole(.menuItem)
        item.setAccessibilityTitle("Test menu item")
        item.setAccessibilityParent(popup)
        item.setAccessibilityWindow(window)
        popup.setAccessibilityChildren([item])
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                          excludedWindowTitlePatterns: ["excluded"], recordKeyboard: true)
        let grant = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
        func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.09)) }
        app.setAccessibilityWindows([window, other.window])
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil }
        var replays = [String: [[String: Any]]]()
        for scenario in ["menu", "item", "closing", "still open", "pause while closing",
                         "other control", "changed focus", "other window", "private", "excluded",
                         "secure", "paused", "tab", "no menu", "editor"] {
            let positive = ["menu", "item", "closing"].contains(scenario)
            let secure = NSSecureTextField(frame: .zero)
            defer {
                secure.removeFromSuperview()
                window.title = "Test window"
                app.fixtureWindow = window
                app.fixtureFocus = window
                popup.removeFromSuperview()
            }
            field.stringValue = "Original"
            guard window.makeFirstResponder(field) else { throw Failed(label: "hidden menu fixture") }
            app.fixtureFocus = scenario == "editor" ? field.cell : window
            drain()
            let sink = Sink()
            let session = CaptureSession(configuration: config, sink: sink,
                source: .inProcess(bundleIdentifier: bundle, permissionProvider: { grant }))
            try session.start(pollingInterval: nil)
            defer { try? session.stop() }
            try session.captureOwnAX(window: window)
            try session.watchOwnAXChanges(window: window)
            let mouse = try session.watchOwnMouse(window: window)
            if scenario != "no menu" { window.contentView?.addSubview(popup) }
            mouse.event(.rightMouseDown, try mouseValue(.rightMouseDown))
            mouse.event(.rightMouseUp, try mouseValue(.rightMouseUp))
            drain()
            guard sink.last?.kind == "mouse.context_menu",
                  (sink.last?.text?.contains("Test menu item") == true) == (scenario != "no menu")
            else { throw Failed(label: "real popup structure in the verified action frame") }
            // A later, unrelated menu can deliver an equally real focus
            // notification, but was absent from the original click frame.
            if scenario == "no menu" { window.contentView?.addSubview(popup) }
            let source: AnyObject? = scenario == "other control" ? fixture.button.cell : scenario == "item" ? item : popup
            app.fixtureFocus = source
            let trace = try FocusTrace(window: ownElement(kAXFocusedWindowAttribute),
                                       control: ownElement(kAXFocusedUIElementAttribute), label: "sender")
            app.fixtureFocus = scenario == "editor" ? field.cell : window
            let witness = try trace.observe()
            defer {
                CFRunLoopSourceInvalidate(AXObserverGetRunLoopSource(witness))
                withExtendedLifetime(trace) {}
            }
            try session.ownKeyboard()(.keyDown, commandValue(scenario == "tab" ? kVK_Tab : kVK_Escape))
            let queued = Date()
            app.fixtureFocus = source
            window.endEditing(for: nil)
            app.fixtureFocus = scenario == "editor" ? field.cell : window
            if ["closing", "still open", "pause while closing"].contains(scenario) {
                // The focus sender has run but the AX menu still exists.
                // Do not accept a pre-dismissal tree just to keep Escape.
                drain()
                try check("a verified popup still attached during \(scenario) defers the tree",
                          trace.senders == ["sender"] && !sink.events.contains { $0.kind == "keyboard.shortcut" })
            }
            if scenario != "still open" { popup.removeFromSuperview() }
            switch scenario {
            case "other window": app.fixtureWindow = other.window; app.fixtureFocus = other.text
            case "changed focus": app.fixtureFocus = fixture.text
            case "private", "excluded": window.title = scenario == "private" ? "Private Browsing" : scenario
            case "secure": window.contentView?.addSubview(secure)
            case "paused", "pause while closing": session.pause()
            default: break
            }
            // Ordinary editor observations may proceed independently.
            // Only the protected cases must veto the value itself.
            if positive { field.stringValue = "Completed" }
            if ["private", "excluded", "secure", "paused", "other window"].contains(scenario) {
                field.stringValue = "never-publish"
            }
            drain()
            if scenario == "still open" || scenario == "pause while closing" {
                RunLoop.main.run(until: Date().addingTimeInterval(0.55))
            }
            let commands = sink.events.filter { $0.kind.hasPrefix("keyboard.") }
            print("POPUP \(scenario) notices=\(trace.senders) commands=\(commands.count)")
            guard trace.senders == ["sender"] else { throw Failed(label: "actual non-window closure sender") }
            if positive || scenario == "still open" {
                replays[scenario] = sink.events.filter { $0.mode != nil }.map(\.json)
            }
            if positive {
                let event = commands.first
                try check("Escape survives the known \(scenario) notice with a fresh completed window tree",
                          commands.count == 1 && event?.kind == "keyboard.shortcut" &&
                          (event?.time ?? .distantFuture) <= queued &&
                          event?.body["keyboard"]?["keyEquivalent"] == .string("escape") &&
                          event?.body["keyboard"]?["target"]?["role"] == .string("AXWindow") &&
                          event?.body["window"] == sink.events[1].body["window"] &&
                          event?.text?.contains("Completed") == true)
            } else if scenario == "still open" {
                try check("a menu that does not close still preserves exactly one Escape with its real state",
                          commands.count == 1 && commands.first?.body["keyboard"]?["keyEquivalent"] == .string("escape") &&
                          commands.first?.text?.contains("Completed") == false)
            } else {
                let leaked = try sink.contains("never-publish")
                try check("no dismissal exception for \(scenario)", commands.isEmpty && !leaked)
            }
        }
        try checkReplay("Escape replay removes a dismissed menu and keeps one that remains open", data: replays,
                        script: #"""
        import json, sys
        sys.path.insert(0, sys.argv[1])
        from ax_decode import Replay
        for scenario, events in json.load(sys.stdin).items():
            assert [e['kind'] for e in events] == ['local.interface_snapshot', 'mouse.context_menu', 'keyboard.shortcut']
            replay = Replay()
            for event in events:
                key = event['app']['processIdentifier'], event['window']['windowID']
                state = replay.feed(key, event['ax'])
                menu = any('Test menu item' in n.body for n in state.values())
                done = any('Completed' in n.body for n in state.values())
                closed = event['kind'] == 'keyboard.shortcut' and scenario != 'still open'
                assert done == closed and menu == (event['kind'] != 'local.interface_snapshot' and not closed)
        """#)
    }
}
