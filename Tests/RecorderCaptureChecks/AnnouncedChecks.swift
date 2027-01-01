import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

/// What a control announced is read from that control, whether or not the
/// full observation gets to it.
/// Spec: capture.md 记录项, 不记什么
@MainActor
func announcedChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { fixture in
        let window = fixture.window
        func drain(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        @MainActor func open(_ sink: Sink, settles: Bool = true, reviewed: Bool = true, content: Bool = true) throws -> CaptureSession {
            let session = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: content, recordActions: true,
                                                              excludedWindowTitlePatterns: ["^Restricted"],
                                                              labelsPasswordFields: true, skipsUnreadableParts: true, settlesBursts: settles),
                                         sink: sink, source: .inProcess(bundleIdentifier: bundle) {
                CapturePermissions(accessibilityTrusted: true, secureInput: false)
            })
            try session.start(pollingInterval: nil)
            if reviewed { try session.captureOwnAX(window: window) }
            _ = try session.watchOwnPress()
            try session.watchOwnAXChanges(window: window)
            return session
        }
        func selections(_ sink: Sink) -> [Event] { sink.events.filter { $0.kind == "selection.changed" } }

        let text = NSAccessibilityElement()
        text.setAccessibilityRole(.textArea)
        text.setAccessibilityWindow(window)
        text.setAccessibilityParent(window.contentView!)
        text.setAccessibilityValue("A synthetic sentence")
        let menu = NSView(frame: fixture.button.frame), item = NSAccessibilityElement()
        menu.setAccessibilityElement(true)
        menu.setAccessibilityRole(.menu)
        item.setAccessibilityRole(.menuItem)
        item.setAccessibilityTitle("Duplicate")
        item.setAccessibilityParent(menu)
        window.contentView!.addSubview(menu)
        defer { menu.removeFromSuperview() }
        menu.setAccessibilityChildren([item])

        app.fixtureFocus = fixture.button.cell
        for mode in ["kept", "replaced", "emptied", "old", "secure", "private", "metadata"] {
            window.title = "Synthetic"
            text.setAccessibilitySubrole(nil)
            let sink = Sink(), session = try open(sink, settles: mode != "old", content: mode != "metadata")
            func select(_ value: String) {
                text.setAccessibilitySelectedText(value)
                text.setAccessibilitySelectedTextRange(NSRange(location: 2, length: value.utf16.count))
                NSAccessibility.post(element: text, notification: .selectedTextChanged)
            }
            for part in ["s", "synth", "synthetic"] { select(part); drain(0.1) }
            switch mode {
            case "replaced": drain(0.9); select("sentence")
            case "emptied": select("")
            case "secure": text.setAccessibilitySubrole(.secureTextField)
            case "private": window.title = "Restricted"
            default: break
            }
            drain(1.2)
            let found = selections(sink).compactMap { $0.body["selection"]?["selectedText"]?.text }
            switch mode {
            case "kept":
                let row = selections(sink).first
                try check("text selected in an unfocused control is written once, as it settled",
                          found == ["synthetic"] && row?.mode == nil && row?.body["window"] != nil &&
                          row?.body["selection"]?["target"]?["role"] == .string("AXTextArea") &&
                          row?.body["selection"]?["selectedRange"] == .object(["location": .int(2), "length": .int(9)]))
            case "replaced": try check("each settled selection is kept", found == ["synthetic", "sentence"])
            default: try check("\(mode) writes no selected text", found.isEmpty)
            }
            try session.stop()
        }

        // Notifications from a control outside the current focus go
        // through the individual reader only.
        let positions = Sink(), watcher = try open(positions)
        let readings = [("\u{00C5}", 0), ("\u{212B}", 0), ("word", 0), ("word", 5), ("word", 0)]
        for (index, entry) in readings.enumerated() {
            let (value, offset) = entry
            text.setAccessibilityValue(value == "word" ? "word word" : value)
            text.setAccessibilitySelectedText(value)
            text.setAccessibilitySelectedTextRange(NSRange(location: offset, length: value.utf16.count))
            NSAccessibility.post(element: text, notification: .selectedTextChanged)
            let limit = Date().addingTimeInterval(2)
            while selections(positions).count <= index && Date() < limit { drain(0.02) }
            guard selections(positions).count > index else { break }
        }
        try watcher.stop()
        let selected = selections(positions)
        try check("the control reader preserves different encodings and a repeated word at each new range",
                  selected.count == readings.count && zip(selected, readings).allSatisfy { row, entry in
                      let data = row.body["selection"]
                      return data?["selectedText"]?.text?.utf8.elementsEqual(entry.0.utf8) == true &&
                          data?["selectedRange"]?["location"] == .int(Int64(entry.1))
                  })
        text.setAccessibilityValue("A synthetic sentence")

        // The focused control is read by the full observation as well.
        window.title = "Synthetic"
        app.fixtureFocus = fixture.text
        let sink = Sink(), session = try open(sink)
        fixture.text.string = "Both readers see this"
        fixture.text.setSelectedRange(NSRange(location: 0, length: 4))
        NSAccessibility.post(element: fixture.text as Any, notification: .selectedTextChanged)
        drain(1.5)
        try check("a focused selection is written once, not by both readers",
                  selections(sink).filter { $0.body["selection"]?["selectedText"] == .string("Both") }.count == 1)
        try session.stop()
        fixture.text.setSelectedRange(NSRange(location: 0, length: 0))

        app.fixtureFocus = fixture.button.cell
        for settles in [true, false] {
            let sink = Sink(), session = try open(sink, settles: settles)
            menu.setAccessibilitySelectedChildren([item])
            NSAccessibility.post(element: menu, notification: .selectedChildrenChanged)
            drain(1)
            menu.setAccessibilitySelectedChildren([])
            NSAccessibility.post(element: menu, notification: .selectedChildrenChanged)
            drain(1)
            let rows = selections(sink)
            if settles {
                guard rows.count == 1, case let .array(items)? = rows[0].body["selection"]?["selectedItems"] else {
                    throw Failed(label: "a highlighted menu item is written once, an emptied menu not at all (\(rows.count))")
                }
                try check("a highlighted menu item is written in the focused window",
                          items.count == 1 && items[0]["title"] == .string("Duplicate") && rows[0].body["window"] != nil)
            }
            try session.stop()
        }

        let element = try ownElement(kAXFocusedWindowAttribute)
        for mode in ["slow", "read", "private"] {
            window.title = mode == "private" ? "Restricted" : "Synthetic"
            let sink = Sink(), session = try open(sink, reviewed: mode == "read")
            let before = sink.events.count
            session.announceOwnWindow(element)
            drain(2.5)
            let rows = sink.events.dropFirst(before).filter { $0.kind == "window.changed" }
            switch mode {
            case "slow":
                try check("a window is written even when its tree never arrives",
                          rows.count == 1 && rows[0].mode == nil && rows[0].body["window"] != nil)
                try session.captureOwnAX(window: window)
                try check("a later tree does not repeat the change", sink.last?.kind == "local.interface_snapshot" &&
                          sink.events.filter { $0.kind == "window.changed" }.count == 1)
            case "read": try check("a window already observed is not written again", rows.isEmpty)
            default: try check("a private window is not written", rows.isEmpty)
            }
            try session.stop()
        }
        window.title = "Synthetic"

        // What a click is called when the element at the point has no name.
        let button = NSAccessibilityElement(), layer = NSAccessibilityElement(), icon = NSAccessibilityElement()
        button.setAccessibilityRole(.button)
        button.setAccessibilityTitle("Archive")
        button.setAccessibilityParent(menu)
        layer.setAccessibilityRole(.group)
        layer.setAccessibilityParent(button)
        icon.setAccessibilityRole(.group)
        icon.setAccessibilityParent(layer)
        let cell = NSAccessibilityElement(), caption = NSAccessibilityElement(), secret = NSAccessibilityElement()
        cell.setAccessibilityRole(.cell)
        cell.setAccessibilityParent(menu)
        cell.setAccessibilityTitle("")
        caption.setAccessibilityRole(.staticText)
        caption.setAccessibilityValue("Sound")
        caption.setAccessibilityParent(cell)
        secret.setAccessibilityRole(.textField)
        secret.setAccessibilitySubrole(.secureTextField)
        secret.setAccessibilityValue("synthetic-secret")
        secret.setAccessibilityParent(cell)
        defer { app.fixtureHit = nil }
        for settles in [true, false] {
            let sink = Sink()
            let session = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                                              skipsUnreadableParts: true, settlesBursts: settles),
                                         sink: sink, source: .inProcess(bundleIdentifier: bundle) {
                CapturePermissions(accessibilityTrusted: true, secureInput: false)
            })
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            let press = try session.watchOwnPress()
            @MainActor func click(_ hit: AnyObject) throws -> JSONValue? {
                app.fixtureHit = hit
                let before = sink.events.count
                for type in [CGEventType.leftMouseDown, .leftMouseUp] { press(type, try mouseValue(type)) }
                drain(0.6)
                return sink.events.dropFirst(before).first { $0.kind == "mouse.click" }?.body["mouse"]?["target"]
            }
            let inner = try click(icon)
            cell.setAccessibilityChildren([caption])
            let row = try click(cell)
            if settles {
                try check("a click on an unnamed layer names the control around it",
                          inner?["role"] == .string("AXButton") && inner?["title"] == .string("Archive"))
                try check("an unnamed cell is called what it shows", row?["role"] == .string("AXCell") && row?["title"] == .string("Sound"))
                cell.setAccessibilityChildren([caption, secret])
                let guarded = try click(cell)
                try check("a cell with a password field stays unnamed", guarded?["title"] == nil && guarded?["role"] == .string("AXCell"))
                try check("an empty name is left out", guarded == .object(["role": .string("AXCell")]))
            } else {
                try check("the default mode keeps the element at the point", inner?["role"] == .string("AXGroup") && row?["title"] == nil)
            }
            try session.stop()
        }

        // A page that redraws announces the same selection again.
        app.fixtureFocus = fixture.text
        let repeated = Sink(), reader = try open(repeated)
        fixture.text.string = "A repeated selection"
        fixture.text.setSelectedRange(NSRange(location: 2, length: 8))
        NSAccessibility.post(element: fixture.text as Any, notification: .selectedTextChanged)
        drain(0.9)
        fixture.text.setSelectedRange(NSRange(location: 0, length: 0))
        fixture.text.setSelectedRange(NSRange(location: 2, length: 8))
        NSAccessibility.post(element: fixture.text as Any, notification: .selectedTextChanged)
        drain(0.9)
        try check("a selection announced twice is written once",
                  selections(repeated).filter { $0.body["selection"]?["selectedText"] == .string("repeated") }.count == 1)
        try reader.stop()
    }
}
