import AppKit
import ApplicationServices
import Carbon.HIToolbox
import RecorderCapture
import RecorderStore

/// A fixture reports its own AX activation and focused window, independently
/// of the real hidden application's unchanged NSWorkspace state.
/// Spec: capture.md 记哪些窗口, 记录项
/// Mechanism: commands taken between the press on an application and its activation.
@MainActor
func handoffChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { item in
        let window = item.window, sibling = Fixture("Not the recipient", deferCreation: false)
        let rect = CGRect(x: 8, y: 12, width: 400, height: 210)
        let entry: NSDictionary = [kCGWindowOwnerPID as String: getpid(), kCGWindowNumber as String: 70,
                                   kCGWindowBounds as String: rect.dictionaryRepresentation]
        let point = CGPoint(x: rect.midX, y: rect.minY + 6)
        app.setAccessibilityWindows([window, sibling.window])
        defer { app.fixtureAXActive = false; app.fixtureHit = nil }
        func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.055)) }
        func mouse(_ type: CGEventType, directed: Bool = false) throws -> CGEvent {
            let event = try mouseValue(type, at: point)
            // Both nonzero but different.
            if directed { event.setIntegerValueField(.mouseEventNumber, value: type == .leftMouseDown ? 81 : 82) }
            event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: 70)
            return event
        }
        let allowed = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
        for mode in ["remain", "release", "lag", "lag release"] {
            let lag = mode.hasPrefix("lag")
            let release = mode.hasSuffix("release")
            let rows = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true,
                                                  recordActions: true, recordKeyboard: true)
                let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle) { allowed })
                session.ownWindowGeometry = ({ rect }, { [entry] })
                item.text.string = "PageAlpha"
                app.fixtureWindow = window
                app.fixtureFocus = window
                try session.start(pollingInterval: nil)
                try session.captureOwnAX(window: window)
                app.fixtureWindow = nil
                app.fixtureFocus = nil
                try session.capture(window: window, isFrontmost: false)
                let tap = try session.watchOwnMouse(window: window)
                item.text.string = "PageBravo"
                app.fixtureHit = release ? window : item.button.cell
                app.fixtureAXActive = !lag
                tap.event(.leftMouseDown, try mouse(.leftMouseDown, directed: true))
                drain()
                if !lag {
                    app.fixtureWindow = window
                    app.fixtureFocus = window
                }
                tap.event(.leftMouseUp, try mouse(.leftMouseUp, directed: true))
                drain()
                if lag {
                    print("LAG \(mode) \(session.mouseRegistration.summary)")
                    try check("confirmed directed click survives delayed AX activation", session.mouseRegistration.counts[.written] == 1)
                    app.fixtureAXActive = true
                    app.fixtureWindow = window
                    app.fixtureFocus = window
                }
                let previous = try? session.ownKeyboard()
                try previous?(.keyDown, commandValue(kVK_Tab))
                drain()
                item.text.string = "PageDelta"
                if release {
                    app.fixtureAXActive = false
                    try session.captureOwnAX(window: window)
                    try previous?(.keyDown, commandValue(kVK_Tab))
                }
                let current = try? session.ownKeyboard()
                try current?(.keyDown, commandValue(kVK_Tab))
                drain()
                print("HANDOFF \(mode) \(session.mouseRegistration.summary) commands=\(previous != nil),\(current != nil)")
                try session.stop()
                app.fixtureAXActive = false
                return Date()
            }.flatMap(\.events)
            let actions = rows.filter { ["mouse.click","keyboard.shortcut"].contains($0["kind"] as? String) }
            let pages = actions.map { ($0["ax"] as? [String: Any])?["text"] as? String ?? "" }
            let windows = rows.filter { $0["kind"] as? String == "window.changed" }.count
            print("HANDOFF \(mode) actions=\(actions.count) windowEvents=\(windows)")
            try check("\(mode) restores click and both Tabs without a duplicate or false window switch",
                      actions.compactMap { $0["kind"] as? String } == ["mouse.click","keyboard.shortcut","keyboard.shortcut"] &&
                      windows == (release ? 1 : 0) &&
                      rows.filter { $0["kind"] as? String == "local.interface_snapshot" }.count == 1)
            let target = (actions[0]["mouse"] as? [String: Any])?["target"] as? [String: Any]
            try check("\(mode) independent hit and command descriptors match the receiving window",
                      target?["role"] as? String == (release ? "AXWindow" : "AXButton") &&
                      actions.allSatisfy { ($0["window"] as? [String: Any])?["windowID"] as? Int == 70 } &&
                      actions.dropFirst().allSatisfy { ($0["keyboard"] as? [String: Any])?["keyEquivalent"] as? String == "tab" })
            try check("\(mode) preserves Bravo, Bravo and Delta at their own actions",
                      pages[0].contains("PageBravo") && pages[1].contains("PageBravo") && pages[2].contains("PageDelta"))
        }
        for mode in ["sink", "off", "input denied", "inactive", "miss", "no key", "other window", "secure",
                     "private", "excluded", "wrong pid", "ordinary", "hidden", "revoked", "secure input",
                     "removed", "declined", "stale", "paused", "key lost", "replaced", "focus lost",
                     "private after", "secure after", "offsite", "disabled", "mouse retired"] {
            let sink = Sink()
            var access = allowed
            let noInput = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: false)
            if mode == "input denied" { access = noInput }
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: mode != "hidden",
                recordActions: true, excludedWindowTitlePatterns: ["Excluded"], recordKeyboard: mode != "off",
                allowedWebsiteHosts: mode == "offsite" ? ["books.invalid"] : nil)
            let session = CaptureSession(configuration: config, sink: sink,
                                         source: .inProcess(bundleIdentifier: bundle) { access })
            let secure = NSSecureTextField(frame: item.button.frame)
            let page = mode == "offsite" ? Page(window) : nil
            app.fixtureWindow = nil
            app.fixtureFocus = nil
            app.fixtureHit = window
            app.fixtureAXActive = false
            item.text.string = "BeforeHandoff"
            window.title = "Public"
            try session.start(pollingInterval: nil)
            defer {
                try? session.stop()
                secure.removeFromSuperview()
                page?.host.removeFromSuperview()
            }
            session.ownWindowGeometry = ({ rect }, { [entry] })
            let tap = try session.watchOwnMouse(window: window)
            let tab = try commandValue(kVK_Tab)
            if mode == "sink" {
                // A pending disk write must not delay arming the verified
                // route. Only a successful click can release this command.
                sink.onAppend = { [weak session] kind in
                    if kind == "mouse.click", let route = try? session?.ownKeyboard() { route(.keyDown, tab) }
                }
            }
            if mode == "private" { window.title = "Private browsing" }
            if mode == "secure" { window.contentView?.addSubview(secure) }
            if mode == "excluded" { window.title = "Excluded" }
            app.fixtureAXActive = mode != "inactive"
            tap.event(.leftMouseDown, try mouse(.leftMouseDown))
            drain()
            if mode != "inactive" && mode != "no key" {
                app.fixtureWindow = mode == "other window" ? sibling.window : window
                app.fixtureFocus = app.fixtureWindow
            }
            if mode == "miss" { app.fixtureHit = item.button.cell }
            tap.event(.leftMouseUp, try mouse(.leftMouseUp))
            drain()
            let port = try? session.ownKeyboard()
            if ["off", "input denied", "inactive", "no key", "other window", "secure", "private", "excluded"].contains(mode) {
                let click = ["off", "input denied", "inactive"].contains(mode)
                try check("handoff never arms on \(mode)", port == nil &&
                          sink.events.filter { $0.kind == "mouse.click" }.count == (click ? 1 : 0))
                continue
            }
            guard let port else { throw Failed(label: "no route before \(mode)") }
            if mode == "miss" {
                // The control changed under an unmoved pointer. The press
                // still is one click in this same, independently focused window.
                try check("a control replaced before the release keeps its click",
                          sink.events.filter { $0.kind == "mouse.click" }.count == 1)
                continue
            }
            item.text.string = "MustNotEscape"
            if mode == "ordinary" {
                // Commands now have a positive test in --handoff-commands.
                // A printable key or a composition signal is still ineligible.
                for key in [kVK_ANSI_X, kVK_ANSI_N, kVK_Space, kVK_Delete] {
                    port(.keyDown, try commandValue(key))
                }
                port(.keyDown, try commandValue(kVK_ANSI_X, .maskShift))
            } else if mode == "wrong pid" {
                port(.keyDown, try commandValue(kVK_Tab, pid: getpid() + 1))
            } else if mode == "disabled" {
                port(.tapDisabledByTimeout, tab)
            } else if mode != "sink" {
                if mode == "key lost" { app.fixtureWindow = nil }
                if mode == "focus lost" { app.fixtureFocus = sibling.button.cell }
                if mode == "revoked" { access = CapturePermissions(accessibilityTrusted: false, secureInput: false, inputMonitoring: true) }
                if mode == "secure input" { access = CapturePermissions(accessibilityTrusted: true, secureInput: true, inputMonitoring: true) }
                if mode == "removed" { access = noInput }
                if mode == "declined" { app.fixtureAXActive = false }
                if mode == "private after" { window.title = "Private window" }
                if mode == "secure after" { window.contentView?.addSubview(secure) }
                page?.area.setAccessibilityURL(URL(string: "https://other.invalid"))
                port(.keyDown, tab)
                if mode == "stale" { try session.stop() }
                if mode == "mouse retired" { tap.event(.tapDisabledByTimeout, tab) }
                if mode == "paused" { session.pause(); session.resume() }
                if mode == "replaced" { app.fixtureWindow = sibling.window }
            }
            drain()
            let commands = sink.events.filter { $0.kind.hasPrefix("keyboard.") }
            let leaked = try sink.contains("MustNotEscape")
            try check("handoff revalidates \(mode)", !leaked &&
                      commands.count == (["sink", "hidden"].contains(mode) ? 1 : 0) &&
                      !sink.events.contains { $0.kind.hasPrefix("local.editor") })
        }
        for mode in ["absent", "no element", "sibling", "expired", "private", "secure", "paused", "ordinary"] {
            let secure = NSSecureTextField(frame: item.button.frame)
            let sink = Sink()
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true,
                                              recordActions: true, recordKeyboard: true)
            let session = CaptureSession(configuration: config, sink: sink,
                source: .inProcess(bundleIdentifier: bundle) { allowed })
            window.title = "Public"
            app.fixtureAXActive = false
            app.fixtureWindow = nil
            app.fixtureFocus = nil
            app.fixtureHit = window
            session.ownWindowGeometry = ({ rect }, { [entry] })
            try session.start(pollingInterval: nil)
            defer { try? session.stop(); secure.removeFromSuperview() }
            let mouseTap = try session.watchOwnMouse(window: window)
            if mode == "no element" {
                app.fixtureAXActive = true
                app.fixtureWindow = window
            }
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                mouseTap.event(type, try mouse(type, directed: true))
            }
            drain()
            try check("delayed \(mode) leaves a verified click with no command claim",
                      session.status.keyboard == .waitingForFocus && sink.last?.kind == "mouse.click")
            let stale = try session.ownKeyboard()
            if mode == "expired" { RunLoop.main.run(until: Date().addingTimeInterval(NSEvent.doubleClickInterval + 0.06)) }
            if mode == "paused" { session.pause(); session.resume() }
            if mode == "private" { window.title = "Private Window" }
            if mode == "secure" { window.contentView?.addSubview(secure) }
            if mode != "absent" && mode != "no element" {
                app.fixtureAXActive = true
                app.fixtureWindow = mode == "sibling" ? sibling.window : window
                app.fixtureFocus = app.fixtureWindow
            }
            item.text.string = "LateBlocked"
            stale(.keyDown, try commandValue(mode == "ordinary" ? kVK_ANSI_X : kVK_Tab))
            drain()
            let leak = try sink.contains("LateBlocked")
            try check("a click never stands in for command authorization on \(mode)",
                      !leak && !sink.events.contains { $0.kind.hasPrefix("keyboard.") })
            item.text.string = "Public"
        }
        // Model a handoff starting before AXFrontmost. Focus becomes
        // visible while the first click's tree is still being read.
        for mode in ["late hint", "during tree", "secure during tree", "other window during tree"] {
            let secure = NSSecureTextField(frame: item.button.frame)
            let sink = Sink()
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true,
                                              recordActions: true, recordKeyboard: true)
            let session = CaptureSession(configuration: config, sink: sink,
                source: .inProcess(bundleIdentifier: bundle) { allowed })
            window.title = "Public"
            app.fixtureAXActive = false
            app.fixtureWindow = nil
            app.fixtureFocus = nil
            app.fixtureHit = item.button.cell
            item.text.string = "PageBravo"
            session.ownWindowGeometry = ({rect}, { [entry] })
            try session.start(pollingInterval: nil)
            defer { try? session.stop(); secure.removeFromSuperview() }
            let source = try session.watchOwnMouse(window: window)
            try session.watchOwnActivation(window: window)
            var changed = false
            let tab = try commandValue(kVK_Tab)
            session.ownAXBatch = { [weak session] names, fields in
                if !changed, names.contains(kAXValueAttribute) {
                    changed = true
                    app.fixtureAXActive = true
                    app.fixtureWindow = mode == "other window during tree" ? sibling.window : window
                    app.fixtureFocus = app.fixtureWindow
                    if mode == "secure during tree" { window.contentView?.addSubview(secure) }
                    if mode != "late hint", let port = try? session?.ownKeyboard() { port(.keyDown, tab) }
                }
                return fields
            }
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                source.event(type, try mouse(type, directed: true))
            }
            drain()
            if mode == "late hint" { try session.ownKeyboard()(.keyDown, tab); drain() }
            let kinds = sink.events.map(\.kind)
            print("DURING \(mode) \(kinds) suppressed=\(sink.suppressed.count)")
            let approved = mode == "during tree" || mode == "late hint"
            try check("\(mode) keeps independent click and command proofs and vetoes the entire invalidated observation",
                      changed && kinds == (approved ? ["session.started", "mouse.click", "keyboard.shortcut"] : ["session.started"]))
        }
    }
}
