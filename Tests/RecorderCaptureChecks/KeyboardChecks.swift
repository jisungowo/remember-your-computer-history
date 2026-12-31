import AppKit
import ApplicationServices
import Carbon.HIToolbox
import RecorderCapture
import RecorderStore

/// The same replacement can be observed on either side of the settlement
/// timer, including when the selection is already set on a newly focused field.
/// Spec: capture.md 记录项
/// Mechanism: which side of the settlement timer a selection falls on.
@MainActor
func selectionOrderChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let view = fixture.text, window = fixture.window
        let allowed = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordKeyboard: true)
        for mode in ["early", "late", "unchanged", "switched", "gap"] {
            var access = allowed
            view.string = "A17"
            view.setSelectedRange(NSRange(location: 1, length: 2))
            let sink = Sink(), session = CaptureSession(configuration: config, sink: sink,
                source: .inProcess(bundleIdentifier: bundle, permissionProvider: { access }))
            try session.start(pollingInterval: nil)
            if mode == "switched" {
                app.fixtureFocus = fixture.button.cell
                try session.captureOwnAX(window: window)
                app.fixtureFocus = view
            }
            try session.captureOwnAX(window: window)
            try check("independent preselection before \(mode) observation",
                      sink.last?.kind == "selection.changed" && sink.last?.body["selection"]?["selectedText"] == .string("17"))
            if mode == "gap" {
                access = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: false)
                try session.captureOwnAX(window: window)
                try check("permission gap retires the old comparison", session.status.keyboard == .inputMonitoringDenied)
                access = allowed
                try session.captureOwnAX(window: window)
            }
            var prepared = false
            try session.watchOwnAXChanges(window: window, evidenceSampled: { _ in prepared = true },
                registrationFailure: { $0 == kAXSelectedTextChangedNotification ? .notificationUnsupported : nil })
            if mode == "unchanged" {
                view.setSelectedRange(NSRange(location: 2, length: 0))
            } else {
                view.insertText("Z", replacementRange: view.selectedRange())
                let deadline = Date().addingTimeInterval(1.6)
                while Date() < deadline && (mode == "early" ? !prepared : sink.last?.kind != "local.editor_value_changed") {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
                try check("actual AX evidence sampled on the intended side of settlement",
                          prepared && (sink.last?.kind == "local.editor_value_changed") == (mode != "early"))
            }
            try session.captureOwnAX(window: window)
            if mode == "early" { RunLoop.main.run(until: Date().addingTimeInterval(1.05)) }
            try session.stop()
            let states = sink.events.filter { $0.body["selection"] != nil }
            let clear = states.last
            print("SELECTION \(mode) kinds=\(states.map(\.kind)) context=\(clear?.body["localContext"]?.text ?? "-")")
            try check("the verified caret and actual control version are retained, \(mode)",
                      states.count == 2 && clear?.body["selection"]?["selectedRange"]?["location"] == .int(2) &&
                      clear?.body["selection"]?["selectedRange"]?["length"] == .int(0) &&
                      clear?.body["selection"]?["target"]?["value"] == .string(view.string))
            let linked = mode != "unchanged" && mode != "gap"
            try check("only a verified changed value explains this selection transition, \(mode)",
                      clear?.kind == (linked ? "local.selection_changed" : "selection.changed") &&
                      clear?.body["localContext"] == (linked ? .string("valueChange") : nil))
            try check("independent value stream unchanged, no keyboard event, \(mode)",
                      sink.events.filter { $0.kind == "local.editor_value_changed" }.count == (mode == "unchanged" ? 0 : 1) &&
                      !sink.events.contains { $0.kind.hasPrefix("keyboard.") })
        }
    }
}

// Construct in-memory command values. No native keyboard port or input dispatch.
/// Helper
func commandValue(_ key: Int, _ flags: CGEventFlags = [], pid: pid_t = getpid()) throws -> CGEvent {
    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: true) else {
        throw Failed(label: "missing in-memory command value")
    }
    event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
    event.flags = flags
    return event
}

private let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)

/// Spec: capture.md 记录项, 不记什么, 没记到或只记到一部分
/// Spec: runtime.md 权限
/// Mechanism: the options of the command line and the life of the keyboard port.
@MainActor
func selfKeyboardChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { fixture in
        let window = fixture.window
        let field = NSTextField(string: "Fixture 42")
        field.setAccessibilityLabel("Trial line")
        field.cell?.setAccessibilityLabel("Trial line")
        fixture.text.setAccessibilityLabel("Trial body")
        field.frame = NSRect(x: 0, y: 150, width: 150, height: 24)
        window.contentView?.addSubview(field)
        app.fixtureFocus = field.cell
        func drain(_ seconds: Double = 0.08) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        var access = granted
        @MainActor func make(_ sink: EventSink, content: Bool = true, keyboard: Bool = true,
                  actions: Bool = false, apps: Set<String> = [bundle]) throws -> CaptureSession {
            let config = CaptureConfiguration(bundleIdentifiers: apps, recordContent: content,
                                              recordActions: actions, excludedWindowTitlePatterns: ["excluded"],
                                              recordKeyboard: keyboard)
            let session = CaptureSession(configuration: config, sink: sink,
                source: .inProcess(bundleIdentifier: bundle, permissionProvider: { access }))
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            return session
        }
        @MainActor func inactive(_ session: CaptureSession) -> Bool { (try? session.ownKeyboard()) == nil }
        let legacy = try make(Sink(), keyboard: false, actions: true)
        try check("legacy content and actions opt in to no system keyboard source",
                  inactive(legacy) && legacy.status.keyboard == .off)
        try legacy.stop()
        let unselected = try make(Sink(), apps: [])
        try check("unselected app cannot arm keyboard callbacks", inactive(unselected) && unselected.status.eventCount == 1)
        try unselected.stop()
        access = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: false)
        let limited = try make(Sink())
        try check("missing Input Monitoring leaves AX running with separate keyboard degradation",
                  inactive(limited) && limited.status.keyboard == .inputMonitoringDenied &&
                  limited.status.state == .running && limited.status.eventCount == 2)
        access = granted
        try limited.captureOwnAX(window: window)
        try check("permission restoration arms only the hidden source",
                  !inactive(limited) && limited.status.keyboard == .listening && limited.mouseRegistration.pid == nil)
        try limited.stop()

        try receiverChecks(app, fixture, field: field, make: { try make($0, actions: true) })
        try titleCommandChecks(fixture, field: field, make: { try make($0) })
        let historic = Date().addingTimeInterval(-601)
        let tab = Sink()
        let across = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordKeyboard: true),
                                    sink: tab, source: .inProcess(bundleIdentifier: bundle, permissionProvider: { granted }))
        try across.start(at: historic, pollingInterval: nil)
        try across.captureOwnAX(window: window, at: historic)
        try across.ownKeyboard()(.keyDown, commandValue(kVK_Tab))
        drain()
        try check("a first Tab without a replay base in this UTC segment has an independent full tree",
                  tab.last?.kind == "keyboard.shortcut" && tab.last?.mode == "fullTree" &&
                  tab.last?.body["keyboard"]?["keyEquivalent"] == .string("tab"))
        try across.stop()

        try tabFrameChecks(app, fixture, make: { try make($0) })

        let records = try storedEvents { store in
            let session = try make(store)
            var port = try session.ownKeyboard()
            let count = session.status.eventCount
            port(.keyDown, try commandValue(kVK_Return, pid: 0))
            port(.keyDown, try commandValue(kVK_Return, pid: getpid() + 1))
            port(.keyUp, try commandValue(kVK_Return))
            drain()
            try check("wrong PID and key-up generate no events",
                      session.status.eventCount == count)
            let commands: [(Int, CGEventFlags)] = [
                (kVK_ANSI_K, [.maskCommand, .maskShift]), (kVK_Return, []), (kVK_Return, []),
                (kVK_Escape, []), (kVK_Tab, []), (kVK_LeftArrow, [.maskShift]),
                (kVK_RightArrow, []), (kVK_ANSI_A, [.maskCommand])
            ]
            for (key, flags) in commands {
                port(.keyDown, try commandValue(key, flags))
            }
            drain()
            try check("command sequence reaches the sink without mouse opt-in", session.status.eventCount == count + 8)
            port(.keyDown, try commandValue(kVK_Return))
            field.stringValue = ""
            drain()
            app.fixtureFocus = fixture.text
            fixture.text.string = "Qx"
            try session.captureOwnAX(window: window)
            port = try session.ownKeyboard()
            fixture.text.setMarkedText("x", selectedRange: NSRange(location: 1, length: 0),
                                       replacementRange: NSRange(location: 1, length: 1))
            port(.keyDown, try commandValue(kVK_Return))
            fixture.text.insertText("x", replacementRange: fixture.text.markedRange())
            drain()
            port(.keyDown, try commandValue(kVK_Return))
            fixture.text.insertText("\n", replacementRange: fixture.text.selectedRange())
            drain()
            try session.stop()
            return Date()
        }.flatMap(\.events)
        typealias Row = [String: Any]
        let events = records.filter { ($0["kind"] as? String)?.hasPrefix("keyboard.") == true }
        let payloads = events.compactMap { $0["keyboard"] as? Row }
        try check("strict segment readback gives exactly eleven command events", payloads.count == 11 && events.count == 11)
        func target(_ index: Int) -> [String: String] { payloads[index]["target"] as? [String: String] ?? [:] }
        try check("Command-Shift-K is uppercase with ordered modifiers and the actual single-line target",
                  payloads[0]["keyEquivalent"] as? String == "K" &&
                  payloads[0]["modifiers"] as? [String] == ["command", "shift"] &&
                  target(0)["role"] == "AXTextField" && target(0)["value"] == "Fixture 42" && events[0]["ax"] != nil)
        try check("unmodified single-line Returns label submit with no acceptance claim",
                  [1, 2, 8].allSatisfy { events[$0]["kind"] as? String == "keyboard.submit" && events[$0]["ax"] != nil &&
                    payloads[$0]["keyEquivalent"] as? String == "return" && payloads[$0]["modifiers"] == nil &&
                    Set(payloads[$0].keys) == ["keyEquivalent", "target"] })
        try check("only the cleared single-line submit omits the empty target value",
                  target(1)["value"] == "Fixture 42" && target(2)["value"] == "Fixture 42" && target(8)["value"] == nil)
        try check("Escape and Tab are unmodified shortcuts with separate AX policies",
                  [3, 4].allSatisfy { events[$0]["kind"] as? String == "keyboard.shortcut" && payloads[$0]["modifiers"] == nil } &&
                  payloads[3]["keyEquivalent"] as? String == "escape" && events[3]["ax"] != nil &&
                  payloads[4]["keyEquivalent"] as? String == "tab" && events[4]["ax"] == nil)
        try check("arrow shortcuts omit AX and Command-A keeps the lower-case equivalent and AX",
                  [5, 6].allSatisfy { events[$0]["ax"] == nil } &&
                  payloads[5]["keyEquivalent"] as? String == "left_arrow" &&
                  payloads[5]["modifiers"] as? [String] == ["shift"] &&
                  payloads[6]["keyEquivalent"] as? String == "right_arrow" &&
                  payloads[7]["keyEquivalent"] as? String == "a" && events[7]["ax"] != nil)
        try check("multi-line confirmation and newline are return shortcuts with the observed post-action values",
                  [9, 10].allSatisfy { events[$0]["kind"] as? String == "keyboard.shortcut" &&
                    payloads[$0]["keyEquivalent"] as? String == "return" && target($0)["role"] == "AXTextArea" } &&
                  target(9)["value"] == "Qx" && target(10)["value"] == "Qx\n" && events[10]["ax"] == nil)
        try check("tree-free Tab and ordinary newline reuse the native label without changing the other targets",
                  target(4)["title"] == "Trial line" && target(10)["title"] == "Trial body" &&
                  target(4)["description"] == "Trial line" && target(10)["description"] == "Trial body" &&
                  target(1)["title"] == nil && target(3)["title"] == nil)
        try check("every command belongs to the tested app and one window",
                  events.allSatisfy { ($0["app"] as? Row)?["processIdentifier"] as? Int32 == getpid() } &&
                  Set(events.compactMap { ($0["window"] as? Row)?["windowID"] as? Int64 }).count == 1)

        // No previously nonempty value. Do not turn a permanently empty
        // field into evidence of the clear observed in the preceding case.
        app.fixtureFocus = field.cell
        let empty = Sink(), emptySession = try make(empty)
        try emptySession.ownKeyboard()(.keyDown, commandValue(kVK_Return))
        drain()
        try check("an already empty field keeps its known empty value",
                  empty.last?.kind == "keyboard.submit" && empty.last?.body["keyboard"]?["target"]?["value"] == .string(""))
        try emptySession.stop()

        // Independent ordinary field. Neither the application nor its
        // editor sends a recorder-specific receipt. A key here is only an
        // opaque activity marker. The same notice alone has no attribution.
        field.stringValue = "Fixture 17"
        drain()
        let fast = try storedEvents { store in
            let session = try make(store)
            try session.watchOwnAXChanges(window: window)
            let port = try session.ownKeyboard()
            port(.keyDown, try commandValue(kVK_ANSI_4))
            port(.keyDown, try commandValue(kVK_ANSI_2))
            field.stringValue = "Fixture 42"
            port(.keyDown, try commandValue(kVK_Return))
            drain(1.25)
            field.stringValue = "Fixture 31"
            drain(1.25)
            try session.stop()
            return Date()
        }.flatMap(\.events)
        let numeric = fast.filter { $0["kind"] as? String == "local.editor_edit" }
        let submits = fast.filter { $0["kind"] as? String == "keyboard.submit" }
        let delta = numeric.first?["edit"] as? Row
        try check("ordinary field replacement survives Return before the first evidence timer",
                  numeric.count == 1 && delta?["source"] as? String == "axValueDelta" &&
                  delta?["text"] as? String == "42" && delta?["location"] as? Int == 8 &&
                  (numeric.first?["editor"] as? Row)?["value"] as? String == "Fixture 42" &&
                  submits.count == 1 && (submits.first?["keyboard"] as? Row)?["keyEquivalent"] as? String == "return")
        let unknown = fast.filter { $0["kind"] as? String == "local.editor_value_changed" }
        try check("an unaccompanied replacement in the very same field stays unattributed",
                  unknown.count == 1 && (unknown.first?["editor"] as? Row)?["value"] as? String == "Fixture 31")

        // A stock control, with no recorder callback or custom AX attribute.
        let ordinary = NSTextView(frame: fixture.text.frame)
        window.contentView?.addSubview(ordinary)
        app.fixtureFocus = ordinary
        ordinary.isRichText = false
        ordinary.string = "Q17"
        ordinary.setSelectedRange(NSRange(location: 1, length: 2))
        drain()
        let changes = try storedEvents { store in
            let session = try make(store)
            try session.watchOwnAXChanges(window: window)
            let port = try session.ownKeyboard()
            port(.keyDown, try commandValue(kVK_ANSI_N))
            port(.keyDown, try commandValue(kVK_ANSI_I))
            ordinary.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                                   replacementRange: ordinary.selectedRange())
            drain(1.25)
            port(.keyDown, try commandValue(kVK_Space))
            ordinary.insertText("你", replacementRange: ordinary.markedRange())
            drain(1.25)
            ordinary.insertText("xy", replacementRange: NSRange(location: 1, length: 1))
            drain(1.25)
            port(.keyDown, try commandValue(kVK_ANSI_N))
            ordinary.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                                   replacementRange: NSRange(location: 1, length: 2))
            port(.keyDown, try commandValue(kVK_Space))
            ordinary.insertText("你", replacementRange: ordinary.markedRange())
            drain(1.25)
            try session.stop()
            return Date()
        }.flatMap(\.events)
        let edits = changes.compactMap { $0["edit"] as? Row }
        let values = changes.compactMap { ($0["editor"] as? Row)?["value"] as? String }
        let fragments = changes.filter { $0["kind"] as? String == "keyboard.text_input" }.count
        print("HIDDEN mixed controls observations=\(values.count) localEdits=\(edits.count) inputEvents=\(fragments)")
        try check("real own AX preedit, confirmation, programmatic insert and burst preserve the four observed values",
                  values == ["Qni", "Q你", "Qxy", "Q你"] && edits.count == 3)
        try check("public marked range identifies preedit, a quick commit yields only the visible net edit",
                  edits.compactMap { $0["source"] as? String } == ["axMarkedText", "axValueDelta", "axValueDelta"] &&
                  edits.compactMap { $0["text"] as? String } == ["ni", "你", "你"] &&
                  edits.compactMap { $0["location"] as? Int } == [1, 1, 1] &&
                  edits.compactMap { $0["length"] as? Int } == [2, 1, 1] &&
                  edits.allSatisfy { $0["keyActivity"] as? Bool == true })
        try check("the separate xy change in the mixed run has no activity attribution",
                  changes.filter { $0["kind"] as? String == "local.editor_value_changed" }
                    .compactMap { ($0["editor"] as? Row)?["value"] as? String } == ["Qxy"])
        try check("independent preselection retained, replacement caret kept separately",
                  changes.filter { $0["kind"] as? String == "selection.changed" }.count == 1 &&
                  changes.filter { $0["localContext"] as? String == "valueChange" }.count == 1)

        // Independent negative control. No in-memory command or activity
        // marker is provided in this session. Read back the exact same
        // programmatic replacement as in the paired ordinary-control case.
        ordinary.string = "Q17"
        ordinary.setSelectedRange(NSRange(location: 1, length: 2))
        drain()
        let program = try storedEvents { store in
            let session = try make(store)
            try session.watchOwnAXChanges(window: window)
            ordinary.insertText("xy", replacementRange: ordinary.selectedRange())
            drain(1.2)
            try session.stop()
            return Date()
        }.flatMap(\.events)
        try check("zero-key programmatic insertion has exactly its own value and no keyboard event",
                  program.filter { $0["kind"] as? String == "local.editor_value_changed" }
                    .compactMap { ($0["editor"] as? Row)?["value"] as? String } == ["Qxy"] &&
                  !program.contains { ($0["kind"] as? String)?.hasPrefix("keyboard.") == true || $0["edit"] != nil })

        ordinary.string = "before"
        ordinary.setSelectedRange(NSRange(location: 2, length: 0))
        drain()
        let live = Sink(), session = try make(live)
        var notices = 0
        try session.watchOwnAXChanges(window: window, valueNoticed: { notices += 1 })
        var port = try session.ownKeyboard()
        let writes = session.status.eventCount
        ordinary.insertText("!", replacementRange: NSRange(location: 6, length: 0))
        drain(0.03)
        try check("the earlier edit delivered its own value notification", notices > 0)
        port(.keyDown, try commandValue(kVK_ANSI_X))
        drain(1.15)
        try check("keyboard activity arriving after the value notice cannot qualify the earlier change",
                  session.status.eventCount == writes + 1 && live.last?.kind == "local.editor_value_changed" &&
                  live.last?.body["editor"]?["value"] == .string("before!"))
        ordinary.setSelectedRange(NSRange(location: 2, length: 0))
        drain()
        port(.keyDown, try commandValue(kVK_LeftArrow, [.maskShift]))
        ordinary.setSelectedRange(NSRange(location: 1, length: 1))
        drain(0.36)
        try check("same-focus arrow and nonempty range are distinguishable facts",
                  live.last?.kind == "local.selection_changed" && live.last?.body["localContext"] == .string("keyboardNavigation") &&
                  live.last?.body["selection"]?["selectedText"] == .string("e"))
        port(.keyDown, try commandValue(kVK_RightArrow))
        ordinary.setSelectedRange(NSRange(location: 2, length: 0))
        drain(0.36)
        try check("same-focus arrow retains the resulting zero-length range",
                  live.last?.kind == "local.selection_changed" &&
                  live.last?.body["selection"]?["selectedRange"]?["length"] == .int(0))
        port(.keyDown, try commandValue(kVK_RightArrow))
        ordinary.setSelectedRange(NSRange(location: 3, length: 0))
        drain(0.36)
        try check("caret to caret navigation preserves the observed position without an original selection",
                  live.last?.kind == "local.selection_changed" &&
                  live.last?.body["selection"]?["selectedRange"]?["location"] == .int(3))
        port(.keyDown, try commandValue(kVK_ANSI_A, [.maskCommand]))
        drain()
        try check("Command-A alone does not claim the application selected anything",
                  live.last?.kind == "keyboard.shortcut" && live.last?.body["selection"] == nil)
        ordinary.setSelectedRange(NSRange(location: 0, length: 2))
        drain(0.36)
        try check("an independent later selection is not charged to the previous Command-A",
                  live.last?.kind == "selection.changed")
        ordinary.setSelectedRange(NSRange(location: 2, length: 0))
        drain(0.36)
        try check("standalone collapse of a selection remains a real observation",
                  live.last?.kind == "selection.changed" && live.last?.body["selection"]?["selectedRange"]?["length"] == .int(0))
        // Keep this callback isolation control on an unchanged screen.
        // A changed screen with the same stale port is checked separately.
        let visibleBeforePause = "before!"
        try check("pre-pause control value", ordinary.string == visibleBeforePause)
        let titleBeforePause = window.title
        let before = session.status.eventCount
        port(.keyDown, try commandValue(kVK_Escape))
        session.pause()
        ordinary.string = "paused-sentinel"
        port(.keyDown, try commandValue(kVK_Return))
        drain()
        try check("pause drops queued and subsequent commands", inactive(session) && session.status.eventCount == before)
        ordinary.string = visibleBeforePause
        session.resume()
        try session.captureOwnAX(window: window)
        port(.keyDown, try commandValue(kVK_Escape))
        drain()
        try check("old callbacks never rebind after resume", session.status.eventCount == before)
        port = try session.ownKeyboard()
        port(.tapDisabledByTimeout, try commandValue(kVK_Escape))
        try check("disabled command port is visible and retired",
                  session.status.keyboard == .registrationFailed && inactive(session))
        try session.captureOwnAX(window: window)
        port = try session.ownKeyboard()
        port(.keyDown, try commandValue(kVK_Escape))
        access = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: false)
        drain()
        try check("Input Monitoring loss while queued retires only keyboard capture",
                  session.status.keyboard == .inputMonitoringDenied && inactive(session) &&
                  session.status.state == .running && session.status.eventCount == before)
        access = granted
        try session.captureOwnAX(window: window)
        port = try session.ownKeyboard()
        access = CapturePermissions(accessibilityTrusted: true, secureInput: true, inputMonitoring: true)
        port(.keyDown, try commandValue(kVK_Escape))
        try check("secure input blocks the entire source before command interpretation",
                  inactive(session) && session.status.reason == .secureInputActive && session.status.eventCount == before)
        access = granted
        try session.captureOwnAX(window: window)
        port = try session.ownKeyboard()
        port(.keyDown, try commandValue(kVK_Escape))
        ordinary.string = "private-sentinel"
        window.title = "Private Browsing"
        drain()
        try check("private titles fail the final command review", inactive(session) && session.status.eventCount == before + 1 && live.last?.kind == "local.front_ended")
        window.title = titleBeforePause
        ordinary.string = visibleBeforePause
        try session.captureOwnAX(window: window)
        port = try session.ownKeyboard()
        port(.keyDown, try commandValue(kVK_Escape))
        let password = NSSecureTextField(string: "password-sentinel")
        window.contentView?.addSubview(password)
        drain()
        let leaked = try live.contains("sentinel")
        try check("new secure sibling cancels an in-flight command, no protected or paused value",
                  inactive(session) && session.status.eventCount == before + 2 && live.last?.kind == "window.changed" && !leaked)
        try session.stop()
        password.removeFromSuperview()
        ordinary.string = "content-off"
        let metadata = Sink(), off = try make(metadata, content: false)
        try off.ownKeyboard()(.keyDown, commandValue(kVK_Escape))
        drain()
        let contentLeak = try metadata.contains("content-off")
        try check("metadata-only mode has commands but no target value or body",
                  metadata.last?.kind == "keyboard.shortcut" && !contentLeak)
        try off.stop()
        try check("stop removes the command source", inactive(off) && off.status.keyboard == .off)
    }
}

/// Spec: capture.md 不记什么, 记录项
@MainActor
private func tabFrameChecks(_ app: FixtureApplication, _ fixture: Fixture,
                            make: (EventSink) throws -> CaptureSession) throws {
    let window = fixture.window, title = window.title, focus = app.fixtureFocus
    let line = NSTextField(labelWithString: "Panel Alpha")
    line.frame = NSRect(x: 194, y: 154, width: 160, height: 20)
    window.contentView?.addSubview(line)
    app.fixtureFocus = fixture.button.cell
    defer {
        line.removeFromSuperview()
        window.title = title
        app.fixtureFocus = focus
    }
    let rows = try storedEvents { store in
        let session = try make(store)
        let port = try session.ownKeyboard()
        for label in ["Panel Bravo", "Panel Delta", "Protected next state"] {
            if label == "Protected next state" { window.title = "Private Window" }
            line.stringValue = label
            port(.keyDown, try commandValue(kVK_Tab))
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        try session.stop()
        return Date()
    }.flatMap(\.events)
    let commands = rows.filter { $0["kind"] as? String == "keyboard.shortcut" }
    let modes = commands.map { ($0["ax"] as? [String: String])?["mode"] ?? "none" }
    print("TAB first and second frames=\(modes)")
    try check("a private title blocks further navigation without suppressing public commands", commands.count == 2)
    try check("an automatic window sample cannot substitute for either Tab interaction",
              modes.first == "fullTree" && modes.last != "none")
    try checkReplay("two Tab commands replay distinct sibling values against their real target", data: rows, script: #"""
    import json,sys
    sys.path.insert(0,sys.argv[1])
    from ax_decode import Replay
    rows=json.load(sys.stdin)
    assert 'Protected next state' not in str(rows)
    rows=rows[1:-1]
    assert [r['kind'] for r in rows]==['local.interface_snapshot','keyboard.shortcut','keyboard.shortcut','local.front_ended']
    assert len({(r['app']['processIdentifier'],r['window']['windowID']) for r in rows})==1
    replay=Replay()
    for i,(row,value) in enumerate(zip(rows,('Alpha','Bravo','Delta'))):
        tree=row['ax']
        if i:
            assert row['keyboard']['target']['role']=='AXButton' and row['keyboard']['keyEquivalent']=='tab'
        # ISO UTC through the first digit of minutes gives the bucket.
        same=i==2 and row['timestamp'][:15]==rows[1]['timestamp'][:15]
        assert tree['mode']==('diffFromPrevious' if same else 'fullTree')
        nodes=replay.feed((row['app']['processIdentifier'],row['window']['windowID']),tree)
        assert [v for v in ('Alpha','Bravo','Delta') if any('Panel '+v in node.body for node in nodes.values())]==[value]
    """#)
}

/// Spec: capture.md 记录项
@MainActor
private func receiverChecks(_ app: FixtureApplication, _ fixture: Fixture, field: NSTextField,
                            make: (Sink) throws -> CaptureSession) throws {
    let window = fixture.window, title = window.title, initial = field.stringValue
    defer {
        window.endEditing(for: nil)
        window.title = title
        field.stringValue = initial
        app.fixtureFocus = field.cell
        app.fixtureHit = nil
    }
    func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.11)) }
    for mode in ["fixed", "step", "burst"] {
        window.title = "Step 1"
        field.stringValue = "Fixture 17"
        try check("hidden Receiver begins with a field editor", window.makeFirstResponder(field))
        drain()
        let sink = Sink(), session = try make(sink)
        try session.watchOwnAXChanges(window: window)
        let mouse = try session.watchOwnMouse(window: window)
        var focusReads = 0
        session.ownAXBatch = { names, values in
            if names.first == kAXFocusedWindowAttribute { focusReads += 1 }
            return values
        }
        let values = ["Fixture 42", "Fixture 42", "Fixture 45", "Fixture 46"]
        for (i, key) in [kVK_Return, kVK_Return, kVK_Return, kVK_Escape].enumerated() {
            try session.ownKeyboard()(.keyDown, commandValue(key))
            // Keep the original field-only case and combine both title
            // variants with the window sender seen in the Receiver trial.
            if mode != "fixed" { app.fixtureFocus = window }
            window.endEditing(for: nil)
            if mode != "fixed" { window.title = "Step \(i + 2)" }
            field.stringValue = values[i]
            app.fixtureFocus = field.cell
            guard window.makeFirstResponder(field) else { throw Failed(label: "restore hidden Receiver focus") }
            if mode == "burst" {
                for delay in [6, 16, 30] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delay)) {
                        window.title = "Step \(i + 2) / \(delay)"
                    }
                }
            }
            drain()
        }
        app.fixtureHit = fixture.button.cell
        mouse.event(.leftMouseDown, try mouseValue(.leftMouseDown))
        mouse.event(.leftMouseUp, try mouseValue(.leftMouseUp))
        drain()
        let keys = sink.events.filter { $0.kind.hasPrefix("keyboard.") }
        let clicks = sink.events.filter { $0.kind == "mouse.click" }
        print("REFOCUS \(mode) commands=\(keys.count)/4 clicks=\(clicks.count) suppressed=\(sink.suppressed.count) focusReads=\(focusReads)")
        try check("same field after endEditing preserves all Receiver commands and click (\(mode))",
                  keys.map(\.kind) == ["keyboard.submit", "keyboard.submit", "keyboard.submit", "keyboard.shortcut"] &&
                  keys.last?.body["keyboard"]?["keyEquivalent"] == .string("escape") &&
                  clicks.count == 1 && sink.suppressed.isEmpty && !window.isVisible && !app.isActive)
        try check("Receiver commands use only the current field values (\(mode))",
                  keys.compactMap { $0.body["keyboard"]?["target"]?["value"]?.text } == values)
        try session.stop()
        window.endEditing(for: nil)
    }
    for veto in ["private", "excluded", "other control", "temporary focus loss", "secure field"] {
        window.title = "Public"
        field.stringValue = "Public fixture"
        app.fixtureFocus = field.cell
        guard window.makeFirstResponder(field) else { throw Failed(label: "restore negative fixture") }
        drain()
        let sink = Sink(), session = try make(sink)
        try session.watchOwnAXChanges(window: window)
        let old = try session.ownKeyboard()
        old(.keyDown, try commandValue(kVK_Return))
        window.endEditing(for: nil)
        switch veto {
        case "private", "excluded":
            window.title = veto == "private" ? "Private Browsing" : veto
            field.stringValue = "blocked-replacement"
        case "other control", "temporary focus loss":
            app.fixtureFocus = fixture.button.cell
            try session.captureOwnAX(window: window)
            if veto == "temporary focus loss" {
                app.fixtureFocus = field.cell
                try session.captureOwnAX(window: window)
                old(.keyDown, try commandValue(kVK_Escape))
            }
        default:
            field.cell?.setAccessibilitySubrole(.secureTextField)
            field.stringValue = "blocked-replacement"
        }
        _ = window.makeFirstResponder(veto == "other control" ? fixture.button : field)
        drain()
        let leak = try sink.contains("blocked-replacement")
        try check("queued command cannot cross \(veto) at endEditing",
                  !leak && !sink.events.contains { $0.kind.hasPrefix("keyboard.") })
        try session.stop()
        window.endEditing(for: nil)
        field.cell?.setAccessibilitySubrole(nil)
    }
}

/// Spec: capture.md 记录项, 不记什么
/// Mechanism: one more read after the title changed.
@MainActor
private func titleCommandChecks(_ fixture: Fixture, field: NSTextField,
                                make: (Sink) throws -> CaptureSession) throws {
    let window = fixture.window, initial = window.title, original = field.stringValue
    defer {
        fixture.text.onRead = nil
        window.title = initial
        field.stringValue = original
    }
    func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.11)) }
    field.stringValue = "Fixture 17"
    let sink = Sink(), session = try make(sink)
    let port = try session.ownKeyboard()
    let number = sink.last?.body["window"]?["windowID"]
    // Application-side updates on the next run-loop turn, followed by two
    // changes strictly inside AX sampling. No focus or window handle change.
    port(.keyDown, try commandValue(kVK_Return))
    DispatchQueue.main.async {
        window.title = "Step 2"
        field.stringValue = "Fixture 42"
    }
    drain()
    var early = 0
    session.ownAXBatch = { names, values in
        if names == [kAXTitleAttribute], early == 0 {
            early += 1
            window.title = "Step 3"
            field.stringValue = "next"
        }
        return values
    }
    port(.keyDown, try commandValue(kVK_Return))
    drain()
    session.ownAXBatch = nil
    var late = 0
    fixture.text.onRead = {
        fixture.text.onRead = nil
        late += 1
        window.title = "Step 4"
        field.stringValue = "final"
    }
    port(.keyDown, try commandValue(kVK_Return))
    drain()
    port(.keyDown, try commandValue(kVK_Escape))
    drain()
    fixture.text.onRead = nil
    let actions = sink.events.filter { $0.kind.hasPrefix("keyboard.") }
    print("DYNAMIC commands=\(actions.count)/4 early=\(early) late=\(late) suppressed=\(sink.suppressed.count)")
    try check("title changes do not consume a command or retire its verified focus",
              early == 1 && late == 1 && sink.suppressed.isEmpty && session.status.keyboard == .listening &&
              actions.map(\.kind) == ["keyboard.submit", "keyboard.submit", "keyboard.submit", "keyboard.shortcut"])
    try check("fresh frames keep the same ID and use only the revalidated public title and target",
              actions.allSatisfy { $0.body["window"]?["windowID"] == number } &&
              actions.compactMap { $0.body["window"]?["title"]?.text } == ["Step 2", "Step 3", "Step 4", "Step 4"] &&
              actions.compactMap { $0.body["keyboard"]?["target"]?["value"]?.text } == ["Fixture 42", "next", "final", "final"])
    try check("public-title retry never commits the discarded tree to the diff baseline",
              actions.prefix(3).allSatisfy { event in
                  guard let title = event.body["window"]?["title"]?.text else { return false }
                  return event.text?.contains(title) == true
              } && actions.last?.text == "no_change")
    try session.stop()
    for title in ["Private Browsing", "excluded"] {
        window.title = initial
        let denied = Sink(), guarded = try make(denied)
        fixture.text.onRead = {
            fixture.text.onRead = nil
            window.title = title
            field.stringValue = "blocked-during-read"
        }
        try guarded.ownKeyboard()(.keyDown, commandValue(kVK_Return))
        drain()
        let leaked = try denied.contains("blocked-during-read")
        try check("late private or excluded title prevents retry and command publication",
                  denied.suppressed.count == 1 && denied.events.count == 3 && denied.last?.kind == "local.front_ended" && !leaked)
        field.stringValue = original
        try guarded.stop()
    }
}
