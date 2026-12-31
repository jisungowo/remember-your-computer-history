import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

// The synthetic mouse values go directly to the fixture's own callbacks.
// No global taps, activation, disk store, passive poll or external applications.
/// Spec: capture.md 记录项, 共同字段
/// Mechanism: the early look after a click and the one that follows it.
@MainActor
func earlyClickChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { fixture in
        let window = fixture.window
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil }
        let status = NSTextField(labelWithString: "Ready")
        status.frame = NSRect(x: 12, y: 148, width: 300, height: 28)
        window.contentView?.addSubview(status)
        func drain(_ seconds: TimeInterval) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        @MainActor func click(_ session: CaptureSession) throws {
            let mouse = try session.watchOwnMouse(window: window)
            for kind in [CGEventType.leftMouseDown, .leftMouseUp] {
                mouse.event(kind, try mouseValue(kind))
            }
            drain(0.05)
        }
        let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false)
        let sink = Sink()
        let session = local(sink, permissions: { granted })
        try session.start(pollingInterval: nil)
        defer { try? session.stop() }
        try session.captureOwnAX(window: window)
        try click(session)
        status.stringValue = "Transient response A"
        drain(0.45)
        func frames() -> [Event] { sink.events.dropFirst(2).filter { $0.kind == "local.interface_snapshot" } }
        try check("first transient result captured before another action or slow review",
                  frames().count == 1 && frames()[0].text?.contains("Transient response A") == true)
        // Result A disappears before B's own action frame. A poll of B can
        // no longer recover it. The old delayed timer must be retired too.
        status.stringValue = "Ready"
        try click(session)
        status.stringValue = "Page B placeholder"
        drain(0.45)
        try check("two distinct click observations stay in temporal order",
                  sink.events.dropFirst(2).map(\.kind) ==
                      ["mouse.click", "local.interface_snapshot", "mouse.click", "local.interface_snapshot"] &&
                  frames().last?.text?.contains("Page B placeholder") == true &&
                  frames().allSatisfy { $0.mode == "diffFromPrevious" } &&
                  zip(sink.events, sink.events.dropFirst()).allSatisfy { $0.time <= $1.time })
        drain(1.8)
        try check("unchanged two-second observation does not duplicate the placeholder", frames().count == 2)
        status.stringValue = "Page B complete"
        drain(2.15)
        try check("early observation retains the existing final slow-load check",
                  frames().count == 3 && frames().last?.text?.contains("Page B complete") == true)
        try session.stop()

        for mode in ["pause", "focus", "excluded", "revoked", "pauseDuringRead"] {
            let original = window.title
            defer { window.title = original; app.fixtureFocus = fixture.button.cell }
            var rights = granted
            let blocked = Sink()
            let s = local(blocked, excluded: ["^Forbidden"], permissions: { rights })
            defer { try? s.stop() }
            try s.start(pollingInterval: nil)
            try s.captureOwnAX(window: window)
            try click(s)
            try check("verified click before " + mode, blocked.last?.kind == "mouse.click")
            var interrupted = false
            switch mode {
            case "pause": s.pause(); s.resume()
            case "focus": app.fixtureFocus = fixture.text
            case "excluded": window.title = "Forbidden"
            case "revoked": rights = CapturePermissions(accessibilityTrusted: false, secureInput: false)
            default:
                s.ownAXBatch = { [weak s] keys, values in
                    if !interrupted && keys.contains(kAXHelpAttribute) {
                        interrupted = true
                        s?.pause()
                        s?.resume()
                    }
                    return values
                }
            }
            status.stringValue = "Must not be recorded " + mode
            drain(0.42)
            try check("early review cancels on " + mode,
                      (mode != "pauseDuringRead" || interrupted) &&
                      !blocked.events.dropFirst(3).contains { $0.kind == "local.interface_snapshot" })
        }
    }
    try withHiddenWindow(app) { fixture in
        // No polling. The first selection must be observed while changes
        // still arrive more frequently than the normal 70 ms quiet period.
        fixture.text.string = "0123456789abcdef"
        let sink = Sink()
        let session = local(sink)
        try session.start(pollingInterval: nil)
        defer { try? session.stop() }
        try session.captureOwnAX(window: fixture.window)
        try session.watchOwnAXChanges(window: fixture.window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        let start = sink.events.count
        func ranges() -> [JSONValue] {
            sink.events.dropFirst(start).compactMap { $0.body["selection"]?["selectedRange"]?["length"] }
        }
        for n in 1...12 {
            fixture.text.setSelectedRange(NSRange(location: 0, length: n))
            RunLoop.main.run(until: Date().addingTimeInterval(0.035))
        }
        try check("a continuous selection burst cannot defer every intermediate read",
                  !ranges().isEmpty && ranges().count < 12)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        try check("the final selection survives the trailing debounce exactly once",
                  ranges().last == .int(12) && ranges().filter { $0 == .int(12) }.count == 1)
    }
    try withHiddenWindow(app) { fixture in
        // The daily scope writes a dragged selection once it settles.
        fixture.text.string = "0123456789abcdef"
        let sink = Sink()
        let session = CaptureSession(configuration: CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true,
                                                                         recordActions: true, settlesBursts: true),
                                     sink: sink, source: .inProcess(bundleIdentifier: bundle))
        try session.start(pollingInterval: nil)
        defer { try? session.stop() }
        try session.captureOwnAX(window: fixture.window)
        try session.watchOwnAXChanges(window: fixture.window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        let start = sink.events.count
        func ranges() -> [JSONValue] {
            sink.events.dropFirst(start).compactMap { $0.body["selection"]?["selectedRange"]?["length"] }
        }
        for n in 1...12 {
            fixture.text.setSelectedRange(NSRange(location: 0, length: n))
            RunLoop.main.run(until: Date().addingTimeInterval(0.035))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        try check("daily: a dragged selection is written once, with its final range", ranges() == [.int(12)])
        // A drag that never pauses is still written within the bound.
        // It ends on a range the drag never passed, or the last row could
        // repeat one already written and be left out.
        for n in 1...50 {
            fixture.text.setSelectedRange(NSRange(location: 0, length: n == 50 ? 16 : n % 15 + 1))
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        try check("daily: a two-second drag still writes a few rows, not one per batch", (2...4).contains(ranges().count - 1))
    }
}
