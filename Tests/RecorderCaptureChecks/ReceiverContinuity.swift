import AppKit
import ApplicationServices
import Carbon.HIToolbox
import RecorderCapture

/// Independent evidence of the actual sender order on the hidden AX server.
/// This observer only compares handles. It never drives the capture session.
final class FocusTrace {
    let window: AXUIElement
    let control: AXUIElement
    let label: String
    var senders = [String]()
    init(window: AXUIElement, control: AXUIElement, label: String) {
        self.window = window
        self.control = control
        self.label = label
    }

    func observe() throws -> AXObserver {
        var observer: AXObserver?
        let code = AXObserverCreate(getpid(), { _, element, _, raw in
            guard let raw else { return }
            let trace = Unmanaged<FocusTrace>.fromOpaque(raw).takeUnretainedValue()
            trace.senders.append(element == trace.window ? "window" : element == trace.control ? trace.label : "other")
        }, &observer)
        guard code == .success, let observer,
              AXObserverAddNotification(observer, AXUIElementCreateApplication(getpid()),
                                        kAXFocusedUIElementChangedNotification as CFString,
                                        Unmanaged.passUnretained(self).toOpaque()) == .success else {
            throw Failed(label: "independent own-PID focus observer")
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        return observer
    }
}

/// Spec: capture.md 记录项
@MainActor
func receiverContinuity(_ app: FixtureApplication, recorderFirst: Bool) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window
        let field = NSTextField(string: "Fixture 17")
        field.frame = NSRect(x: 0, y: 150, width: 150, height: 24)
        window.contentView?.addSubview(field)
        func drain(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        @MainActor func refocus() throws {
            app.fixtureFocus = field.cell
            guard window.makeFirstResponder(field) else { throw Failed(label: "restore own field") }
        }
        try refocus()
        drain(0.09)
        let trace = try FocusTrace(window: ownElement(kAXFocusedWindowAttribute),
                                   control: ownElement(kAXFocusedUIElementAttribute), label: "field")
        let witness = try trace.observe()
        defer {
            CFRunLoopSourceInvalidate(AXObserverGetRunLoopSource(witness))
            withExtendedLifetime(trace) {}
            window.endEditing(for: nil)
        }
        let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                          excludedWindowTitlePatterns: ["excluded"], recordKeyboard: true)
        let sink = Sink()
        let session = CaptureSession(configuration: config, sink: sink,
                                     source: .inProcess(bundleIdentifier: bundle, permissionProvider: { granted }))
        try session.start(pollingInterval: nil)
        defer { try? session.stop() }
        let focus = kAXFocusedUIElementChangedNotification, value = kAXValueChangedNotification
        var results = [String: [Int32]]()
        if !recorderFirst { try session.captureOwnAX(window: window) }
        try session.watchOwnAXChanges(window: window, registrationFailure: { name in
            // Fail only the initial IPC attempts. The actual subscriptions,
            // notifications and later edits use AppKit and AXObserver.
            recorderFirst && (name == focus || name == value) && results[name] == nil ? .cannotComplete : nil
        }, registration: { name, status in results[name, default: []].append(status.rawValue) })
        if recorderFirst { try session.captureOwnAX(window: window) }
        let mouse = try session.watchOwnMouse(window: window)
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil }
        let values = ["Fixture 42", "Fixture 42", "Fixture 45", "Fixture 46"]
        guard let editor = field.currentEditor() as? NSTextView else { throw Failed(label: "hidden field editor") }
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count - 2, length: 2))
        try session.captureOwnAX(window: window)
        try check("the receiver preselects just its old suffix",
                  sink.last?.body["selection"]?["selectedText"] == .string("17"))
        // Opaque activity marker, unrelated to the programmatic replacement.
        try session.ownKeyboard()(.keyDown, commandValue(kVK_ANSI_X))
        editor.insertText("42", replacementRange: editor.selectedRange())
        trace.senders.removeAll()
        for (i, key) in [kVK_Return, kVK_Return, kVK_Return, kVK_Escape].enumerated() {
            try session.ownKeyboard()(.keyDown, commandValue(key))
            // During endEditing the host briefly reports the window. Before
            // servicing AX callbacks it has restored the same field editor.
            app.fixtureFocus = window
            window.endEditing(for: nil)
            field.stringValue = values[i]
            try refocus()
            if i != 1 {
                guard let active = field.currentEditor() as? NSTextView else { throw Failed(label: "refocused field") }
                active.setSelectedRange(NSRange(location: 0, length: active.string.utf16.count))
                try check("the receiver selects the whole replacement on step \(i + 1)",
                          active.string == values[i] &&
                          active.selectedRange() == NSRange(location: 0, length: values[i].utf16.count))
                if i == 0 {
                    try session.captureOwnAX(window: window)
                    try check("the first re-selection precedes the value evidence",
                              sink.last?.body["selection"]?["selectedText"] == .string(values[0]))
                }
            }
            drain(i == 1 ? 0.1 : 1.15)
        }
        mouse.event(.leftMouseDown, try mouseValue(.leftMouseDown))
        mouse.event(.leftMouseUp, try mouseValue(.leftMouseUp))
        drain(0.09)
        let commands = sink.events.filter { $0.kind == "keyboard.submit" || $0.kind == "keyboard.shortcut" }
        let edits = sink.events.filter { $0.kind.hasPrefix("local.editor_") }
        let clicks = sink.events.filter { $0.kind == "mouse.click" }
        let selections = sink.events.compactMap { $0.body["selection"]?["selectedText"]?.text }
        print("RESELECT edits=\(edits.map(\.kind))")
        print("REGISTER focus=\(results[focus] ?? []) value=\(results[value] ?? [])")
        print("RECEIVER senders=\(trace.senders.joined(separator: ",")) commands=\(commands.count)/4 edits=\(edits.count)/3 clicks=\(clicks.count) suppressed=\(sink.suppressed.count)")
        // The order and number of attempts are diagnostics, not a property
        // of the host. The regression is losing the subscription altogether.
        try check("both focus and value observers are active after startup",
                  [focus, value].allSatisfy { name in
                      guard let attempts = results[name], let last = attempts.last else { return false }
                      return (!recorderFirst || attempts.first == AXError.cannotComplete.rawValue) &&
                          (last == AXError.success.rawValue || last == AXError.notificationAlreadyRegistered.rawValue)
                  })
        try check("the hidden host really delivered four window-to-field focus pairs",
                  trace.senders == Array(repeating: ["window", "field"], count: 4).flatMap { $0 })
        try check("three same-field submits and Escape survive the window-sender sequence",
                  commands.map(\.kind) == ["keyboard.submit", "keyboard.submit", "keyboard.submit", "keyboard.shortcut"] &&
                  commands.map { $0.body["keyboard"]?["keyEquivalent"]?.text } == ["return", "return", "return", "escape"] &&
                  commands.map { $0.body["keyboard"]?["target"]?["value"]?.text } == values)
        try check("all three independent editor values survive the same commands",
                  edits.map { $0.body["editor"]?["value"]?.text } == [values[0], values[2], values[3]])
        try check("all three full selections are also observed after the real notifications arrive",
                  [0, 2, 3].allSatisfy { selections.contains(values[$0]) })
        try check("the first observed replacement keeps its suffix delta and the two program changes stay unattributed",
                  edits.map(\.kind) == ["local.editor_edit", "local.editor_value_changed", "local.editor_value_changed"] &&
                  edits.first?.body["edit"]?["source"] == .string("axValueDelta") &&
                  edits.first?.body["edit"]?["text"] == .string("42") &&
                  edits.first?.body["edit"]?["location"] == .int(8))
        try check("all seven observations retain their field and window, followed by the verified click",
                  (commands + edits).allSatisfy {
                      let target = $0.body["keyboard"]?["target"] ?? $0.body["editor"]
                      return target?["role"] == .string("AXTextField") &&
                          $0.body["window"]?["windowID"] == sink.events[1].body["window"]?["windowID"]
                  } && clicks.count == 1 && sink.suppressed.isEmpty)
        try session.stop()
        if recorderFirst {
            try retryLimits(window, config, granted)
        } else {
            try vetoWindowSender(app, fixture, field, config, granted)
        }
    }
}

/// Mechanism: how often a registration is tried again.
@MainActor
private func retryLimits(_ window: NSWindow, _ config: CaptureConfiguration, _ access: CapturePermissions) throws {
    let sink = Sink()
    let session = CaptureSession(configuration: config, sink: sink,
                                 source: .inProcess(bundleIdentifier: bundle, permissionProvider: { access }))
    try session.start(pollingInterval: nil)
    defer { try? session.stop() }
    let value = kAXValueChangedNotification, focus = kAXFocusedUIElementChangedNotification
    let unsupported = kAXLoadCompleteNotification
    var results = [String: [Int32]]()
    try session.watchOwnAXChanges(window: window, registrationFailure: { name in
        if name == value { return .cannotComplete }
        if name == unsupported { return .notificationUnsupported }
        if name == focus && (results[name]?.count ?? 0) < 2 { return .failure }
        return nil
    }, registration: { name, status in results[name, default: []].append(status.rawValue) })
    for _ in 0..<12 { try session.captureOwnAX(window: window) }
    print("RETRY persistent=\(results[value]?.count ?? 0) transient=\(results[focus]?.count ?? 0) unsupported=\(results[unsupported]?.count ?? 0)")
    // This separately checks the current retry budget rather than a spec requirement.
    try check("bounded transient retries keep successes and never retry an unsupported name",
              results[value] == Array(repeating: AXError.cannotComplete.rawValue, count: 4) &&
              results[focus] == [AXError.failure.rawValue, AXError.failure.rawValue, 0] &&
              results[unsupported] == [AXError.notificationUnsupported.rawValue] &&
              results["AXObserverCreate"] == [0])
    try check("persistent registration loss is visible without disabling the other sources",
              session.status.reason == .notificationUnavailable && session.status.state == .running &&
              session.status.keyboard == .listening && sink.suppressed.isEmpty)
    session.pause()
    session.resume()
    try session.watchOwnAXChanges(window: window, registration: { name, status in
        results[name, default: []].append(status.rawValue)
    })
    try session.captureOwnAX(window: window)
    try check("a renewed observation scope can subscribe again after exhaustion",
              results[value]?.last == 0 && results["AXObserverCreate"] == [0, 0] && session.status.reason == nil)

    // A run-loop call can end this scope and subscribe again for the
    // very same application. The first registration must not win on return.
    session.pause()
    session.resume()
    var first = [String](), renewed = [String]()
    try session.watchOwnAXChanges(window: window, registration: { [weak session] name, _ in
        first.append(name)
        guard name == "AXObserverCreate", let session else { return }
        session.pause()
        session.resume()
        try? session.watchOwnAXChanges(window: window, registration: { key, status in
            if status == .success { renewed.append(key) }
        })
    })
    try check("a superseded registration cannot replace its renewed scope",
              first == ["AXObserverCreate"] && renewed.contains(value) && renewed.contains(focus))
}

/// Spec: capture.md 不记什么, 排除
@MainActor
private func vetoWindowSender(_ app: FixtureApplication, _ fixture: Fixture, _ field: NSTextField,
                              _ config: CaptureConfiguration, _ access: CapturePermissions) throws {
    let window = fixture.window, other = Fixture()
    app.setAccessibilityWindows([window, other.window])
    defer { app.setAccessibilityWindows([window]) }
    for veto in ["window focus", "other control", "returned control", "other window", "private", "excluded", "secure"] {
        defer {
            field.cell?.setAccessibilitySubrole(nil)
            window.title = "Ordinary"
            app.fixtureWindow = window
            app.fixtureFocus = field.cell
            window.endEditing(for: nil)
            field.stringValue = "Fixture 17"
            _ = window.makeFirstResponder(field)
            RunLoop.main.run(until: Date().addingTimeInterval(0.06))
        }
        let sink = Sink()
        let session = CaptureSession(configuration: config, sink: sink,
                                     source: .inProcess(bundleIdentifier: bundle, permissionProvider: { access }))
        try session.start(pollingInterval: nil)
        defer { try? session.stop() }
        try session.captureOwnAX(window: window)
        try session.watchOwnAXChanges(window: window)
        try session.ownKeyboard()(.keyDown, commandValue(kVK_Return))
        // The brief excursion through a different control is a disqualifying
        // notice even when the original field is current on callback.
        app.fixtureFocus = veto == "returned control" ? fixture.button.cell : window
        window.endEditing(for: nil)
        switch veto {
        case "window focus": break
        case "other control": app.fixtureFocus = fixture.button.cell
        case "other window":
            app.fixtureWindow = other.window
            app.fixtureFocus = other.text
        default:
            app.fixtureFocus = field.cell
            if veto != "returned control" {
                if veto == "secure" { field.cell?.setAccessibilitySubrole(.secureTextField) }
                else { window.title = veto == "private" ? "Private Browsing" : veto }
                field.stringValue = "never-publish"
            }
            _ = window.makeFirstResponder(field)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
        let leaked = try sink.contains("never-publish")
        try check("the queued command is not rebound across \(veto)",
                  !leaked && !sink.events.contains { $0.kind.hasPrefix("keyboard.") })
    }
}
