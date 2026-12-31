import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

private extension Event {
    var number: Int64? {
        guard case let .int(id) = body["window"]?["windowID"] else { return nil }
        return id
    }
}

/// Helper
private func spin(_ seconds: Double) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

/// Helper
private func elapsed(_ start: Double) -> String {
    String(format: "%.2f", (ProcessInfo.processInfo.systemUptime - start) * 1_000)
}

/// Requires a window server. Only the host's own known window numbers
/// are queried. No generated geometry, substituted AX frames or screen list.
/// Mechanism: matching a window with its number.
@MainActor
func freshWindowChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { a in
        @MainActor func number(_ window: NSWindow) throws -> CGWindowID {
            guard let id = CGWindowID(exactly: window.windowNumber), id != kCGNullWindowID else {
                throw Failed(label: "no nonzero hidden window number, real Quartz verification unavailable")
            }
            return id
        }
        @MainActor func focus(_ item: Fixture) {
            app.fixtureWindow = item.window
            app.fixtureFocus = item.text
        }
        a.window.setFrameOrigin(NSPoint(x: 120, y: 160))
        spin(0.15)
        let first = try number(a.window)
        let sink = Sink(), session = local(sink, content: false, actions: true)
        defer { try? session.stop(at: epoch) }
        session.ownWindowGeometry = (nil, { ownWindowDescriptions([first]) })
        try session.start(at: epoch, pollingInterval: nil)
        try session.captureOwnAX(window: a.window, at: epoch)
        spin(0.3)
        try check("initial hidden window matches its real Quartz ID", sink.last?.number == Int64(first))

        let b = Fixture(a.window.title, deferCreation: false)
        app.setAccessibilityWindows([a.window, b.window])
        defer {
            focus(a)
            app.setAccessibilityWindows([a.window])
        }
        b.window.setFrame(NSRect(x: 230, y: 200, width: 390, height: 210), display: false)
        focus(b)
        var attempts = 0, changes = 0
        let start = ProcessInfo.processInfo.systemUptime
        var latency: String?
        sink.onAppend = { kind in
            if kind == "local.interface_snapshot" && latency == nil { latency = elapsed(start) }
        }
        session.ownWindowGeometry = (nil, {
            attempts += 1
            // Move the real window between the production matcher's two AX
            // reads. Land 34 points from the other same-title window.
            if attempts <= 3 {
                let before = try? ownWindowBounds()
                let frame = a.window.frame.offsetBy(dx: CGFloat(34 * (4 - attempts)), dy: 0)
                b.window.setFrame(frame, display: false)
                b.window.contentView?.layoutSubtreeIfNeeded()
                if let before, let after = try? ownWindowBounds(), before != after { changes += 1 }
            }
            guard let id = try? number(b.window) else { return nil }
            return ownWindowDescriptions([first, id])
        })
        try session.captureOwnAX(window: b.window, at: epoch)
        let returned = elapsed(start)
        try check("new frame remains provisional during real AX movement",
                  attempts <= 1 && sink.events.count == 2 && sink.suppressed.isEmpty)
        spin(0.35)
        let second = try number(b.window)
        let ids = [first, second]
        print("FRESH own Quartz probes=\(attempts) AX changes=\(changes) return_ms=\(returned) first_write_ms=\(latency ?? "missing")")
        try check("new same-title window resolves after three moving queries without a fallback",
                  first != second && changes == 3 && (4...6).contains(attempts) &&
                  sink.events.map(\.kind) == ["session.started", "local.interface_snapshot", "window.changed"] &&
                  sink.last?.mode == "fullTree" && sink.last?.number == Int64(second))

        b.window.setFrame(a.window.frame, display: false)
        spin(0.2)
        focus(a)
        let bounds = try ownWindowBounds()
        guard let list = ownWindowDescriptions(ids), list.count == 2 else {
            throw Failed(label: "missing real overlapping descriptions")
        }
        let singles = list.compactMap { matchingWindowNumber(pid: getpid(), bounds: bounds, windows: [$0]) }
        try check("both real descriptions individually match the same live AX frame",
                  Set(singles) == Set(ids) && matchingWindowNumber(pid: getpid(), bounds: bounds, windows: list) == nil)
        let before = attempts
        try session.captureOwnAX(window: a.window, at: epoch)
        guard let fallback = sink.last?.number else { throw Failed(label: "missing ambiguous window ID") }
        try check("overlap commits a fallback immediately despite previous ownership",
                  attempts == before + 1 && sink.last?.kind == "window.changed" && fallback > Int64(UInt32.max))
        b.window.setFrame(a.window.frame.offsetBy(dx: 34, dy: 0), display: false)
        spin(0.25)
        try session.captureOwnAX(window: a.window, action: .click(), at: epoch)
        try check("separating the windows cannot renumber an already published AX scope",
                  attempts == before + 1 && sink.last?.number == fallback && sink.last?.text == "no_change")
        try check("only these two inactive hidden windows were used",
                  [a, b].allSatisfy { !$0.window.isVisible && !$0.window.isKeyWindow } &&
                  !app.isActive && app.keyWindow == nil && sink.suppressed.isEmpty)
    }
}

/// The host and AX reads are real. Substitute only AX geometry and the
/// Quartz list to exercise timing and failure cases without a window server.
/// Mechanism: matching a window with its number.
@MainActor
func windowRetryChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { a in
        let b = Fixture(a.window.title, deferCreation: false)
        app.setAccessibilityWindows([a.window, b.window])
        @MainActor func focus(_ item: Fixture) {
            app.fixtureWindow = item.window
            app.fixtureFocus = item.text
        }
        defer {
            focus(a)
            app.fixtureHit = nil
            app.setAccessibilityWindows([a.window])
        }
        let left = CGRect(x: 100, y: 170, width: 400, height: 210)
        let right = left.offsetBy(dx: 34, dy: 0)
        func entry(_ id: Int, _ rect: CGRect) -> NSDictionary {
            [kCGWindowOwnerPID as String: getpid(), kCGWindowNumber as String: id,
             kCGWindowBounds as String: rect.dictionaryRepresentation]
        }
        let both: NSArray = [entry(41, left), entry(42, right)]
        var geometry = left, probes = 0
        let sink = Sink(), session = local(sink, content: false)
        session.ownWindowGeometry = ({ geometry }, {
            probes += 1
            if probes == 4 { geometry = right }
            return both
        })
        try session.start(at: epoch, pollingInterval: nil)
        try session.captureOwnAX(window: a.window, at: epoch)
        try check("stable geometry publishes immediately with one query", probes == 1 && sink.last?.number == 41)
        focus(b)
        let start = ProcessInfo.processInfo.systemUptime
        var latency = "missing"
        sink.onAppend = { kind in
            if kind == "local.interface_snapshot" { latency = elapsed(start) }
        }
        let stamp = epoch.addingTimeInterval(1)
        try session.captureOwnAX(window: b.window, at: stamp)
        let duration = elapsed(start)
        try session.captureOwnAX(window: b.window, at: stamp)
        try check("new window cannot take a reserved neighbour and idle polls do not force a fallback",
                  probes == 2 && sink.events.count == 2)
        spin(0.3)
        print("RETRY simulated geometry return_ms=\(duration) first_write_ms=\(latency) queries=\(probes - 1)")
        try check("moving AX frame settles after the old 48 ms budget with original timestamp",
                  probes == 5 && sink.events.count == 3 && sink.last?.number == 42 &&
                  sink.last?.time == stamp && sink.last?.mode == "fullTree" && b.text.reads == 0)
        focus(a)
        geometry = left
        try session.captureOwnAX(window: a.window, at: stamp)
        try check("A-B-A preserves both IDs and starts a new full tree each time",
                  sink.events.compactMap(\.number) == [41, 42, 41] && sink.last?.mode == "fullTree")
        try session.stop(at: stamp)

        let slow = Sink(), delayed = local(slow)
        probes = 0
        var ready = false
        delayed.ownWindowGeometry = ({ left }, {
            probes += 1
            return ready ? both : []
        })
        try delayed.start(at: epoch, pollingInterval: nil)
        let wait = ProcessInfo.processInfo.systemUptime
        let reads = a.text.reads
        slow.onAppend = { kind in
            if kind == "local.interface_snapshot" { latency = elapsed(wait) }
        }
        try delayed.captureOwnAX(window: a.window, at: epoch)
        spin(0.36)
        print("RETRY persistent miss first_write_ms=\(latency) queries=\(probes) scheduled_limit_ms=200")
        guard let fallback = slow.last?.number else { throw Failed(label: "missing timeout fallback") }
        try check("persistent miss has a bounded query count and a single content read",
                  (2...6).contains(probes) && fallback > Int64(UInt32.max) &&
                  slow.events.count == 2 && a.text.reads == reads + 1)
        ready = true
        let atCommit = probes
        try delayed.captureOwnAX(window: a.window, action: .click(), at: epoch.addingTimeInterval(1))
        try check("late availability keeps the published fallback and diff baseline",
                  probes == atCommit && slow.last?.number == fallback && slow.last?.mode == "fullTree")
        try delayed.captureOwnAX(window: a.window, action: .click(), at: epoch.addingTimeInterval(600))
        try check("new UTC segment starts a full tree without renumbering",
                  probes == atCommit && slow.last?.number == fallback && slow.last?.mode == "fullTree")
        try delayed.stop(at: epoch.addingTimeInterval(601))

        probes = 0
        let ambiguous = Sink(), overlap = local(ambiguous)
        overlap.ownWindowGeometry = ({ left }, {
            probes += 1
            return probes == 1 ? [entry(41, left), entry(42, left)] : both
        })
        try overlap.start(pollingInterval: nil)
        try overlap.captureOwnAX(window: a.window)
        try check("ambiguous first query immediately pins a fallback", (ambiguous.last?.number ?? 0) > Int64(UInt32.max))
        spin(0.25)
        try check("an ambiguous pair never waits for one candidate to disappear", probes == 1 && ambiguous.events.count == 2)
        try overlap.stop()

        let quick = Sink(), switched = local(quick)
        var late = false
        switched.ownWindowGeometry = ({ late ? right : left }, { late ? both : [] })
        try switched.start(at: epoch, pollingInterval: nil)
        a.text.string = "visible-first"
        try switched.captureOwnAX(window: a.window, at: epoch)
        focus(b)
        a.text.string = "after-focus-loss"
        let before = a.text.reads
        late = true
        try switched.captureOwnAX(window: b.window, at: stamp)
        spin(0.25)
        let leaked = try quick.contains("after-focus-loss")
        try check("rapid switch retains the first window in order without rereading its values",
                  quick.events.map(\.kind) == ["session.started", "local.interface_snapshot", "window.changed"] &&
                  quick.events[1].number != quick.events[2].number && quick.events[1].time == epoch &&
                  quick.events[1].text?.contains("visible-first") == true && !leaked && a.text.reads == before)
        try switched.stop(at: stamp)
        focus(a)

        try firstEventChecks(app, a, left, both)
        try earlySwitchEditChecks(app, a, b, right, both)
        try windowCancellationChecks(app, a, left, both)
        try check("both hidden windows stayed inactive", !a.window.isVisible && !b.window.isVisible && !app.isActive)
    }
}

/// Spec: capture.md 记录项
@MainActor
private func earlySwitchEditChecks(_ app: FixtureApplication, _ a: Fixture, _ b: Fixture,
                                   _ bounds: CGRect, _ list: NSArray) throws {
    let events = Sink(), live = local(events)
    var moved = false, samples = 0
    live.ownWindowGeometry = ({ bounds }, { moved ? list : [] })
    a.text.string = "one"
    a.text.setSelectedRange(NSRange(location: 0, length: 0))
    try live.start(pollingInterval: nil)
    try live.captureOwnAX(window: a.window)
    try live.watchOwnAXChanges(window: a.window, evidenceSampled: { _ in samples += 1 })
    a.text.insertText("two", replacementRange: NSRange(location: 0, length: 3))
    let limit = ContinuousClock.now + .milliseconds(500)
    while samples == 0 && ContinuousClock.now < limit { spin(0.01) }
    try check("first edit evidence does not wait for missing geometry or one-second settlement",
              samples == 1 && events.events.count == 2 && events.last?.text?.contains("one") == true &&
              (events.last?.number ?? 0) > Int64(UInt32.max))
    app.fixtureWindow = b.window
    app.fixtureFocus = b.text
    moved = true
    a.text.string = "out-of-scope"
    try live.captureOwnAX(window: b.window)
    let leaked = try events.contains("out-of-scope")
    try check("switch keeps only the focused edit under its provisional window's pinned fallback",
              events.events.map(\.kind) == ["session.started", "local.interface_snapshot", "local.editor_value_changed", "window.changed"] &&
              events.events[2].body["editor"]?["value"] == .string("two") &&
              events.events[2].number == events.events[1].number && events.last?.number == 42 && !leaked)
    try live.stop()
    app.fixtureWindow = a.window
    app.fixtureFocus = a.text
}

/// Spec: capture.md 记录项, 共同字段
/// Mechanism: a window that is written before its number is known.
@MainActor
private func firstEventChecks(_ app: FixtureApplication, _ item: Fixture, _ bounds: CGRect, _ list: NSArray) throws {
    let window = item.window, editor = item.text
    let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false)
    let sink = Sink(), session = local(sink, permissions: { granted })
    var ready = false
    session.ownWindowGeometry = ({ bounds }, { ready ? list : [] })
    try session.start(pollingInterval: nil)
    editor.string = "first-frame"
    try session.captureOwnAX(window: window)
    let tap = try session.watchOwnMouse(window: window)
    app.fixtureHit = item.button.cell
    let initialTitle = window.title
    window.title = "Public rename"
    editor.string = "first-action"
    ready = true
    tap.event(.leftMouseDown, try mouseValue(.leftMouseDown))
    tap.event(.leftMouseUp, try mouseValue(.leftMouseUp))
    spin(0.3)
    try check("first mouse callback publishes the original frame before the action with no late duplicate",
              sink.events.map(\.kind) == ["session.started", "local.interface_snapshot", "mouse.click"] &&
              sink.events[1].text?.contains("first-frame") == true && sink.last?.text?.contains("first-action") == true &&
              sink.events.compactMap(\.number) == [41, 41] && session.mouseRegistration.counts[.written] == 1)
    try check("a public rename during ID resolution keeps each frame's own verified title",
              sink.suppressed.isEmpty && sink.events[1].body["window"]?["title"] == .string(initialTitle) &&
              sink.last?.body["window"]?["title"] == .string("Public rename"))
    window.title = initialTitle
    try session.stop()

    ready = false
    let selected = Sink(), selection = local(selected)
    selection.ownWindowGeometry = ({ bounds }, { ready ? list : [] })
    try selection.start(pollingInterval: nil)
    try selection.captureOwnAX(window: window)
    editor.setSelectedRange(NSRange(location: 0, length: 5))
    try selection.captureOwnAX(window: window)
    try check("first selection forces an immediate fallback in order when geometry is still missing",
              selected.events.map(\.kind) == ["session.started", "local.interface_snapshot", "selection.changed"] &&
              (selected.last?.number ?? 0) > Int64(UInt32.max) && selected.last?.number == selected.events[1].number &&
              selected.last?.body["selection"]?["selectedText"] == .string("first"))
    try selection.stop()

    let existing = Sink(), initialSelection = local(existing)
    initialSelection.ownWindowGeometry = ({ bounds }, { ready ? list : [] })
    try initialSelection.start(pollingInterval: nil)
    try initialSelection.captureOwnAX(window: window)
    try initialSelection.captureOwnAX(window: window)
    try check("unchanged initial selection stays with the provisional frame", existing.events.count == 1)
    ready = true
    editor.setSelectedRange(NSRange(location: 0, length: 0))
    try initialSelection.captureOwnAX(window: window)
    try check("initial selection and its first clear survive in order under the resolved number",
              existing.events.map(\.kind) == ["session.started", "local.interface_snapshot", "selection.changed", "selection.changed"] &&
              existing.events.compactMap(\.number) == [41, 41, 41] &&
              existing.events[2].body["selection"]?["selectedText"] == .string("first") &&
              existing.last?.body["selection"]?["selectedText"] == nil)
    try initialSelection.stop()

    ready = false
    let edits = Sink(), live = local(edits)
    live.ownWindowGeometry = ({ bounds }, { ready ? list : [] })
    editor.string = "abc"
    editor.setSelectedRange(NSRange(location: 0, length: 0))
    try live.start(pollingInterval: nil)
    try live.captureOwnAX(window: window)
    var notices = 0, preparations = 0
    try live.watchOwnAXChanges(window: window, valueNoticed: { notices += 1; ready = true },
                               evidenceSampled: { _ in preparations += 1 })
    try check("real AX observer is armed before the first ID exists", edits.events.count == 1)
    var evidenceFirst = false
    editor.onRead = {
        guard notices > 0 else { return }
        evidenceFirst = edits.events.count == 1
        editor.onRead = nil
    }
    defer { editor.onRead = nil }
    editor.insertText("abd", replacementRange: NSRange(location: 0, length: 3))
    spin(1.3)
    try check("focused AX evidence precedes the delayed frame's final privacy scan", evidenceFirst)
    try check("immediate same-length AX edit keeps both versions and one real value-change record",
              notices > 0 && preparations == 1 && edits.suppressed.isEmpty &&
              edits.events.map(\.kind) == ["session.started", "local.interface_snapshot", "local.editor_value_changed"] &&
              edits.events[1].text?.contains("abc") == true && edits.last?.body["editor"]?["value"] == .string("abd") &&
              edits.events.compactMap(\.number) == [41, 41])
    try live.captureOwnAX(window: window, action: .click(), at: edits.events[1].time)
    try check("the first subsequent action still diffs the original tree",
              edits.last?.mode == "fullTree" && edits.last?.text?.contains("abd") == true)
    try live.stop()
}

/// Spec: product.md 承诺和目标
/// Spec: capture.md 没记到或只记到一部分
@MainActor
private func windowCancellationChecks(_ app: FixtureApplication, _ item: Fixture, _ bounds: CGRect, _ list: NSArray) throws {
    let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false)
    let secure = NSSecureTextField(frame: .zero)
    let outside = NSAccessibilityElement()
    outside.setAccessibilityRole(.textField)
    outside.setAccessibilitySubrole(.secureTextField)
    outside.setAccessibilityWindow(item.window)
    outside.setAccessibilityParent(item.window)
    for reason in ["pause", "deactivation", "revocation", "secure input", "private title", "secure sibling", "secure focus", "stop"] {
        var state = granted, probes = 0
        let sink = Sink(), session = local(sink, permissions: { state })
        session.ownWindowGeometry = ({ bounds }, {
            probes += 1
            return probes == 1 ? [] : list
        })
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: item.window)
        guard sink.events.count == 1 else { throw Failed(label: "expected a pending window") }
        let title = item.window.title
        switch reason {
        case "pause": session.pause(); session.resume()
        case "deactivation": try session.capture(window: item.window, isFrontmost: false)
        case "revocation": state = CapturePermissions(accessibilityTrusted: false, secureInput: false)
        case "secure input": state = CapturePermissions(accessibilityTrusted: true, secureInput: true)
        case "private title": item.window.title = "Private Browsing"
        case "secure sibling": item.window.contentView?.addSubview(secure)
        case "secure focus": app.fixtureFocus = outside
        default: try session.stop()
        }
        spin(0.25)
        let secureControl = reason == "secure sibling" || reason == "secure focus"
        let blocked = reason == "private title" || secureControl
        if blocked {
            try session.captureOwnAX(window: item.window)
        }
        app.fixtureFocus = item.text
        secure.removeFromSuperview()
        item.window.title = title
        if reason == "stop" {
            try check("stop resolves a still-valid first frame before session.ended",
                      sink.events.map(\.kind) == ["session.started", "local.interface_snapshot", "session.ended"] &&
                      sink.events[1].number == 41 && probes == 2)
        } else {
            try check("\(reason) cancels delayed content",
                      sink.events.count == 1 && sink.suppressed.count == (blocked ? 1 : 0) &&
                      probes == (secureControl ? 2 : 1))
        }
        try session.stop()
    }

    let sink = Sink(), failing = local(sink)
    failing.ownWindowGeometry = ({ bounds }, { [] })
    try failing.start(pollingInterval: nil)
    try failing.captureOwnAX(window: item.window)
    sink.fail = true
    do {
        try failing.stop()
        throw Failed(label: "failed final write was swallowed")
    } catch Sink.Failure.simulated {}
    sink.fail = false
    spin(0.25)
    try check("failed stop flush reports the error and cannot write later",
              failing.status.state == .stopped && failing.status.reason == .sinkFailure && sink.events.count == 1)
}
