import AppKit
import RecorderCapture
import RecorderStore

/// Wheel events stay in this process, and only the
/// hidden test window ever moves.
/// Spec: capture.md 记录项, 共同字段
@MainActor
func scrollChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    func wheel(_ y: Int32, phase: Int64 = 0, momentum: Int64 = 0, source: Int64 = 0) throws -> CGEvent { try specWheel(y, phase: phase, momentum: momentum, source: source) }
    func number(_ value: JSONValue?) -> Int64? { if case .int(let n)? = value { return n } else { return nil } }
    try withHiddenWindow(app) { fixture in
        let area = NSScrollView(frame: NSRect(x: 0, y: 30, width: 300, height: 100)), text = NSTextView(frame: NSRect(x: 0, y: 0, width: 280, height: 4000))
        text.string = (0..<200).map { "Line \($0)" }.joined(separator: "\n")
        area.documentView = text
        area.hasVerticalScroller = true
        area.scrollerStyle = .legacy
        fixture.window.contentView?.addSubview(area)
        area.layoutSubtreeIfNeeded()
        // The focus is elsewhere all the time.
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = text
        defer { area.removeFromSuperview(); app.fixtureHit = nil; app.fixtureFocus = fixture.text }
        // One declined gesture, not a hit test for each wheel event.
        // A subsequent event with no target still needs the system's answer.
        do {
            let sink = Sink(), session = daily(sink)
            try session.start(pollingInterval:nil)
            try session.captureOwnAX(window:fixture.window)
            var lists = 0, hits = 0
            let send = try session.watchOwnSessionPress(windows:{ lists += 1; return [] }) { _ in hits += 1; return getpid() }
            let before = sink.suppressed.count
            for _ in 0..<12 {
                let other = try wheel(-5)
                other.setIntegerValueField(.eventTargetUnixProcessID, value:Int64(getpid()) + 1)
                send(.scrollWheel, other)
            }
            try check("a known excluded scroll counts once without inspecting any windows",
                      lists == 0 && hits == 0 && sink.suppressed.count == before + 1)
            let unknown = try wheel(-10)
            unknown.setIntegerValueField(.eventTargetUnixProcessID, value:0)
            send(.scrollWheel, unknown)
            try session.stop()
            try check("a missing process uses the verified pointer and only its own gesture",
                      lists == 1 && hits == 1 && sink.rows("mouse.scroll").count == 1 &&
                      number(sink.rows("mouse.scroll").first?.body["scroll"]?["events"]) == 1)
        }
        @MainActor func move(to y: CGFloat) {
            area.contentView.scroll(to: NSPoint(x: 0, y: y))
            area.reflectScrolledClipView(area.contentView)
        }
        @MainActor func open(_ sink: Sink, name: String = bundle, process: @escaping (CGPoint) -> pid_t? = { _ in getpid() }) throws
            -> (CaptureSession, @MainActor (CGEventType, CGEvent) -> Void) {
            let session = daily(sink, name: name)
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: fixture.window)
            return (session, try session.watchOwnSessionPress(process: process))
        }

        move(to: 0)
        let sink = Sink(), (session, send) = try open(sink)
        let events = [(-10, 1, 0), (-20, 2, 0), (-20, 2, 0), (0, 4, 0), (-15, 0, 1), (-5, 0, 2), (0, 0, 3)] as [(Int32, Int64, Int64)]
        for (index, (y, phase, momentum)) in events.enumerated() {
            send(.scrollWheel, try wheel(y, phase: phase, momentum: momentum))
            if index == 2 { move(to: 70) }
        }
        settle(1)
        let rows = sink.rows("mouse.scroll"), scroll = rows.first?.body["scroll"]
        try check("a scroll and its glide are one record with direction, deltas, phases and time",
                  rows.count == 1 && scroll?["direction"] == .string("down") && number(scroll?["points"]?["y"]) == -70 && number(scroll?["events"]) == 7 &&
                  scroll?["phases"] == .array([[1, 0, 1, 0, -10], [2, 0, 2, 0, -40], [4, 0, 1, 0, 0], [0, 1, 1, 0, -15], [0, 2, 1, 0, -5], [0, 3, 1, 0, 0]]
                    .map { .array($0.map { .int($0) }) }) &&
                  rows[0].body["observed"]?["until"] != nil && rows[0].body["occurred"] != nil && rows[0].body["input"]?["targetProcess"] == .int(Int64(getpid())))
        try check("the window that got it is named",
                  rows[0].body["window"]?["title"] == .string(fixture.window.title) && rows[0].body["missing"] == nil)

        try session.captureOwnAX(window: fixture.window)
        settle(0.8)
        try session.captureOwnAX(window: fixture.window)
        let before = sink.events.count
        move(to: 2000)
        // The place of the scroll bar alone would be no more than a number.
        text.string += "\nLoaded on the way"
        settle(5.2)
        try session.captureOwnAX(window: fixture.window)
        try check("movement without events: a change of the interface, and no scroll made up for it",
                  sink.rows("mouse.scroll").count == 1 && sink.events.count == before + 1 && sink.last?.kind == "local.interface_snapshot")

        send(.scrollWheel, try wheel(-1, source: 0))
        send(.scrollWheel, try wheel(-2, source: 42))
        settle(1)
        try check("another emitter starts another record",
                  sink.rows("mouse.scroll").suffix(2).map { number($0.body["input"]?["sourceProcess"]) } == [0, 42])
        try session.stop()

        // The focused window is known in each of these. It is never used.
        for (label, answer) in [("the system names nobody", nil), ("the system names another process than the event", 1)] as [(String, pid_t?)] {
            let sink = Sink(), (session, send) = try open(sink) { _ in answer }
            send(.scrollWheel, try wheel(-30))
            settle(1)
            try session.stop()
            let row = sink.rows("mouse.scroll").first
            try check("\(label): the receiving window is unknown",
                      row != nil && row?.body["window"] == nil && String(describing: row?.body["missing"]).contains("window") &&
                      row?.body["app"]?["bundleIdentifier"] == .string(bundle))
        }
        let browser = Sink(), (third, turn) = try open(browser, name: "com.google.Chrome") { _ in nil }
        turn(.scrollWheel, try wheel(-30))
        settle(1)
        try third.stop()
        let row = browser.rows("mouse.scroll").first
        try check("in a browser too, with nothing about any window", row != nil && row?.body["window"] == nil && row?.body["clues"] == nil &&
                  String(describing: row?.body["missing"]).contains("window") && !String(describing: row?.json).contains(fixture.window.title))
        let title = fixture.window.title, hidden = Sink(), (fourth, push) = try open(hidden, name: "com.google.Chrome")
        fixture.window.title = "Notes - Incognito"
        push(.scrollWheel, try wheel(-30))
        settle(1)
        try fourth.stop()
        fixture.window.title = title
        try check("a scroll in a private window is not recorded", hidden.rows("mouse.scroll").isEmpty)

        // The scroll still open when recording stops is written.
        let last = Sink(), (fifth, spin) = try open(last)
        spin(.scrollWheel, try wheel(-30))
        try fifth.stop()
        try check("stopping writes the open scroll first", last.events.suffix(2).map(\.kind) == ["mouse.scroll", "session.ended"])
    }
}
