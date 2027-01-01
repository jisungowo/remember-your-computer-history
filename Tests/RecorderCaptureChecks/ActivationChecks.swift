import AppKit
import ApplicationServices
import Carbon.HIToolbox
import RecorderCapture

/// Helper
@MainActor
func startActivation(_ session: CaptureSession, _ window: NSWindow) throws {
    try session.watchOwnActivation(window: window)
    try waitForActivation("the activation observer did not become ready") { session.ownActivationReady }
}

/// Helper
@MainActor
private func waitForActivation(_ name: String, until ready: () -> Bool) throws {
    let limit = ContinuousClock.now + .seconds(3)
    while !ready() {
        guard ContinuousClock.now < limit else { throw Failed(label: name) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.003))
    }
}

/// Deliver accessibility notifications, never input, from the hidden
/// application. Only our AX server reports a focused recipient.
/// Spec: capture.md 记哪些窗口, 记录项
/// Mechanism: commands taken by an application that is active only by its own account.
@MainActor
func activationChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { item in
        let window = item.window, rect = CGRect(x: 1, y: 3, width: 400, height: 210)
        let entry: NSDictionary = [kCGWindowOwnerPID as String: getpid(), kCGWindowNumber as String: 40,
                                    kCGWindowBounds as String: rect.dictionaryRepresentation]
        defer { app.fixtureAXActive = false; app.fixtureHit = nil }
        @MainActor func notify(_ name: String) {
            NSAccessibility.post(element: app, notification: NSAccessibility.Notification(rawValue: name))
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        }
        for mode in ["verified", "early", "no AX activation", "no key", "private", "secure", "ambiguous",
                     "different focus", "deactivated", "paused", "stopped", "wrong PID", "blocked page", "metadata"] {
            app.fixtureWindow = nil
            app.fixtureFocus = nil
            app.fixtureAXActive = false
            item.text.string = "Visible synthetic value"
            window.title = mode == "private" ? "Private Browsing" : "Public"
            let secure = NSSecureTextField(frame: item.button.frame)
            if mode == "secure" { window.contentView?.addSubview(secure) }
            let page = mode == "blocked page" ? Page(window) : nil
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: mode != "metadata",
                recordActions: mode == "early", recordKeyboard: true,
                allowedWebsiteHosts: page == nil ? nil : ["other.invalid"])
            let sink = Sink(), session = CaptureSession(configuration: config, sink: sink,
                source: .inProcess(bundleIdentifier: bundle) {
                    CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
                })
            session.ownWindowGeometry = ({ rect }, { mode == "ambiguous" ? [entry,entry] : [entry] })
            try session.start(pollingInterval: nil)
            defer { try? session.stop(); secure.removeFromSuperview(); page?.host.removeFromSuperview() }
            try startActivation(session, window)
            let mouse = mode == "early" ? try session.watchOwnMouse(window: window) : nil
            app.fixtureHit = window
            if let mouse {
                mouse.event(.leftMouseDown, try mouseValue(.leftMouseDown))
                RunLoop.main.run(until: Date().addingTimeInterval(0.04))
            }
            let prior = item.text.reads
            app.fixtureAXActive = mode != "no AX activation"
            if mode != "no key" { app.fixtureWindow = window; app.fixtureFocus = item.text }
            notify(mode == "early" ? kAXFocusedWindowChangedNotification : kAXApplicationActivatedNotification)
            try check("\(mode) activation alone stores nothing and reads no value",
                      sink.events.count == 1 && sink.suppressed.isEmpty && item.text.reads == prior)
            let route = try? session.ownKeyboard()
            if ["no AX activation", "no key", "private", "secure", "ambiguous", "blocked page"].contains(mode) {
                try check("\(mode) cannot authorize command reception", route == nil)
                continue
            }
            guard let route else { throw Failed(label: "\(mode) missing verified activation route") }
            route(.keyDown, try commandValue(kVK_ANSI_X))
            let pid = mode == "wrong PID" ? getpid() + 1 : getpid()
            route(.keyDown, try commandValue(kVK_Return, pid: pid))
            if mode == "different focus" { app.fixtureFocus = item.button.cell }
            if mode == "deactivated" { app.fixtureAXActive = false; notify(kAXApplicationDeactivatedNotification) }
            if mode == "paused" { session.pause(); session.resume() }
            if mode == "stopped" { try session.stop() }
            RunLoop.main.run(until: Date().addingTimeInterval(0.09))
            let commands = sink.events.filter { $0.kind.hasPrefix("keyboard.") }
            let allowed = ["early","verified","metadata"].contains(mode)
            let leaked = try sink.contains("Visible synthetic value")
            try check("\(mode) authorizes only the verified multiline Return on its own field",
                      commands.count == (allowed ? 1 : 0) && leaked == (allowed && mode != "metadata") &&
                      commands.allSatisfy { $0.kind == "keyboard.shortcut" && $0.body["window"]?["windowID"] == .int(40) &&
                          $0.body["keyboard"]?["keyEquivalent"] == .string("return") &&
                          $0.body["keyboard"]?["target"]?["role"] == .string("AXTextArea") } &&
                      !sink.events.contains { $0.kind.hasPrefix("local.") || $0.kind == "window.changed" })
            if let mouse {
                mouse.event(.leftMouseUp, try mouseValue(.leftMouseUp))
                RunLoop.main.run(until: Date().addingTimeInterval(0.08))
                try check("independent command can precede a completed click", sink.last?.kind == "mouse.click")
            }
        }
        for mode in ["before up", "before focus", "wrong up", "no focus", "privacy", "escape", "typing",
                     "wrong PID", "moved", "secure sibling", "no release", "pause"] {
            app.fixtureWindow = nil
            app.fixtureFocus = nil
            app.fixtureAXActive = false
            app.fixtureHit = window
            window.title = "Public"
            item.text.string = "PageBravo"
            let secure = NSSecureTextField(frame: item.button.frame)
            let sink = Sink()
            let session = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: true,
                recordActions: true, recordKeyboard: true), sink: sink, source: .inProcess(bundleIdentifier: bundle) {
                    CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
                })
            session.ownWindowGeometry = ({ rect }, { [entry] })
            try session.start(pollingInterval: nil)
            defer { try? session.stop(); secure.removeFromSuperview() }
            let mouse = try session.watchOwnMouse(window: window)
            try startActivation(session, window)
            let point = CGPoint(x: rect.midX, y: rect.minY + 4)
            let down = try mouseValue(.leftMouseDown, at: point), up = try mouseValue(.leftMouseUp, at: point)
            for event in [down, up] { event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: 40) }
            up.setIntegerValueField(.mouseEventNumber, value: 71)
            up.timestamp = down.timestamp + 4_000
            mouse.event(.leftMouseDown, down)
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
            let route = try? session.ownKeyboard()
            let pid = mode == "wrong PID" ? getpid() + 1 : getpid()
            let key = mode == "escape" ? kVK_Escape : (mode == "typing" ? kVK_ANSI_X : kVK_Tab)
            try route?(.keyDown, commandValue(key, pid: pid))
            try check("\(mode) no assertion of click or command at press", sink.events.map(\.kind) == ["session.started"])
            if mode == "wrong up" { up.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: 42) }
            if mode == "privacy" { window.title = "Private browsing" }
            if mode == "secure sibling" { window.contentView?.addSubview(secure) }
            if mode == "pause" { session.pause(); session.resume() }
            if mode == "moved" { mouse.event(.leftMouseDragged, try mouseValue(.leftMouseDragged, at: point)) }
            if mode != "no release" { mouse.event(.leftMouseUp, up) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.06))
            if mode != "no focus" {
                app.fixtureAXActive = true
                app.fixtureWindow = window
                app.fixtureFocus = window
                if mode == "before up" || mode == "escape" {
                    notify(kAXFocusedWindowChangedNotification)
                } else { notify(kAXApplicationActivatedNotification) }
            }
            let keys = sink.events.compactMap { $0.body["keyboard"]?["keyEquivalent"]?.text }
            let clicks = sink.events.filter { $0.kind == "mouse.click" }
            let shouldKeep = ["before up", "before focus", "escape"].contains(mode)
            try check("\(mode) discards unresolved commands and retains verified actions exactly once",
                      keys == (shouldKeep ? [mode == "escape" ? "escape" : "tab"] : []) &&
                      (!shouldKeep || (clicks.count == 1 && clicks[0].text?.contains("PageBravo") == true)) &&
                      !sink.events.contains { $0.kind.hasPrefix("local.editor") })
        }

        // Deliberately hold a subscription open. The main loop must be
        // free to poll again, pause or stop before the other side answers.
        for mode in ["repeat", "pause", "stop", "replacement", "focus during registration", "permission lost"] {
            app.fixtureWindow = nil
            app.fixtureFocus = nil
            app.fixtureAXActive = false
            window.title = "Public"
            let sink = Sink()
            var allowed = true
            let session = CaptureSession(configuration: .init(bundleIdentifiers:[bundle], recordContent:true, recordKeyboard:true),
                                         sink:sink, source:.inProcess(bundleIdentifier:bundle) {
                CapturePermissions(accessibilityTrusted:allowed, secureInput:false, inputMonitoring:true)
            })
            session.ownWindowGeometry = ({ rect }, { [entry] })
            try session.start(pollingInterval:nil)
            defer { try? session.stop() }
            let entered = DispatchSemaphore(value:0), release = DispatchSemaphore(value:0)
            let finished = DispatchSemaphore(value:0), duplicate = DispatchSemaphore(value:0)
            defer { release.signal() }
            try session.watchOwnActivation(window:window) {
                entered.signal()
                if !Thread.isMainThread { _ = release.wait(timeout:.now() + 5) }
                finished.signal()
            }
            try waitForActivation("registration did not start") { entered.wait(timeout:.now()) == .success }
            try check("the UI remains available during registration",
                      !session.ownActivationReady && finished.wait(timeout:.now()) == .timedOut)
            try session.watchOwnActivation(window:window) { duplicate.signal() }
            allowed = mode != "permission lost"
            let early = mode == "focus during registration" || !allowed
            let active = early || mode == "repeat" || mode == "replacement"
            if mode == "pause" || mode == "replacement" { session.pause(); session.resume() }
            if mode == "stop" { try session.stop() }
            if mode == "replacement" { try startActivation(session, window) }
            let prior = item.text.reads
            app.fixtureAXActive = true
            app.fixtureWindow = window
            app.fixtureFocus = item.text
            if early { notify(kAXApplicationActivatedNotification) }
            release.signal()
            try waitForActivation("registration did not return") { finished.wait(timeout:.now()) == .success }
            if active { try waitForActivation("missing activation watch") { session.ownActivationReady } }
            if early { settle(0.08) } else { notify(kAXApplicationActivatedNotification) }
            let command = try? session.ownKeyboard()
            try check("\(mode) keeps at most one current observer and never revives a retired one",
                      duplicate.wait(timeout:.now()) == .timedOut && session.ownActivationReady == active &&
                      (command != nil) == (active && allowed) && !sink.events.contains { $0.kind.hasPrefix("keyboard.") } &&
                      item.text.reads == prior)
            if early && allowed {
                try command?(.keyDown, commandValue(kVK_Return))
                settle(0.1)
                try check("the first verified command after a slow registration is received exactly once",
                          sink.rows("keyboard.shortcut").map { $0.body["keyboard"]?["keyEquivalent"] } == [.string("return")])
            }
        }
    }
}
