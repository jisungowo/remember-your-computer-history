import AppKit
import ApplicationServices
@testable import RecorderCapture
import RecorderStore
import struct os.OSAllocatedUnfairLock

/// What passed is kept, what is
/// missing is named with its reason, and nothing is made up.
/// Spec: capture.md 没记到或只记到一部分
@MainActor
func gapChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil; app.fixtureFocus = fixture.text }
        let broken = NSButton(title: "Broken control", target: nil, action: nil)
        fixture.window.contentView?.addSubview(broken)
        broken.cell?.setAccessibilityIdentifier("broken")
        defer { broken.removeFromSuperview() }
        func parts(_ event: Event?) -> [JSONValue] { if case .array(let list)? = event?.body["missing"] { return list } else { return [] } }
        func part(_ name: String, _ reason: String, _ more: [String: JSONValue] = [:]) -> JSONValue {
            .object(["part": .string(name), "reason": .string(reason)].merging(more) { $1 })
        }

        // The answer for one control is an error, as from a control that is closing.
        var code = AXError.cannotComplete.rawValue
        let failure = AXValueCreate(.axError, &code)!
        let element = try ownChild(titled: "Broken control")
        let sink = Sink(), session = daily(sink)
        try session.start(pollingInterval: nil)
        session.ownAXBatch = { names, values in
            guard names.contains(kAXHelpAttribute), let i = names.firstIndex(of: kAXTitleAttribute),
                  values[i] as? String == "Broken control" else { return values }
            return values.map { _ in failure }
        }
        try session.captureOwnAX(window: fixture.window)
        try check("a readable control stays, and one control is reported as unreadable",
                  sink.last?.text?.contains("Test button") == true && sink.last?.text?.contains("Broken control") == false &&
                  parts(sink.last) == [part("controls", "readFailed", ["count": .int(1)])] && element != nil)
        session.ownAXBatch = nil
        try session.captureOwnAX(window: fixture.window, action: .click())
        try check("once it answers again, nothing is reported missing but the event of this in-process action",
                  parts(sink.last) == [part("input", "unknown")])
        try session.stop()

        // A name longer than a click keeps.
        let long = String(repeating: "长", count: 1500), title = fixture.button.title
        fixture.button.title = long
        let short = Sink(), second = daily(short)
        try second.start(pollingInterval: nil)
        try second.captureOwnAX(window: fixture.window)
        let press = try second.watchOwnPress()
        for type in [CGEventType.leftMouseDown, .leftMouseUp] { press(type, try mouseValue(type)) }
        settle(0.5)
        try second.stop()
        fixture.button.title = title
        let click = short.rows("mouse.click").first
        try check("a shortened name says so and gives the original length",
                  click?.body["mouse"]?["target"]?["title"]?.text?.count == 1024 &&
                  parts(click).contains(part("target.title", "overLimit", ["length": .int(1500)])))
        try check("a click whose window was not read again names the missing interface",
                  parts(click).contains(part("interface", "unknown")))

        // No permission to read it.
        let denied = Sink()
        let third = daily(denied, permissions: { CapturePermissions(accessibilityTrusted: false, secureInput: false, inputMonitoring: true) })
        try third.start(pollingInterval: nil)
        try third.captureOwnAX(window: fixture.window)
        try third.stop()
        try check("without the permission the application is recorded and the rest is named",
                  parts(denied.rows("app.activated").first) == [part("window", "noPermission"), part("interface", "noPermission")])

        // A title rule leaves out the whole action. Only a count remains.
        let title2 = fixture.window.title
        let excluded = Sink()
        let fourth = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                                        excludedWindowTitlePatterns: ["^Restricted"], skipsUnreadableParts: true, settlesBursts: true),
                                   sink: excluded, source: .inProcess(bundleIdentifier: bundle) { specGranted })
        fixture.window.title = "Restricted plan"
        try fourth.start(pollingInterval: nil)
        try fourth.captureOwnAX(window: fixture.window, action: .click())
        try fourth.stop()
        fixture.window.title = title2
        try check("an action that is left out as a whole leaves no record, only a count",
                  excluded.events.map(\.kind) == ["session.started", "session.ended"] && excluded.suppressed.count == 1 &&
                  (try !excluded.contains("Restricted")))
    }
}

/// Whose click it was is said by the system or not at all. Neither the order
/// of the windows nor the one in front stands in for the answer.
/// Spec: capture.md 共同字段, 没记到或只记到一部分, 排除
@MainActor
func receiverChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil; app.fixtureFocus = fixture.text }
        let loose = NSAccessibilityElement()
        loose.setAccessibilityRole(.button)
        loose.setAccessibilityTitle("Loose")
        let mine = getpid(), dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier ?? 1
        func unknown(_ parts: String...) -> [JSONValue] { parts.map { .object(["part": .string($0), "reason": .string("unknown")]) } }
        /// One press, and its release where the system may answer otherwise.
        @MainActor func act(_ answers: [pid_t?], over windows: [pid_t], on hit: AnyObject?, name: String = bundle, rules: [String] = [], to end: CGPoint = .zero) throws -> (Sink, CaptureSession) {
            app.fixtureHit = hit
            let sink = Sink()
            let session = rules.isEmpty ? daily(sink, name: name) : CaptureSession(
                configuration: .init(bundleIdentifiers: [name], recordContent: true, recordActions: true, excludedWindowTitlePatterns: rules,
                                     privateTitlesInBrowsersOnly: true, labelsPasswordFields: true, skipsUnreadableParts: true, settlesBursts: true),
                sink: sink, source: .inProcess(bundleIdentifier: name) { specGranted })
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: fixture.window)
            var left = answers
            let press = try session.watchOwnSessionPress(windows: { windows }) { _ in left.count > 1 ? left.removeFirst() : left[0] }
            press(.leftMouseDown, try mouseValue(.leftMouseDown))
            let up = try mouseValue(.leftMouseUp)
            up.location = CGPoint(x: up.location.x + end.x, y: up.location.y + end.y)
            press(.leftMouseUp, up)
            settle(0.5)
            try session.stop()
            return (sink, session)
        }
        func gaps(_ event: Event?) -> [JSONValue] { if case .array(let list)? = event?.body["missing"] { return list } else { return [] } }
        let button = fixture.button.cell

        try interruptedWriteChecks(fixture.window)
        let named = try act([mine], over: [], on: button).0.rows("mouse.click")
        try check("the system names the process: the window and the control are recorded",
                  named.count == 1 && named[0].body["app"] != nil && named[0].body["window"] != nil && named[0].body["mouse"]?["target"]?["title"] == .string("Test button"))
        let second = try act([nil, mine], over: [dock], on: button).0.rows("mouse.click")
        try check("an answer to the second question counts", second.count == 1 && second[0].body["window"] != nil)

        let (lost, _) = try act([nil], over: [mine], on: button), click = lost.rows("mouse.click").first
        try check("the system has no answer: a click, and that nobody knows where",
                  lost.rows("mouse.click").count == 1 && click?.body["app"] == nil && click?.body["window"] == nil && click?.body["clues"] == nil &&
                  click?.body["mouse"] == .object(["button": .string("left")]) && gaps(click) == unknown("app", "window", "target"))
        try check("and nothing is said to be worked out", click?.body["inferred"] == nil)
        for (name, windows, rules) in [("an application that is not recorded lies there too", [dock, mine], []), ("one lies below", [mine, dock], []), ("a rule for titles cannot be told", [mine], ["^Restricted"])] as [(String, [pid_t], [String])] {
            let (sink, session) = try act([nil], over: windows, on: button, rules: rules)
            try check("no answer, and \(name): only counted", sink.rows("mouse.click").isEmpty && session.mouseRegistration.totals["outOfScope"] == 1 && sink.suppressed.count == 1)
        }
        let (other, counted) = try act([1], over: [mine], on: button)
        try check("another application: only counted", other.rows("mouse.click").isEmpty && counted.mouseRegistration.totals["outOfScope"] == 1)

        let alone = try act([mine], over: [], on: loose).0.rows("mouse.click")
        try check("the control names no window: the one in front is not written in its place",
                  alone.count == 1 && alone[0].body["window"] == nil && alone[0].body["clues"] == nil && alone[0].body["app"] != nil &&
                  alone[0].body["mouse"]?["target"]?["title"] == .string("Loose") && gaps(alone[0]).contains(unknown("window")[0]))

        // What may be of this very app is only asked about on the main thread, where AppKit answers for it.
        final class Asked: @unchecked Sendable { var main = [Bool]() }
        for (name, windows, layer, main) in [("an item of the menu bar, whoever draws it", [dock], Int(CGWindowLevelForKey(.statusWindow)), true), ("own window below another", [dock, mine], 0, true),
                                             ("own window in front", [mine, dock], 0, nil), ("any other place", [dock], 0, false)] as [(String, [pid_t], Int, Bool?)] {
            let sink = Sink(), session = daily(sink), asked = Asked()
            try session.start(pollingInterval: nil)
            let press = try session.watchOwnSessionPress(queued: true, layer: layer, windows: { windows }) { _ in asked.main.append(Thread.isMainThread); return 1 }
            press(.leftMouseDown, try mouseValue(.leftMouseDown))
            press(.scrollWheel, try specWheel(3))
            settle(0.8)
            try session.stop()
            try check("\(name): asked on the right thread, \(asked.main)", main == nil ? asked.main.isEmpty : asked.main.count == 2 && asked.main.allSatisfy { $0 == main })
        }

        try overlappingPressChecks()
        try interruptedPressChecks()
        try retiredPressChecks()

        // The control does not name its window, but hangs in one, which is not the one in front.
        let beside = Fixture("Second window", deferCreation: false)
        app.setAccessibilityWindows([fixture.window, beside.window])
        defer { app.setAccessibilityWindows([fixture.window]) }
        let hanging = NSAccessibilityElement()
        hanging.setAccessibilityRole(.button)
        hanging.setAccessibilityTitle("Hanging")
        hanging.setAccessibilityParent(beside.window)
        let found = try act([mine], over: [], on: hanging).0.rows("mouse.click")
        try check("the window that a control hangs in is its window", found.count == 1 && found[0].body["window"]?["title"] == .string("Second window"))
        // Neither a number nor a title is known of it, as with a menu that has closed again.
        let vague = Fixture("", deferCreation: true), inside = NSAccessibilityElement()
        inside.setAccessibilityRole(.button)
        inside.setAccessibilityTitle("Inside")
        inside.setAccessibilityParent(vague.window)
        app.setAccessibilityWindows([fixture.window, beside.window, vague.window])
        let nameless = try act([mine], over: [], on: inside).0.rows("mouse.click")
        app.setAccessibilityWindows([fixture.window, beside.window])
        try check("a window that nothing is known of is said to be unknown", nameless.count == 1 && nameless[0].body["window"] == nil && nameless[0].body["app"] != nil && gaps(nameless[0]).contains(unknown("window")[0]))
        beside.window.title = "Restricted plan"
        let (ruled, _) = try act([mine], over: [], on: hanging, rules: ["^Restricted"])
        try check("and its rules count, not those of the one in front", try ruled.rows("mouse.click").isEmpty && !ruled.contains("Hanging"))
        beside.window.title = "Second window"
        beside.window.setAccessibilityIdentifier("bigIncognitoBrowserWindow-7")
        for (control, what) in [(hanging, "a control in it"), (loose, "a control that is in none")] {
            let (hidden, _) = try act([mine], over: [], on: control, name: "company.thebrowser.Browser")
            let rows = hidden.rows("mouse.click")
            try check("a private window beside the one in front: \(what) is not named",
                      try !hidden.contains("Hanging") && !hidden.contains("Loose") && rows.count == (control === loose ? 1 : 0) && rows.allSatisfy { $0.body["app"] == nil && $0.body["window"] == nil })
        }
        beside.window.setAccessibilityIdentifier(nil)

        // The Dock has no window of its own here either.
        app.fixtureHit = loose
        let tile = Sink(), docked = daily(tile, name: "com.apple.dock")
        try docked.start(pollingInterval: nil)
        let tap = try docked.watchOwnSessionPress(windows: { [mine, mine] }) { _ in mine }
        for type in [CGEventType.leftMouseDown, .leftMouseUp] { tap(type, try mouseValue(type)) }
        settle(0.5)
        try docked.stop()
        let item = tile.rows("mouse.click").first
        try check("nor does the Dock borrow the window in front, or one of several", item != nil && item?.body["window"] == nil && gaps(item).contains(unknown("window")[0]) && (try !tile.contains(fixture.window.title)))

        // A browser that does not say what lies there.
        app.fixtureHit = nil
        app.fixtureWindow = nil
        let mute = Sink(), quiet = daily(mute, name: "com.google.Chrome")
        try quiet.start(pollingInterval: nil)
        let touch = try quiet.watchOwnPress()
        for type in [CGEventType.leftMouseDown, .leftMouseUp] { touch(type, try mouseValue(type)) }
        settle(0.5)
        try quiet.stop()
        app.fixtureWindow = fixture.window
        try check("a click that a browser does not explain is a click, and no more",
                  mute.rows("mouse.click").count == 1 && mute.rows("mouse.click")[0].body["app"] == nil && gaps(mute.rows("mouse.click")[0]) == unknown("app", "window", "target"))

        // With a port for each application the release comes to the one that got the press.
        for (answer, kept) in [(1 as pid_t?, false), (nil, true)] {
            app.fixtureHit = button
            let sink = Sink(), session = daily(sink)
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: fixture.window)
            let press = try session.watchOwnPress { _ in answer }
            press(.leftMouseDown, try mouseValue(.leftMouseDown))
            app.fixtureHit = fixture.text
            let up = try mouseValue(.leftMouseUp)
            up.location.x += 60
            press(.leftMouseUp, up)
            settle(0.5)
            try session.stop()
            let row = sink.rows("mouse.drag").first
            try check("a drag to \(kept ? "nobody knows where" : "another application") does not end in the one it began in",
                      (row != nil) == kept && row?.body["mouse"]?["destination"] == nil && !sink.rows("mouse.drag").contains { String(describing: $0.body).contains("sample-v1") })
        }

        let away = CGPoint(x: 40, y: 0), drags = try act([mine, nil], over: [mine], on: button, to: away).0.rows("mouse.drag")
        try check("a drag that ends nobody knows where keeps its beginning",
                  drags.count == 1 && drags[0].body["mouse"]?["origin"]?["window"] != nil && drags[0].body["mouse"]?["destination"] == nil &&
                  gaps(drags[0]).contains(unknown("destination")[0]))
        let (outside, _) = try act([mine, 1], over: [mine], on: button, to: away)
        try check("one that ends in an application that is not recorded is left out", outside.rows("mouse.drag").isEmpty && outside.rows("mouse.click").isEmpty)
    }
}

/// The accessibility element of one control in this process's own window.
/// Helper
@MainActor
private func ownChild(titled name: String) throws -> AXUIElement? {
    var pending = [try ownElement(kAXFocusedWindowAttribute)]
    while let node = pending.popLast() {
        var raw: CFTypeRef?
        if AXUIElementCopyAttributeValue(node, kAXTitleAttribute as CFString, &raw) == .success, raw as? String == name { return node }
        if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &raw) == .success { pending += raw as? [AXUIElement] ?? [] }
    }
    return nil
}

/// The window in front stops answering, or there is none any more. That is
/// told, and one that can be read again is, without anybody doing anything.
/// Spec: capture.md 记哪些窗口, 没记到或只记到一部分
/// Spec: runtime.md 状态
@MainActor
func unreadChecks(_ app: FixtureApplication) throws {
    let pause = CaptureSession.streamPause, after = CaptureSession.unreadAfter
    (CaptureSession.streamPause, CaptureSession.unreadAfter) = (.milliseconds(750), .seconds(1))
    defer { (CaptureSession.streamPause, CaptureSession.unreadAfter) = (pause, after) }
    try withHiddenWindow(app) { fixture in
        app.fixtureFocus = fixture.button.cell
        let label = NSTextField(labelWithString: "Before")
        label.frame = NSRect(x: 10, y: 150, width: 200, height: 22)
        fixture.window.contentView?.addSubview(label)
        defer { label.removeFromSuperview(); app.fixtureFocus = fixture.text }
        func error(_ code: AXError) -> AnyObject { var raw = code.rawValue; return AXValueCreate(.axError, &raw)! }
        /// The batches in which something goes wrong, and what is answered there.
        let cases: [(String, Unread, @MainActor ([String], [AnyObject]) -> [AnyObject])] = [
            ("no window is left", .noWindow, { names, values in names.contains(kAXFocusedWindowAttribute) ? zip(names, values).map { $0 == kAXFrontmostAttribute ? $1 : error(.noValue) } : values }),
            ("the application does not answer", .failing, { names, values in names.contains(kAXFocusedWindowAttribute) ? values.map { _ in error(.cannotComplete) } : values }),
            ("only what the window shows is not answered", .failing, { names, values in names.contains(kAXHelpAttribute) ? values.map { _ in error(.cannotComplete) } : values })
        ]
        for (name, why, batch) in cases {
            label.stringValue = "Before"
            let sink = Sink(), session = daily(sink)
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: fixture.window)
            settle(0.8)
            try session.captureOwnAX(window: fixture.window)
            try check("\(name): so far all is read", try session.unread == nil && sink.contains("Before"))
            session.ownAXBatch = batch
            label.stringValue = "Meanwhile"
            let written = sink.events.count
            try session.captureOwnAX(window: fixture.window)
            try check("one reading that fails is no news", session.unread == nil)
            for _ in 0..<3 { settle(0.8); try session.captureOwnAX(window: fixture.window) }
            try check("after a while it is told, and that it is \(why)", session.unread == why && sink.events.count == written)
            if why == .noWindow { try check("where there is nothing to read, nothing is missed", session.status.state == .running && session.status.reason == nil) }
            session.ownAXBatch = nil
            label.stringValue = "Afterwards"
            // As the poll does, twice a second. Nothing else happens.
            var tries = 0
            while try !sink.contains("Afterwards"), tries < 16 { settle(0.5); try session.captureOwnAX(window: fixture.window); tries += 1 }
            try check("it is read again by itself, after \(tries) polls", session.unread == nil && tries < 16)
            try session.stop()
        }
        // Another application, a pause and one that is left out are no failure.
        let session = daily(Sink())
        try session.start(pollingInterval: nil)
        session.ownAXBatch = cases[1].2
        for _ in 0..<3 { try session.captureOwnAX(window: fixture.window); settle(0.6) }
        try check("it fails", session.unread == .failing)
        session.pause()
        try check("nothing is said of it during a pause", session.unread == nil)
        session.resume()
        try session.captureOwnAX(window: fixture.window)
        try check("nor right after it", session.unread == nil)
        for _ in 0..<3 { try session.captureOwnAX(window: fixture.window); settle(0.6) }
        session.ownAXBatch = nil
        fixture.window.title = "Private Browsing"
        defer { fixture.window.title = "Synthetic" }
        try check("it fails again", session.unread == .failing)
        try session.captureOwnAX(window: fixture.window)
        try check("a window that is left out is not read on purpose, which is no failure", session.unread == nil)
        try session.stop()
    }
}

/// Spec: capture.md 共同字段, 排除
/// Mechanism: the regular observer can ask for the result of a background
/// hit test while that hit test needs the main thread to consult AppKit.
@MainActor
private func overlappingPressChecks() throws {
    let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordActions: true, recordKeyboard: true,
                                      recordKeyboardText: true, settlesBursts: true)
    let calls = OSAllocatedUnfairLock(initialState: [Bool]())
    let reader = PressPins(policy: .init(configuration: config, titles: TitlePolicy(exclusions: [], browsersOnly: true)),
                           ready: {}, report: { _ in }, secure: { true })
    defer { reader.stop() }
    // Another window overlaps the recorder. The point belongs to an
    // excluded process, so only a negative answer may reach the observer.
    reader.windowsAt = { _ in [(1, 0, 1), (getpid(), 0, 2)] }
    reader.processAt = { _ in calls.withLock { $0.append(Thread.isMainThread) }; return 1 }
    let event = try mouseValue(.leftMouseDown)
    reader.receive(.leftMouseDown, event, app: nil)
    let pin = reader.pin(for: event.timestamp)
    let atPress = calls.withLock { $0 }
    reader.receive(.leftMouseDown, try mouseValue(.leftMouseDown), app: nil)
    _ = reader.take(waitingForText: true)
    let withoutKeys = calls.withLock { $0 }
    _ = reader.take(closing: true)
    let atClose = calls.withLock { $0 }
    settle(0.04)
    try check("a press over the recorder still has its exclusion at mouse down",
              pin?.unnamed == true && pin?.missing.isEmpty == true && atPress == [true])
    try check("settling typed text with no keys does not wait for another lookup", withoutKeys == atPress)
    try check("closing drains the last lookup on the main thread and no lookup runs twice",
              atClose == [true, true] && calls.withLock { $0 } == atClose)

    // A key behind the same lookup still needs its turn, even if the
    // synthetic secure state will eventually exclude it.
    reader.receive(.leftMouseDown, try mouseValue(.leftMouseDown), app: nil)
    let absent = AppInfo(bundle: bundle, name: bundle, pid: .max)
    reader.receive(.keyDown, try specKey(0, "a"), app: absent)
    let actions = reader.take(waitingForText: true)
    try check("a queued key keeps its place and is checked before settling text",
              calls.withLock { $0 } == [true, true, true] && actions.isEmpty)
    reader.receive(.leftMouseDown, try mouseValue(.leftMouseDown), app: nil)
    _ = reader.take(waitingForText: true)
    try check("the excluded key leaves no text to wait for", calls.withLock { $0.count } == 3)
    _ = reader.take(closing: true)
    try check("the last press was still handled", calls.withLock { $0.count } == 4)
}

/// A permission answer can dispatch another session transition after a
/// completed click has left the queue but before it has been written.
/// Spec: capture.md 排除
@MainActor
private func interruptedWriteChecks(_ window: NSWindow) throws {
    for change in ["resume", "denial"] {
        let sink = Sink()
        var flags = specGranted, turn: (() -> Void)?
        defer { turn = nil }
        let session = daily(sink, permissions: {
            let pending = turn
            turn = nil
            pending?()
            return flags
        })
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: window)
        let press = try session.watchOwnSessionPress { _ in getpid() }
        for kind in [CGEventType.leftMouseDown, .leftMouseUp] { press(kind, try mouseValue(kind)) }
        var interrupted = false
        turn = {
            if change == "resume" {
                session.pause()
                session.resume()
                interrupted = session.status.state == .running
            } else {
                flags = CapturePermissions(accessibilityTrusted: false, secureInput: false, inputMonitoring: true)
                try? session.captureOwnAX(window: window)
                interrupted = session.status.reason == .accessibilityDenied
                flags = specGranted
            }
        }
        session.pause()
        try session.stop()
        try check("a click waiting for permission cannot outlive its reader after \(change)",
                  interrupted && sink.rows("mouse.click").isEmpty)
    }
}

/// A main-thread ownership check can deliver a change of state. Ending
/// capture during the final lookup must win over the original pause.
/// Spec: capture.md 排除
@MainActor
private func interruptedPressChecks() throws {
    let sink = Sink(), session = daily(sink)
    try session.start(pollingInterval: nil)
    let send = try session.watchOwnSessionPress(queued: true, windows: { [1, getpid()] }) { _ in
        MainActor.assumeIsolated { try? session.stop() }
        return 1
    }
    send(.leftMouseDown, try mouseValue(.leftMouseDown))
    session.pause()
    settle(0.04)
    try check("stopping from an ownership check cannot be undone by a pending pause",
              session.status.state == .stopped && sink.rows("session.ended").count == 1 && sink.rows("mouse.click").isEmpty)
}

/// The first window lookup is already in progress when capture pauses.
/// Hold it past the closing deadline and wait for the old reader to retire
/// before counting later window lookups, hit tests and paste callbacks.
/// Spec: capture.md 排除
@MainActor
private func retiredPressChecks() throws {
    final class Lifetime: Sendable {
        let done: DispatchSemaphore
        init(_ done: DispatchSemaphore) { self.done = done }
        deinit { done.signal() }
    }

    let listed = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    let reads = OSAllocatedUnfairLock(initialState: (windows: 0, hits: 0))
    let sink = Sink(), session = daily(sink)
    var pastes = 0
    session.pasting = { pastes += 1 }
    try session.start(pollingInterval: nil)
    do {
        defer { resume.signal() }
        let send = try session.watchOwnSessionPress(queued: true, windows: { [lifetime = Lifetime(done)] in
            defer { withExtendedLifetime(lifetime) {} }
            let first = reads.withLock { $0.windows += 1; return $0.windows == 1 }
            if first {
                listed.signal()
                _ = resume.wait(timeout: .now() + 5)
            }
            return [1]
        }, process: { _ in reads.withLock { $0.hits += 1 }; return 1 })
        send(.leftMouseDown, try mouseValue(.leftMouseDown))
        try check("the first press reaches the synthetic window list", listed.wait(timeout: .now() + 3) == .success)
        send(.scrollWheel, try specWheel(-7))
        send(.leftMouseDown, try mouseValue(.leftMouseDown))
        send(.keyDown, try specKey(9, "v", .maskCommand))
        session.pause()
        session.resume()
    }
    try check("the blocked press reader retires", done.wait(timeout: .now() + 3) == .success)
    settle(0.1)
    let totals = reads.withLock { $0 }
    try check("old reader stops at the in-flight lookup (\(totals.windows) lists, \(totals.hits) hits, \(pastes) pastes)",
              totals.windows == 1 && totals.hits == 0 && pastes == 0)
    let fresh = try session.watchOwnPress()
    fresh(.keyDown, try specKey(9, "v", .maskCommand))
    try check("the replacement reader can still announce a paste", pastes == 1)
    try session.stop()
}
