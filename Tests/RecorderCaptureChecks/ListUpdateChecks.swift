import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

/// Spec: capture.md 记录项, 共同字段
/// Mechanism: when the hint of a list title is registered.
@MainActor
func listUpdateChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, list = NSView(frame: fixture.button.frame)
        window.contentView!.addSubview(list)
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.list)
        let buttons = ["Start", "East", "West"].map { title -> NSAccessibilityElement in
            let item = NSAccessibilityElement()
            item.setAccessibilityRole(.button)
            item.setAccessibilityTitle(title)
            item.setAccessibilityWindow(window)
            item.setAccessibilityParent(list)
            return item
        }
        list.setAccessibilityChildren(buttons)
        app.fixtureFocus = list
        for mode in ["poll", "action", "metadata", "value", "title", "silent"] {
            let noticesOnly = mode == "title" || mode == "value"
            let first = buttons[0]
            first.setAccessibilityTitle("Start")
            list.setAccessibilitySelectedChildren([first])
            let rows = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: mode != "metadata",
                                                  recordActions: true)
                let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle) {
                    CapturePermissions(accessibilityTrusted: true, secureInput: false)
                })
                try session.start(pollingInterval: nil)
                if noticesOnly || mode == "metadata" {
                    var titles = false
                    try session.watchOwnAXChanges(window: window, registration: { name, status in
                        if name == kAXTitleChangedNotification { titles = status == .success }
                    })
                    try check("\(mode) only content capture registers the list title hint", titles == noticesOnly)
                }
                try session.captureOwnAX(window: window)
                let focus = try ownElement(kAXFocusedUIElementAttribute)
                func selected() throws -> AXUIElement {
                    var value: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(focus, kAXSelectedChildrenAttribute as CFString, &value) == .success,
                          let item = (value as? [AXUIElement])?.first else { throw Failed(label: "missing button") }
                    return item
                }
                let initial = try selected()
                for title in ["Café", "Cafe\u{301}"] {
                    first.setAccessibilityTitle(title)
                    var raw: CFTypeRef?
                    guard try selected() == initial,
                          AXUIElementCopyAttributeValue(initial, kAXTitleAttribute as CFString, &raw) == .success,
                          (raw as? String)?.utf8.elementsEqual(title.utf8) == true else {
                        throw Failed(label: "the synthetic list did not expose the new bytes on the same button")
                    }
                    if mode == "silent" {
                        // No AX observer, action, or external sample during these two states.
                        RunLoop.main.run(until: Date().addingTimeInterval(0.28))
                    } else if noticesOnly {
                        // No poll, action, or explicit observation between the two updates.
                        let count = session.status.eventCount
                        if mode == "title" {
                            NSAccessibility.post(element: buttons[1], notification: .titleChanged)
                            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
                            try check("an unselected item cannot trigger a refresh of the changed selection",
                                      count == session.status.eventCount)
                        }
                        NSAccessibility.post(element: first, notification: mode == "title" ? .titleChanged : .valueChanged)
                        let deadline = Date().addingTimeInterval(1)
                        while session.status.eventCount == count && Date() < deadline {
                            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                        }
                        try check("\(mode) notice alone persists the next version before another observation",
                                  session.status.eventCount == count + 1)
                    } else {
                        try session.captureOwnAX(window: window, action: mode == "action" ? .click() : nil)
                    }
                }
                if mode == "silent" {
                    let prior = session.status.eventCount
                    try session.captureOwnAX(window: window)
                    print("SILENT beforeFinalPoll=\(prior) afterFinalPoll=\(session.status.eventCount)")
                    try check("silent states already persisted before the final explicit read",
                              prior == 5 && prior == session.status.eventCount)
                }
                let count = session.status.eventCount
                for _ in 0..<4 { try session.captureOwnAX(window: window) }
                try check("\(mode) repeated identical descriptors add no writes", count == session.status.eventCount)
                for items in [[buttons[2], buttons[1]], [buttons[1], buttons[2]], []] {
                    list.setAccessibilitySelectedChildren(items)
                    try session.captureOwnAX(window: window)
                }
                list.setAccessibilitySelectedChildren([first])
                first.setAccessibilitySubrole(.secureTextField)
                first.setAccessibilityTitle("NeverStore")
                try session.captureOwnAX(window: window)
                first.setAccessibilitySubrole(nil)
                try session.stop()
                return Date()
            }.flatMap(\.events)
            let selections = rows.compactMap { $0["selection"] as? [String: Any] }
            let names = selections.map { selection -> [String] in
                let items = selection["selectedItems"] as? [[String: String]] ?? []
                return items.compactMap { $0["title"] }
            }
            let archive = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
            print("LIST \(mode) selections=\(names.count) labelled=\(names.filter { !$0.isEmpty }.count)")
            if mode == "silent" {
                print("SILENT versions=\(names.prefix(3).compactMap(\.first).map { Array($0.utf8) })")
            }
            try check("\(mode) order and clear remain real selections, no protected label",
                      rows.filter { $0["kind"] as? String == "selection.changed" }.count == 4 &&
                      selections.last?["selectedItems"] == nil && !archive.contains("NeverStore"))
            if mode == "metadata" {
                try check("structure-only keeps no labels or content revisions",
                          names.count == 4 && names.allSatisfy(\.isEmpty) && !archive.contains("Start"))
            } else {
                let titles = names.prefix(3).compactMap(\.first)
                try check("\(mode) retains three byte-distinct versions of the same selected button",
                          titles.map { Array($0.utf8) } == ["Start", "Café", "Cafe\u{301}"].map { Array($0.utf8) } &&
                          names.suffix(3) == [["West", "East"], ["East", "West"], []])
                try check("\(mode) label updates are explicit local observations, never a new click or selection",
                          rows.filter { $0["kind"] as? String == "local.selection_changed" &&
                              $0["localContext"] as? String == "itemContent" && $0["ax"] == nil }.count == 2 &&
                          rows.filter { $0["kind"] as? String == "mouse.click" }.count == (mode == "action" ? 2 : 0))
            }
        }

        let first = buttons[0]
        list.setAccessibilitySelectedChildren([first])
        func drain(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        let original = window.title
        for mode in ["idle", "pause", "stop", "permission", "secure input", "private", "excluded",
                     "focus", "other item", "secure sibling", "metadata", "changed site"] {
            let page = mode == "changed site" ? Page(window) : nil
            defer { page?.host.removeFromSuperview() }
            var granted = true, secure = false
            let field = NSSecureTextField(frame: list.frame)
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: mode != "metadata",
                                              excludedWindowTitlePatterns: ["^Restricted"],
                                              allowedWebsiteHosts: page == nil ? nil : ["books.invalid"])
            let sink = Sink()
            let session = CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: bundle) {
                CapturePermissions(accessibilityTrusted: granted, secureInput: secure)
            })
            var probes = 0
            session.ownAXBatch = { names, fields in
                if names.contains(kAXFocusedWindowAttribute) { probes += 1 }
                return fields
            }
            first.setAccessibilityTitle("Initial")
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            let count = sink.events.count
            try check("\(mode) starts with a verified selection", sink.last?.kind == "selection.changed")
            probes = 0
            switch mode {
            case "pause": session.pause(); session.resume()
            case "stop": try session.stop()
            case "permission": granted = false
            case "secure input": secure = true
            case "private": window.title = "Private Browsing"
            case "excluded": window.title = "Restricted"
            case "focus": app.fixtureFocus = fixture.button.cell
            case "other item": list.setAccessibilitySelectedChildren([buttons[1]])
            case "secure sibling": window.contentView?.addSubview(field)
            case "changed site": page?.area.setAccessibilityURL(URL(string: "https://excluded.invalid/"))
            case "idle":
                drain(1.1)
                print("SILENT bounded focus batches=\(probes)")
                try check("same descriptors never restart the burst", probes > 0 && probes <= 8 && sink.events.count == count)
                probes = 0
            default: break
            }
            first.setAccessibilityTitle("NotForArchive")
            drain(0.31)
            if ["pause", "stop", "idle", "metadata", "permission", "secure input"].contains(mode) {
                try check("\(mode) makes no delayed AX call", probes == 0)
            }
            window.title = original
            app.fixtureFocus = list
            list.setAccessibilitySelectedChildren([first])
            field.removeFromSuperview()
            if mode == "focus" || mode == "other item" { drain(0.32) }
            let leaked = try sink.contains("NotForArchive")
            try check("\(mode) old list refresh cannot emit a new action or expose content",
                      !leaked &&
                      sink.events.dropFirst(count).allSatisfy { $0.kind == "session.ended" })
            try session.stop()
        }
    }
}

/// A list, outline or tab strip can change its selection while another
/// control keeps the keyboard. Its own notification names it.
/// Spec: capture.md 记录项, 不记什么
@MainActor
func listSelectionChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, list = NSView(frame: fixture.button.frame)
        window.contentView!.addSubview(list)
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.list)
        list.setAccessibilityLabel("Conversations")
        let buttons = ["North", "South", "Center"].map { title -> NSAccessibilityElement in
            let item = NSAccessibilityElement()
            item.setAccessibilityRole(.button)
            item.setAccessibilityTitle(title)
            item.setAccessibilityWindow(window)
            item.setAccessibilityParent(list)
            return item
        }
        list.setAccessibilityChildren(buttons)
        func drain(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        let notices: [NSAccessibility.Notification] = [.selectedChildrenChanged, .selectedRowsChanged,
                                                       .selectedCellsChanged, .selectedColumnsChanged, .selectedChildrenMoved]
        for mode in ["moved", "cleared", "focused", "metadata", "unreviewed", "private", "excluded", "secure item",
                     "secure input", "actions off", "stop"] {
            var secure = false
            app.fixtureFocus = mode == "focused" ? list : fixture.button.cell
            list.setAccessibilitySelectedChildren([])
            buttons[1].setAccessibilitySubrole(nil)
            window.title = "Synthetic"
            let sink = Sink()
            let session = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: mode != "metadata",
                recordActions: mode != "actions off", excludedWindowTitlePatterns: ["^Restricted"]),
                sink: sink, source: .inProcess(bundleIdentifier: bundle) {
                    CapturePermissions(accessibilityTrusted: true, secureInput: secure)
                })
            try session.start(pollingInterval: nil)
            if mode != "unreviewed" { try session.captureOwnAX(window: window) }
            if mode != "actions off" { _ = try session.watchOwnPress() }
            try session.watchOwnAXChanges(window: window)
            list.setAccessibilitySelectedChildren(mode == "cleared" ? [] : [buttons[0]])
            for name in notices { NSAccessibility.post(element: list, notification: name) }
            list.setAccessibilitySelectedChildren(mode == "cleared" ? [] : [buttons[1], buttons[2]])
            NSAccessibility.post(element: list, notification: .selectedChildrenChanged)
            switch mode {
            case "private": window.title = "Private Browsing"
            case "excluded": window.title = "Restricted"
            case "secure item": buttons[1].setAccessibilitySubrole(.secureTextField)
            case "secure input": secure = true
            default: break
            }
            if mode == "stop" { try session.stop() }
            drain(1.1)
            let rows = sink.events.filter { $0.kind == "selection.changed" }
            func titles(_ row: Event) -> [String] {
                guard case let .array(items)? = row.body["selection"]?["selectedItems"] else { return [] }
                return items.compactMap { $0["title"]?.text }
            }
            switch mode {
            case "moved":
                try check("one settled selection names the announcing list and its items, without a tree",
                          rows.count == 1 && rows[0].mode == nil && Set(rows[0].own.keys) == ["app", "window", "selection"] &&
                          rows[0].body["selection"]?["target"]?["role"] == .string("AXList") && titles(rows[0]) == ["South", "Center"])
            case "cleared":
                try check("an emptied list is written without items", rows.count == 1 &&
                          rows[0].body["selection"]?["selectedItems"] == nil)
            case "focused":
                try check("the focused list is left to the regular observer, once", rows.count == 1 && titles(rows[0]) == ["South", "Center"])
            case "metadata":
                let leaked = try sink.contains("South") || sink.contains("Conversations")
                try check("without content only roles remain", rows.count == 1 && !leaked)
            case "unreviewed":
                let review = sink.events.firstIndex { $0.kind == "local.interface_snapshot" }
                let written = sink.events.firstIndex { $0.kind == "selection.changed" }
                try check("a new window is reviewed before its list is written",
                          rows.count == 1 && review != nil && written != nil && review! < written!)
            default:
                try check("\(mode) writes no list selection", rows.isEmpty)
            }
            if mode != "stop" { try session.stop() }
        }
        window.title = "Synthetic"
        list.removeFromSuperview()
    }
}
