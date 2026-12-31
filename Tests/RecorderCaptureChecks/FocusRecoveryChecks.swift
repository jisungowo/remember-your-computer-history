import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

private let focusKeys = [kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute, kAXFrontmostAttribute]
private let confirmationKeys = [kAXFocusedWindowAttribute, kAXFrontmostAttribute]

/// Helper
private func slot(_ code: Int32) throws -> AXValue {
    var raw = code
    guard let value = AXValueCreate(.axError, &raw) else { throw Failed(label: "construct AX error") }
    return value
}

/// Helper
private func waitForAX(_ seconds: Double) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

/// A valid window is already on disk when the editor joins its AX tree.
/// Unlike the torn-frame checks below there is no failed read to retry.
/// Spec: capture.md 记录项
@MainActor
func initialEditorChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let window = item.window, view = item.text
        let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
        @MainActor func shell() {
            app.fixtureFocus = item.button.cell
            view.removeFromSuperview()
            view.string = "AB"
            view.setSelectedRange(NSRange(location: 1, length: 0))
        }
        @MainActor func attach() {
            window.contentView?.addSubview(view)
            app.fixtureFocus = view
        }
        let header = NSTextField(string: "HeaderOnly")
        header.frame = NSRect(x: 0, y: 130, width: 160, height: 30)
        for (keyboard, withHeader) in [(true, true), (true, false), (false, true)] {
            shell()
            if withHeader {
                window.contentView?.addSubview(header)
                app.fixtureFocus = header.cell
            }
            defer { header.removeFromSuperview() }
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true,
                                              recordKeyboard: keyboard)
            var notices = 0
            let events = try storedEvents { store in
                let session = CaptureSession(configuration: config, sink: store,
                    source: .inProcess(bundleIdentifier: bundle, permissionProvider: { granted }))
                try session.start(pollingInterval: nil)
                try session.captureOwnAX(window: window)
                attach()
                try session.captureOwnAX(window: window)
                for _ in 0..<3 { try session.captureOwnAX(window: window) }
                try session.watchOwnAXChanges(window: window, valueNoticed: { notices += 1 })
                view.insertText("xy", replacementRange: view.selectedRange())
                waitForAX(1.15)
                view.setSelectedRange(NSRange(location: 1, length: 2))
                waitForAX(0.12)
                try session.stop()
                return Date()
            }.flatMap(\.events)
            let kinds = events.compactMap { $0["kind"] as? String }
            let values = events.compactMap { ($0["editor"] as? [String: String])?["value"] }
            let trees = events.compactMap { $0["ax"] as? [String: String] }
            let ids = events.compactMap { ($0["window"] as? [String: Any])?["windowID"] as? Int64 }
            print("INITIAL keyboard=\(keyboard) header=\(withHeader) kinds=\(kinds) values=\(values) notices=\(notices)")
            try check("initial tree excludes the late editor and remains the only window edge",
                      trees.count == 1 && trees[0]["mode"] == "fullTree" && trees[0]["text"]?.contains("AB") == false &&
                      trees[0]["text"]?.contains("HeaderOnly") == withHeader &&
                      Set(ids).count == 1 && kinds.filter { $0 == "local.interface_snapshot" }.count == 1)
            try check("first focused value once before the independent change, keyboard=\(keyboard)",
                      values == ["AB", "AxyB"] && notices > 0 &&
                      events.compactMap { ($0["editor"] as? [String: String])?["role"] } == ["AXTextArea", "AXTextArea"] &&
                      kinds == ["session.started", "local.interface_snapshot", "local.editor_snapshot",
                                "local.editor_value_changed", "selection.changed", "session.ended"])
            let selection = events[4]["selection"] as? [String: Any]
            try check("the snapshot does not claim an edit, input or selection",
                      events[2]["edit"] == nil && events[2]["keyboard"] == nil && events[2]["selection"] == nil &&
                      selection?["selectedText"] as? String == "xy" &&
                      (selection?["target"] as? [String: String])?["value"] == "AxyB")
        }
        // The second field has the same role, value and no unique label.
        // Only the actual AX identities separate these controls.
        shell()
        let match = NSTextField(string: "HeaderOnly"), sink = Sink(), session = local(sink)
        match.frame = NSRect(x: 0, y: 72, width: 160, height: 30)
        window.contentView?.addSubview(header)
        app.fixtureFocus = header.cell
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: window)
        window.contentView?.addSubview(match)
        for field in [match, header, match] {
            app.fixtureFocus = field.cell
            try session.captureOwnAX(window: window)
        }
        try session.stop()
        try check("two identically described fields use their own AX identities, refocus writes nothing",
                  sink.events.map(\.kind) == ["session.started", "local.interface_snapshot", "local.editor_snapshot", "session.ended"] &&
                  sink.events[1].text?.contains("HeaderOnly") == true &&
                  sink.events[2].body["editor"]?["value"] == .string("HeaderOnly") &&
                  sink.events[2].body["editor"]?["role"] == .string("AXTextField"))
        match.removeFromSuperview()
        header.removeFromSuperview()

        // The first observation of the page may also see the header's
        // selection disappear. There may be no second poll before editing.
        shell()
        let top = NSTextView(frame: header.frame)
        top.string = "HeaderOnly"
        top.setAccessibilityIdentifier("trial.header")
        top.setSelectedRange(NSRange(location: 0, length: 10))
        window.contentView?.addSubview(top)
        app.fixtureFocus = top
        let switched = Sink()
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordKeyboard: true)
        let moving = CaptureSession(configuration: config, sink: switched,
                                    source: .inProcess(bundleIdentifier: bundle, permissionProvider: { granted }))
        try moving.start(pollingInterval: nil)
        try moving.captureOwnAX(window: window)
        try check("the independent header has a recorded selection before the page attaches",
                  switched.last?.body["selection"]?["selectedText"] == .string("HeaderOnly"))
        attach()
        try moving.captureOwnAX(window: window)
        try check("page value persists on that first read despite the old selection, without another poll",
                  switched.events.count == 4 && switched.last?.kind == "local.editor_snapshot" &&
                  switched.last?.body["editor"]?["value"] == .string("AB") &&
                  switched.last?.body["editor"]?["identifier"] != .string("trial.header") &&
                  switched.last?.body["window"]?["url"] == nil)
        try moving.stop()
        top.removeFromSuperview()

        // A real change can beat the poll that would discover the field.
        // A sample while its evidence is pending must not re-prime it.
        shell()
        let changed = Sink(), early = local(changed)
        var sampled = false
        try early.start(pollingInterval: nil)
        try early.captureOwnAX(window: window)
        attach()
        try early.watchOwnAXChanges(window: window, evidenceSampled: { _ in sampled = true })
        view.insertText("xy", replacementRange: view.selectedRange())
        let deadline = Date().addingTimeInterval(0.5)
        while !sampled && Date() < deadline { waitForAX(0.01) }
        try early.captureOwnAX(window: window)
        waitForAX(1.05)
        try early.captureOwnAX(window: window)
        try early.stop()
        try check("a verified edit before first focus polling survives once with no invented initial state",
                  sampled && changed.events.map(\.kind) ==
                  ["session.started", "local.interface_snapshot", "local.editor_value_changed", "session.ended"] &&
                  changed.events[2].body["editor"]?["value"] == .string("AxyB"))
        for mode in ["ready", "metadata", "selection", "pause", "private", "secure"] {
            shell()
            let sink = Sink(), session = local(sink, content: mode != "metadata")
            if mode == "ready" { window.contentView?.addSubview(view) }
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            if mode == "pause" { session.pause() }
            attach()
            let secure = NSSecureTextField(frame: .zero)
            if mode == "secure" { window.contentView?.addSubview(secure) }
            if mode == "private" { window.title = "Private Browsing" }
            if mode == "selection" { view.setSelectedRange(NSRange(location: 0, length: 1)) }
            if mode == "pause" {
                // Attachment while paused cannot establish editor evidence.
                // Only the text still visible after resume may enter a screen.
                try session.captureOwnAX(window: window)
                try check("no reads of a newly attached paused editor enter history", sink.events.count == 2)
                view.string = "Visible after attachment"
                session.resume()
            }
            try session.captureOwnAX(window: window)
            try session.stop()
            if mode == "pause" {
                try check("only a new full screen carries the visible attached value",
                          sink.events.map(\.kind) == ["session.started", "local.interface_snapshot", "local.interface_snapshot", "session.ended"] &&
                          sink.events[2].mode == "fullTree" && sink.events[2].text?.contains("Visible after attachment") == true)
            }
            let present = try sink.contains("AB")
            try check("no snapshot on \(mode), persistence matches actual coverage and privacy",
                      !sink.events.contains { $0.kind == "local.editor_snapshot" } &&
                      present == (mode == "ready" || mode == "selection"))
            window.title = "Hidden self check"
            secure.removeFromSuperview()
        }
    }
}

/// Same value and selection sequence as the offline form, driven by a
/// hidden NSTextView. No DOM, submission, or cross-process delivery claims.
/// Spec: capture.md 记录项
@MainActor
func formSequenceChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let view = item.text, exceptional = try slot(-25238)
        let long = "A" + String(repeating: "x", count: 998) + "😺" + String(repeating: "y", count: 199) + "ZB"
        let edits = [1: "AxyB", 3: "A😺B", 4: "AB", 5: "AxyB", 9: "", 10: "AB", 12: long]
        var recovered = 0, notices = 0, offsets = [Int]()
        let records = try storedEvents { store in
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true)
            let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
            session.ownAXBatch = { names, values in
                if names == confirmationKeys { recovered += 1 }
                guard names == focusKeys else { return values }
                var changed = values
                changed[1] = exceptional
                return changed
            }
            view.string = "AB"
            view.setSelectedRange(NSRange(location: 1, length: 0))
            try session.start(pollingInterval: nil)
            try session.watchOwnAXChanges(window: item.window, valueNoticed: { notices += 1 })
            view.onRead = { view.onRead = nil; app.fixtureFocus = item.button.cell }
            try session.captureOwnAX(window: item.window)
            app.fixtureFocus = view
            waitForAX(1.25)
            offsets.append(session.status.eventCount)
            for step in 0..<13 {
                if let change = edits[step] {
                    view.insertText(change, replacementRange: NSRange(location: 0, length: view.string.utf16.count))
                    view.setSelectedRange(NSRange(location: min(1, change.utf16.count), length: 0))
                } else if step == 2 {
                    view.setSelectedRange(NSRange(location: 1, length: 2))
                } else if step == 6 {
                    view.setSelectedRange(NSRange(location: 3, length: 0))
                }
                waitForAX(1.55)
                offsets.append(session.status.eventCount)
            }
            try session.stop()
            guard session.status.suppressedEventCount == 0 else { throw Failed(label: "unexpected form suppression") }
            return Date()
        }.flatMap(\.events)
        guard let end = offsets.last, records.count == end + 1 else { throw Failed(label: "incomplete form archive") }
        let initial = records.prefix(offsets[0]).compactMap { $0["ax"] as? [String: String] }
        try check("cold start has AB before the first form operation",
                  offsets[0] == 2 && initial.count == 1 && initial[0]["mode"] == "fullTree" &&
                  initial[0]["text"]?.contains(" AB") == true)
        var versions = 0
        for step in 0..<13 {
            let events = records[offsets[step]..<offsets[step + 1]]
            let selection = events.first?["selection"] as? [String: Any]
            let target = selection?["target"] as? [String: String]
            let range = selection?["selectedRange"] as? [String: Int]
            if step == 2 {
                try check("xy selection at 1+2 carries AxyB",
                          events.count == 1 && events.first?["kind"] as? String == "selection.changed" &&
                          selection?["selectedText"] as? String == "xy" && range == ["location": 1, "length": 2] &&
                          target?["value"] == "AxyB")
            } else if let change = edits[step] {
                let editor = events.last?["editor"] as? [String: String]
                try check("stored editor version \(versions + 1) exact UTF-16 length \(change.utf16.count) once",
                          events.count == (step == 3 ? 2 : 1) && events.last?["kind"] as? String == "local.editor_value_changed" &&
                          editor?["value"]?.utf8.elementsEqual(change.utf8) == true)
                if step == 3 {
                    try check("emoji replacement also survives in the selection clear target",
                              events.first?["kind"] as? String == "selection.changed" && range?["length"] == 0 &&
                              target?["value"]?.utf8.elementsEqual(change.utf8) == true)
                }
                versions += 1
            } else if !events.isEmpty {
                throw Failed(label: "unexpected event in unchanged form step \(step)")
            }
        }
        let count = records.filter { $0["kind"] as? String == "local.editor_value_changed" }.count
        print("FORM AppKit steps=13 confirmations=\(recovered) notices=\(notices) edits=\(count) versions=\(versions)")
        try check("seven ordered changes including 1202 UTF-16 units without duplicate editor events",
                  versions == 7 && long.utf16.count == 1202 && count == 7 && notices >= 7 && recovered > 7)
    }
}

/// Corrupt an individual slot of the hidden process's real AX batch. The
/// single read and all ownership, privacy and focus checks stay live.
/// Spec: capture.md 不记什么, 没记到或只记到一部分
/// Mechanism: one more read of a single slot that failed.
@MainActor
func focusRecoveryChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { a in
        let error = try slot(-25238)
        let sink = Sink(), session = local(sink)
        var batches = 0, confirmations = 0
        session.ownAXBatch = { names, items in
            if names == confirmationKeys { confirmations += 1 }
            guard names == focusKeys else { return items }
            batches += 1
            var result = items
            result[1] = error
            return result
        }
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: a.window)
        print("FOCUS injected_slots=\(batches) live_confirmations=\(confirmations) state=\(session.status.state.rawValue)")
        try check("one real own-PID single read per exceptional focus slot with window revalidation",
                  batches >= 2 && confirmations == batches && sink.suppressed.isEmpty &&
                  sink.last?.kind == "local.interface_snapshot" && sink.last?.text?.contains("sample-v1") == true)
        try session.stop()

        @MainActor func reject(_ label: String, _ mutate: @escaping ([String], inout [AnyObject]) -> Void) throws {
            let denied = Sink(), test = local(denied)
            test.ownWindowGeometry = (nil, { nil })
            var calls = 0
            test.ownAXBatch = { names, items in
                var result = items
                if names == focusKeys { calls += 1 }
                mutate(names, &result)
                return result
            }
            try test.start(pollingInterval: nil)
            try test.captureOwnAX(window: a.window)
            try check(label, calls > 0 && denied.events.count == 1 && denied.suppressed.count == 1)
            try test.stop()
        }
        for code: Int32 in [0, -25200, -25211, -25237, -25239] {
            let invalid = try slot(code)
            try reject("wrapped \(code) is neither success nor absent focus") { names, data in
                if names == focusKeys { data[1] = invalid }
            }
        }
        for key in [kAXFocusedWindowAttribute, kAXFrontmostAttribute, kAXChildrenAttribute,
                    kAXValueAttribute, kAXSelectedTextRangeAttribute, kAXDescriptionAttribute, kAXEnabledAttribute] {
            try reject("no -25238 exception for \(key)") { names, data in
                if let index = names.firstIndex(of: key) { data[index] = error }
            }
        }
        try geometryFailureChecks(app, a)
        try reject("a recovered focus must have an independently verified role") { names, data in
            if names == focusKeys { data[1] = error }
            if names == [kAXWindowAttribute, kAXRoleAttribute, kAXSubroleAttribute] { data[1] = NSNull() }
        }
        try reject("short application batch fails") { names, data in
            if names == focusKeys { data.removeLast() }
        }
        try reject("numeric flag cannot authorize recovery") { names, data in
            if names == focusKeys { data[1] = error; data[2] = NSNumber(value: 1 as Int) }
        }
        try reject("missing window cannot authorize recovery") { names, data in
            if names == focusKeys { data[0] = NSNull(); data[1] = error }
        }
        try reject("a failed recheck cannot confirm the recovered handle") { names, data in
            if names == focusKeys { data[1] = error }
            if names == confirmationKeys { data[0] = error }
        }
        let failFocus: ([String], inout [AnyObject]) -> Void = { names, data in
            if names == focusKeys { data[1] = error }
        }
        app.fixtureFocus = nil
        try reject("a single read with no focused element fails closed", failFocus)
        let b = Fixture("Other hidden window", deferCreation: false)
        app.setAccessibilityWindows([a.window, b.window])
        app.fixtureFocus = b.text
        try reject("same PID in a different AXWindow cannot supply focus", failFocus)
        try check("foreign window's value was never read", b.text.reads == 0 && !b.window.isVisible)
        app.fixtureFocus = a.text
        app.setAccessibilityWindows([a.window])
        a.text.setAccessibilitySubrole(.secureTextField)
        let before = a.text.reads
        try reject("the single-read route rejects secure controls", failFocus)
        try check("secure control value was never requested", a.text.reads == before)
        a.text.setAccessibilitySubrole(nil)
        try coldFrameChecks(app, a)
    }
}

/// Spec: capture.md 没记到或只记到一部分
/// Mechanism: the number that stands in for a window without geometry.
@MainActor
private func geometryFailureChecks(_ app: FixtureApplication, _ item: Fixture) throws {
    let missing = try slot(-25238), denied = try slot(AXError.apiDisabled.rawValue)
    for delayed in [false, true] {
        let path = delayed ? "window retry" : "first action"
        for revoke in [false, true] {
            let sink = Sink(), session = local(sink)
            session.ownWindowGeometry = (nil, { nil })
            var probes = 0
            session.ownAXBatch = { names, values in
                guard names == [kAXPositionAttribute, kAXSizeAttribute] else { return values }
                probes += 1
                if revoke && (!delayed || probes > 1) { return [missing, denied] }
                var changed = values
                changed[probes % 2 == 1 ? 0 : 1] = missing
                return changed
            }
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: item.window, action: delayed ? nil : .click())
            if delayed { waitForAX(0.38) }
            try check("\(path) exercised AX geometry, revoke=\(revoke)", delayed ? probes > 1 : probes == 1)
            if revoke {
                try check("\(path) missing position cannot hide revoked access in size",
                          sink.events.count == 1 && session.status.reason == .accessibilityDenied)
            } else {
                guard let first = sink.events.dropFirst().first,
                      case let .int(id) = first.body["window"]?["windowID"] else { throw Failed(label: path) }
                try session.captureOwnAX(window: item.window, action: .click())
                try check("\(path) missing geometry keeps a verified tree and pins a fallback ID",
                          id > UInt32.max && first.kind == "local.interface_snapshot" && first.mode == "fullTree" &&
                          first.text?.contains("sample-v1") == true && sink.last?.kind == "mouse.click" &&
                          sink.last?.body["window"]?["windowID"] == .int(id) && sink.suppressed.isEmpty)
            }
            try session.stop()
        }
    }
    // Fail prepare() for exactly one call, between the two geometry
    // samples. A broad try? would let the later publication check pass.
    var point = CGPoint.zero, size = item.window.frame.size
    guard let origin = AXValueCreate(.cgPoint, &point), let extent = AXValueCreate(.cgSize, &size) else {
        throw Failed(label: "geometry values")
    }
    let sink = Sink(), session = local(sink)
    var reached = false
    session.ownAXBatch = { keys, values in
        keys == [kAXPositionAttribute, kAXSizeAttribute] ? [origin, extent] : values
    }
    session.ownWindowGeometry = (nil, {
        reached = true
        app.loseNextWindowCheck = true
        return []
    })
    try session.start(pollingInterval: nil)
    try session.captureOwnAX(window: item.window, action: .click())
    try check("transient scope loss during geometry preparation cannot turn into a fallback event",
              reached && !app.loseNextWindowCheck && sink.events.count == 1 && sink.suppressed.count == 1)
    try session.stop()
}

/// Mechanism: how often the first frame of a window is tried.
@MainActor
private func coldFrameChecks(_ app: FixtureApplication, _ a: Fixture) throws {
    let sink = Sink(), live = local(sink)
    var registered = Set<String>()
    try live.start(pollingInterval: nil)
    try live.watchOwnAXChanges(window: a.window, registration: { name, result in
        if result == .success { registered.insert(name) }
    })
    try check("observer and readiness hints armed before any tree",
              registered.isSuperset(of: [kAXLoadCompleteNotification, kAXLayoutCompleteNotification,
                                         kAXValueChangedNotification, kAXFocusedWindowChangedNotification]) &&
              sink.events.count == 1)
    a.text.string = "discarded-first-frame"
    a.text.onRead = { a.text.onRead = nil; app.fixtureFocus = a.button.cell }
    let begin = ProcessInfo.processInfo.systemUptime
    var first = 0.0
    sink.onAppend = { kind in
        if kind == "local.interface_snapshot" { first = (ProcessInfo.processInfo.systemUptime - begin) * 1000 }
    }
    try live.captureOwnAX(window: a.window)
    try check("focus mismatch discards the entire stale frame", sink.events.count == 1 && sink.suppressed.isEmpty)
    a.text.string = "AB"
    app.fixtureFocus = a.text
    waitForAX(0.7)
    let leaked = try sink.contains("discarded-first-frame")
    print(String(format: "FOCUS fresh_frame_ms=%.2f", first))
    try check("fresh initial value without another manual poll or a five-second cooldown",
              first > 0 && first < 700 && !leaked && sink.events.count == 2 &&
              sink.last?.mode == "fullTree" && sink.last?.text?.contains("AB") == true)
    try live.stop()

    for mode in ["transient", "unknown", "pause", "revocation", "secure"] {
        let blocked = Sink()
        var state = CapturePermissions(accessibilityTrusted: true, secureInput: false)
        let trial = local(blocked, permissions: { state })
        let failure = try slot(mode == "unknown" ? -25239 : -25204)
        var probes = 0
        trial.ownAXBatch = { names, values in
            guard names == focusKeys else { return values }
            probes += 1
            var result = values
            result[1] = failure
            return result
        }
        try trial.start(pollingInterval: nil)
        try trial.watchOwnAXChanges(window: a.window)
        try trial.captureOwnAX(window: a.window)
        switch mode {
        case "pause": trial.pause(); trial.resume()
        case "revocation": state = CapturePermissions(accessibilityTrusted: false, secureInput: false)
        case "secure": state = CapturePermissions(accessibilityTrusted: true, secureInput: true)
        default: break
        }
        waitForAX(0.72)
        try check("bounded first-frame retries under \(mode)",
                  probes == (mode == "transient" ? 4 : 1) && blocked.events.count == 1 &&
                  blocked.suppressed.count == (mode == "unknown" ? 1 : 0))
        try trial.stop()
    }
}
