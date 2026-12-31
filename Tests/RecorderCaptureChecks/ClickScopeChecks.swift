import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

private let mouseAccess = CapturePermissions(accessibilityTrusted: true, secureInput: false)

/// Spec: capture.md 记哪些窗口, 记录项
/// Mechanism: when an observer for an application in the background is installed.
@MainActor
func inactiveClickChecks(_ app: FixtureApplication, realWindow: Bool = false) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { item in
        let other = Fixture("Sibling", deferCreation: false), window = item.window
        let rect = realWindow ? try ownWindowBounds() : CGRect(x: 10, y: 20, width: 400, height: 210)
        let point = CGPoint(x: rect.minX + item.button.frame.midX, y: rect.maxY - item.button.frame.midY)
        let number = realWindow ? window.windowNumber : 72
        guard let known = CGWindowID(exactly: number), known > 0 else { throw Failed(label: "own window needs WindowServer") }
        func entry(_ number: Int) -> NSDictionary {
            [kCGWindowOwnerPID as String: getpid(), kCGWindowNumber as String: number,
             kCGWindowBounds as String: rect.dictionaryRepresentation]
        }
        app.setAccessibilityWindows([window, other.window])
        app.fixtureFocus = nil
        app.fixtureWindow = nil
        app.fixtureHit = item.button.cell
        defer { app.fixtureHit = nil }
        let barName = "Selected test app"
        let originalBar = app.accessibilityMenuBar()
        let bar = NSAccessibilityElement()
        bar.setAccessibilityElement(true)
        bar.setAccessibilityRole(.menuBar)
        bar.setAccessibilityParent(app)
        bar.setAccessibilityChildren(["Unrelated command", barName].map { title -> NSAccessibilityElement in
            let item = NSAccessibilityElement()
            item.setAccessibilityElement(true)
            item.setAccessibilityParent(bar)
            item.setAccessibilityRole(.menuBarItem)
            item.setAccessibilityTitle(title)
            return item
        })
        app.setAccessibilityMenuBar(bar)
        defer { app.setAccessibilityMenuBar(originalBar) }
        item.text.string = "Clicked body"
        other.text.string = "Unrelated body"
        item.button.setAccessibilityIdentifier("inactive.test")
        item.button.setAccessibilityHelp("Click annotation")
        let originalTitle = window.title
        func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        func event(_ type: CGEventType, _ id: Int64 = 72, pid: pid_t = getpid()) throws -> CGEvent {
            let e = try mouseValue(type, pid: Int64(pid), at: point)
            e.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: id)
            return e
        }
        let rows = try storedEvents { store in
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
            let session = CaptureSession(configuration: config, sink: store,
                                         source: .inProcess(bundleIdentifier: bundle, name: barName,
                                                            permissionProvider: { mouseAccess }))
            var probes = 0
            if realWindow {
                session.ownWindowGeometry = (nil, { probes += 1; return ownWindowDescriptions([known]) })
            } else {
                session.ownWindowGeometry = ({ rect }, { probes += 1; return [entry(number)] })
            }
            try session.start(pollingInterval: nil)
            let before = item.text.reads, untouched = other.text.reads
            let tap = try? session.watchOwnMouse(window: window)
            let hits = app.hits
            drain()
            try check("inactive installation and idle time read no window, hit or value",
                      app.hits == hits && probes == 0 && item.text.reads == before && session.status.eventCount == 1)
            for pointer in [Int64(number), 0, Int64(number), Int64(number)] {
                tap?.event(.leftMouseDown, try event(.leftMouseDown, pointer))
                tap?.event(.leftMouseUp, try event(.leftMouseUp, pointer))
                drain()
            }
            print("INACTIVE registrations=\(session.mouseRegistration.counts[.installed, default: 0]) hits=\(app.hits - hits) clicks=\(session.mouseRegistration.counts[.written, default: 0])/4")
            try check("a selected inactive process with no focused window can receive verified clicks",
                      session.mouseRegistration.counts[.written] == 4 && probes >= 4 && other.text.reads == untouched)
            try session.stop()
            return Date()
        }.flatMap(\.events)
        try check("inactive clicks neither activate an app nor manufacture window switches",
                  rows.compactMap { $0["kind"] as? String } == ["session.started"] + Array(repeating: "mouse.click", count: 4) + ["session.ended"])
        try check("each stored click owns the exact app, window, AXButton and only its window's tree",
                  rows.dropFirst().dropLast().allSatisfy { row in
                      let r = row as NSDictionary
                      let text = r.value(forKeyPath: "ax.text") as? String ?? ""
                      return r.value(forKeyPath: "app.bundleIdentifier") as? String == bundle &&
                          r.value(forKeyPath: "app.processIdentifier") as? pid_t == getpid() &&
                          r.value(forKeyPath: "window.windowID") as? Int == number &&
                          r.value(forKeyPath: "window.title") as? String == originalTitle &&
                          r.value(forKeyPath: "mouse.target.identifier") as? String == "inactive.test" &&
                          r.value(forKeyPath: "mouse.target.role") as? String == "AXButton" &&
                          r.value(forKeyPath: "ax.mode") as? String == "fullTree" &&
                          text.contains("Clicked body") && text.contains("Click annotation") && !text.contains("Unrelated body")
                  })
        let barRole = NSAccessibility.Role.menuBar.description(with: nil) ?? "menu bar"
        let bars = rows.compactMap { ($0["ax"] as? [String: String])?["text"] }.filter { text in
            let lines = text.components(separatedBy: "\n")
            guard lines.count >= 2 else { return false }
            return lines[lines.count - 2] == "\(lines.count - 2) " + barRole &&
                lines.last == "\t\(lines.count - 1) " + barName && !text.contains("Unrelated command")
        }
        print("INACTIVE ownMenuBars=\(bars.count)/4")
        try check("inactive frames include the verified recipient menu root and only its own item", bars.count == 4)
        if realWindow { return }
        for name in ["unselected", "disabled", "denied", "metadata", "wrong PID", "ignored keys", "ambiguous", "wrong window",
                     "changed hit", "changed pointer", "drag", "activated", "pause", "stop", "permission revoked", "secure input",
                     "private press", "private release", "exclusion", "secure field", "revoked during read", "private during read"] {
            defer {
                window.title = originalTitle
                app.fixtureWindow = nil
                app.fixtureHit = item.button.cell
            }
            let secure = NSSecureTextField(frame: item.button.frame)
            defer { secure.removeFromSuperview() }
            var state = name == "denied" ? CapturePermissions(accessibilityTrusted: false, secureInput: false) : mouseAccess
            let sink = Sink(), session = local(sink, content: name != "metadata", actions: name != "disabled",
                excluded: ["Forbidden"], selected: name == "unselected" ? ["example.other"] : [bundle], permissions: { state })
            var batches = 0, bars = 0
            session.ownWindowGeometry = ({ rect }, { name == "ambiguous" ? [entry(72), entry(73)] : [entry(72)] })
            session.ownAXBatch = { names, values in
                if names.contains(kAXMenuBarAttribute) { bars += 1 }
                if names.contains(kAXValueAttribute) {
                    batches += 1
                    if name == "revoked during read" { state = CapturePermissions(accessibilityTrusted: false, secureInput: false) }
                    if name == "private during read" { window.title = "Private Window" }
                }
                return values
            }
            try session.start(pollingInterval: nil)
            defer { try? session.stop() }
            let tap = try? session.watchOwnMouse(window: window)
            if ["unselected", "disabled", "denied"].contains(name) {
                try check("no inactive observer for \(name)", tap == nil && session.mouseRegistration.counts.isEmpty)
                continue
            }
            guard let tap else { throw Failed(label: "registration before \(name)") }
            let hits = app.hits
            if name == "private press" { window.title = "Incognito" }
            let pid = name == "wrong PID" ? getpid() + 10 : getpid()
            let id: Int64 = name == "wrong window" ? 73 : 72
            tap.event(name == "ignored keys" ? .keyDown : .leftMouseDown, try event(.leftMouseDown, id, pid: pid))
            drain()
            if name == "changed hit" { app.fixtureHit = other.button.cell }
            if name == "drag" { tap.event(.leftMouseDragged, try event(.leftMouseDragged)) }
            if name == "activated" { app.fixtureWindow = window }
            if name == "pause" { session.pause(); session.resume() }
            if name == "stop" { try session.stop() }
            if name == "secure input" { state = CapturePermissions(accessibilityTrusted: true, secureInput: true) }
            if name == "permission revoked" { state = CapturePermissions(accessibilityTrusted: false, secureInput: false) }
            if name == "private press" { window.title = originalTitle }
            if name == "private release" { window.title = "Private Browsing" }
            if name == "exclusion" { window.title = "Forbidden" }
            if name == "secure field" { window.contentView?.addSubview(secure) }
            tap.event(name == "ignored keys" ? .keyUp : .leftMouseUp,
                      try event(.leftMouseUp, name == "changed pointer" ? 74 : id, pid: pid))
            drain()
            let events = sink.events.filter { $0.kind.hasPrefix("mouse.") }
            let late = name.hasSuffix("during read")
            if name == "metadata" { try check("structure-only clicks never look up an app menu", bars == 0) }
            try check("inactive click revalidates \(name)",
                      events.count == (name == "metadata" ? 1 : 0) && (batches > 0) == late &&
                      (!["wrong PID", "ignored keys"].contains(name) || app.hits == hits) &&
                      (events.first?.text ?? "").contains("Clicked body") == false &&
                      events.first?.body["mouse"]?["target"]?["identifier"] == nil)
            if ["activated", "pause", "stop", "permission revoked", "secure input", "revoked during read"].contains(name) {
                try check("inactive registration removed on \(name)", session.mouseRegistration.counts[.removed] == 1)
            }
        }
        let sink = Sink(), session = local(sink, permissions: { mouseAccess })
        session.ownWindowGeometry = ({ rect }, { [entry(72)] })
        try session.start(pollingInterval: nil)
        let inactive = try session.watchOwnMouse(window: window)
        _ = try session.watchOwnMouse(window: window)
        try check("an eligible running instance only installs once", session.mouseRegistration.counts[.installed] == 1)
        inactive.event(.leftMouseDown, try event(.leftMouseDown))
        app.fixtureWindow = window
        app.fixtureFocus = item.button.cell
        try session.captureOwnAX(window: window)
        let active = try session.watchOwnMouse(window: window)
        inactive.event(.leftMouseUp, try event(.leftMouseUp))
        for type in [CGEventType.leftMouseDown, .leftMouseUp] { active.event(type, try event(type)) }
        drain()
        try session.capture(window: window, isFrontmost: false)
        app.fixtureWindow = nil
        app.fixtureFocus = nil
        let again = try session.watchOwnMouse(window: window)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] { again.event(type, try event(type)) }
        drain()
        try session.stop()
        try check("scope handover cannot join gestures, duplicate clicks or reuse a foreground tree",
                  session.mouseRegistration.counts[.installed] == 3 && session.mouseRegistration.counts[.removed] == 3 &&
                  sink.events.filter { $0.kind == "mouse.click" }.compactMap(\.mode) == ["fullTree", "fullTree"] &&
                  sink.events.filter { $0.kind == "local.interface_snapshot" }.count == 1)
    }
}

/// Spec: capture.md 记录项, 不记什么, 没记到或只记到一部分
@MainActor
func titleClickChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { item in
        let window = item.window
        item.button.setAccessibilityIdentifier("button.same")
        app.fixtureFocus = item.button.cell
        app.fixtureHit = item.button.cell
        defer { app.fixtureHit = nil }
        let a = "Language Public API example", b = "Language Private API example"
        let titles = [a, b, b, a, "Language Private Properties example", "Understanding Private Inheritance", a]
        window.title = a
        let rows = try storedEvents { store in
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
            let session = CaptureSession(configuration: config, sink: store,
                                         source: .inProcess(bundleIdentifier: bundle, permissionProvider: { mouseAccess }))
            try session.start(pollingInterval: nil)
            for title in titles {
                window.title = title
                try session.captureOwnAX(window: window)
                let tap = try session.watchOwnMouse(window: window)
                for type in [CGEventType.leftMouseDown, .leftMouseUp] { tap.event(type, try mouseValue(type)) }
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            try session.stop()
            return Date()
        }.flatMap(\.events)
        let clicks = rows.filter { $0["kind"] as? String == "mouse.click" }
        print("TITLES clicks=\(clicks.count)/\(titles.count)")
        try check("ordinary API title changes preserve every click, window and exact target",
                  clicks.count == titles.count && zip(clicks, titles).allSatisfy { row, title in
                      (row["window"] as? [String: Any])?["title"] as? String == title &&
                      ((row["mouse"] as? [String: Any])?["target"] as? [String: Any])?["identifier"] as? String == "button.same"
                  } && Set(clicks.compactMap { ($0["window"] as? [String: Any])?["windowID"] as? Int64 }).count == 1 &&
                  rows.filter { $0["kind"] as? String == "local.interface_snapshot" }.count == 1)
        let web = NSView()
        web.setAccessibilityElement(true)
        web.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXWebArea"))
        for (scenario, title) in [("declaration", "Guide to private methods"), ("exclusion", b), ("browser", b),
                                  ("web view", b), ("private mode", "Private Browsing"),
                                  ("additional marker", b + " — Private"), ("private notes", "My Private Notes"),
                                  ("mode in prose", "Use Private Browsing today"), ("mode indicator", "Window — Private Mode"),
                                  ("tab", "One Private Tab here"), ("protected data", "About Private API tokens"),
                                  ("brackets", "Example [Private]"), ("secret", "Private API key"),
                                  ("different language", b + " — 隐私"), ("secure control", b),
                                  ("daily untitled browser", ""), ("daily browser", "Private Browsing"), ("daily other app", "Private Browsing explained")] {
            let id = scenario.hasSuffix("browser") ? "com.apple.Safari" : bundle
            let config = CaptureConfiguration(bundleIdentifiers: [id], recordContent: true, recordActions: true,
                                              excludedWindowTitlePatterns: scenario == "exclusion" ? ["api"] : [],
                                              privateTitlesInBrowsersOnly: scenario.hasPrefix("daily"))
            let sink = Sink()
            let session = CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: id))
            let secure = NSSecureTextField(frame: item.button.frame)
            if scenario == "web view" { window.contentView?.addSubview(web) }
            if scenario == "secure control" { window.contentView?.addSubview(secure) }
            defer { secure.removeFromSuperview(); web.removeFromSuperview() }
            window.title = title
            var content = 0
            session.ownAXBatch = { names, values in
                if names.contains(kAXValueAttribute) { content += 1 }
                return values
            }
            try session.start(at: epoch, pollingInterval: nil)
            try session.captureOwnAX(window: window, action: .click(), at: epoch)
            try session.stop(at: epoch)
            // The mode itself is withheld. The word in a title is not a mode.
            let permitted = !["exclusion", "private mode", "additional marker", "mode in prose", "mode indicator",
                              "brackets", "secure control", "daily browser"].contains(scenario)
            try check("normal-title disambiguation respects \(scenario)",
                      (content > 0) == permitted && sink.events.contains { $0.kind == "mouse.click" } == permitted &&
                      sink.suppressed.count == (permitted ? 0 : 1))
        }
        // The daily scope keeps a window beside a password field. Focus in
        // the field still withholds all.
        let secure = NSSecureTextField(frame: NSRect(x: 4, y: 4, width: 90, height: 22))
        secure.stringValue = "SyntheticPass-77"
        secure.placeholderString = "Account password"
        window.contentView?.addSubview(secure)
        defer { secure.removeFromSuperview() }
        window.title = "Sign in"
        for focus in ["button", "password"] {
            let sink = Sink()
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                              labelsPasswordFields: true)
            let session = CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: bundle))
            app.fixtureFocus = focus == "button" ? item.button.cell : secure.cell
            var asked = 0
            session.ownAXBatch = { names, values in
                if let at = names.firstIndex(of: kAXSubroleAttribute), values[at] as? String == kAXSecureTextFieldSubrole,
                   names.contains(kAXValueAttribute) || names.contains(kAXSelectedTextAttribute) { asked += 1 }
                return values
            }
            try session.start(at: epoch, pollingInterval: nil)
            try session.captureOwnAX(window: window, action: .click(), at: epoch)
            try session.stop(at: epoch)
            let tree = sink.events.compactMap(\.text).first ?? "", leaked = try sink.contains("SyntheticPass")
            if focus == "button" {
                try check("a window beside a password field is kept, with the field named and its value never read",
                          tree.contains("Account password") && tree.contains("secure text field") && !leaked && asked == 0 &&
                          sink.events.contains { $0.kind == "mouse.click" } && sink.suppressed.isEmpty)
            } else {
                try check("focus in the password field withholds the whole frame",
                          !leaked && tree.isEmpty && !sink.events.contains { $0.kind == "mouse.click" } && sink.suppressed.count == 1)
            }
        }
        // Finder answers some questions with a plain failure. The daily scope
        // leaves out just that part.
        let field = NSTextField(string: "SyntheticValue-31")
        field.frame = NSRect(x: 100, y: 4, width: 90, height: 22)
        window.contentView?.addSubview(field)
        defer { field.removeFromSuperview() }
        app.fixtureFocus = item.button.cell
        for (failing, tolerant) in [(kAXValueAttribute, false), (kAXValueAttribute, true), (kAXSubroleAttribute, true)] {
            let sink = Sink()
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                              labelsPasswordFields: true, skipsUnreadableParts: tolerant)
            let session = CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: bundle))
            session.ownAXBatch = { names, values in
                guard let role = names.firstIndex(of: kAXRoleAttribute), values[role] as? String == kAXTextFieldRole,
                      let at = names.firstIndex(of: failing) else { return values }
                var values = values, code = AXError.failure.rawValue
                values[at] = AXValueCreate(.axError, &code)!
                return values
            }
            try session.start(at: epoch, pollingInterval: nil)
            try session.captureOwnAX(window: window, action: .click(), at: epoch)
            try session.stop(at: epoch)
            let tree = sink.events.compactMap(\.text).first ?? "", shown = try sink.contains("SyntheticValue-31")
            if tolerant {
                try check("a control whose \(failing) fails is left out alone",
                          !tree.isEmpty && !shown && sink.events.contains { $0.kind == "mouse.click" } && sink.suppressed.isEmpty)
            } else { try check("the strict scope still withholds that window", tree.isEmpty && !shown) }
        }
        let daily = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, labelsPasswordFields: true,
                                         skipsUnreadableParts: true)
        let collected = collectedValues(bundle: bundle, configuration: daily)
        try check("collecting a slow window never asks a password field for its value",
                  collected?.complete == true && collected?.roles[kAXSecureTextFieldSubrole] == false &&
                  collected?.roles[kAXTextFieldRole] == true)
    }
}
