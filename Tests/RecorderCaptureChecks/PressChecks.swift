import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

// Memory-only gestures against the hidden host. The press reader runs in
// line here, and no event port is installed.
/// Spec: capture.md 记录项, 不记什么, 排除
@MainActor
func pressChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false)
    func drain(_ seconds: TimeInterval = 0.06) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    func clicks(_ sink: Sink) -> [Event] { sink.events.filter { $0.kind == "mouse.click" } }

    // Both readers see the same event, as two ports on one process do.
    struct Pair {
        let press: @MainActor (CGEventType, CGEvent) -> Void
        let regular: @MainActor (CGEventType, CGEvent) -> Void
        var late = false
        @MainActor func send(_ type: CGEventType, at point: CGPoint = .zero) throws {
            let event = try mouseValue(type, at: point)
            press(type, event)
            if !late { regular(type, event) }
        }
    }
    @MainActor func open(_ fixture: Fixture, _ sink: Sink, excluded: [String] = [],
                         permissions: @escaping () -> CapturePermissions) throws -> (CaptureSession, Pair) {
        let session = local(sink, excluded: excluded, permissions: permissions)
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: fixture.window)
        let press = try session.watchOwnPress()
        return (session, Pair(press: press, regular: try session.watchOwnMouse(window: fixture.window).event))
    }

    try withHiddenWindow(app) { fixture in
        let other = Fixture("Second window")
        app.setAccessibilityWindows([fixture.window, other.window])
        app.fixtureHit = fixture.button.cell
        app.fixtureFocus = fixture.button.cell
        defer { app.fixtureHit = nil }

        // The application reacts before the main run loop gets a turn.
        let sink = Sink()
        let (session, pair) = try open(fixture, sink, permissions: { granted })
        try pair.send(.leftMouseDown)
        app.fixtureHit = fixture.text
        try pair.send(.leftMouseUp)
        drain(0.5)
        try check("a control replaced before the main loop runs stays the target of one complete click",
                  clicks(sink).count == 1 && clicks(sink)[0].body["mouse"]?["target"]?["role"] == .string("AXButton") &&
                  clicks(sink)[0].mode != nil && session.mouseRegistration.totals["matched"] == 1 &&
                  session.mouseRegistration.totals["kept"] == nil)

        // The pressed control leaves its window altogether.
        app.fixtureHit = fixture.button.cell
        try pair.send(.leftMouseDown)
        let parent = fixture.button.superview
        app.fixtureFocus = fixture.text
        fixture.button.removeFromSuperview()
        try pair.send(.leftMouseUp)
        drain(0.5)
        try check("a click that removes its own control keeps the control's label",
                  clicks(sink).count == 2 && clicks(sink)[1].body["mouse"]?["target"]?["title"] == .string("Test button"))
        parent?.addSubview(fixture.button)
        app.fixtureFocus = fixture.button.cell
        try session.stop()

        // A new window takes focus. The regular observer is retired with
        // its queued release, as on a real window change.
        let moved = Sink()
        let (second, opening) = try open(fixture, moved, permissions: { granted })
        try opening.send(.leftMouseDown)
        try opening.send(.leftMouseUp)
        app.fixtureWindow = other.window
        app.fixtureFocus = other.button.cell
        try second.captureOwnAX(window: other.window)
        drain(0.5)
        let kinds = moved.events.map(\.kind)
        try check("a click that opens a window is written once, before that window and without a tree",
                  clicks(moved).count == 1 && clicks(moved)[0].mode == nil &&
                  clicks(moved)[0].body["window"]?["title"] == .string(fixture.window.title) &&
                  clicks(moved)[0].body["mouse"]?["target"]?["title"] == .string("Test button") &&
                  kinds.firstIndex(of: "mouse.click")! < kinds.lastIndex(of: "window.changed")! &&
                  second.mouseRegistration.totals["kept"] == 1)
        try second.stop()
        app.fixtureWindow = fixture.window
        app.fixtureFocus = fixture.button.cell

        // First click into a window that no observation has reviewed.
        let first = Sink()
        let fresh = local(first, permissions: { granted })
        try fresh.start(pollingInterval: nil)
        let only = try fresh.watchOwnPress()
        let down = try mouseValue(.leftMouseDown), up = try mouseValue(.leftMouseUp)
        only(.leftMouseDown, down)
        only(.leftMouseUp, up)
        drain(0.5)
        try check("an unreviewed window yields the role alone, never a label",
                  clicks(first).count == 1 && clicks(first)[0].body["mouse"]?["target"]?["role"] == .string("AXButton") &&
                  clicks(first)[0].body["mouse"]?["target"]?["title"] == nil)
        try fresh.stop()

        // Distance alone separates the two gestures.
        let travel = Sink()
        let (third, gesture) = try open(fixture, travel, permissions: { granted })
        var silent = gesture
        silent.late = true
        for distance in [5.9, 6.0] {
            try silent.send(.leftMouseDown)
            try silent.send(.leftMouseUp, at: CGPoint(x: distance, y: 0))
            drain(0.5)
        }
        try check("under six units is a click and six or more is a drag",
                  travel.events.filter { $0.kind.hasPrefix("mouse.") }.map(\.kind) == ["mouse.click", "mouse.drag"] &&
                  travel.last?.body["mouse"]?["origin"]?["element"]?["title"] == .string("Test button"))
        try silent.send(.rightMouseDown)
        try silent.send(.rightMouseUp)
        try third.stop()
        try check("stopping first writes a completed gesture", travel.events.suffix(2).map(\.kind) == ["mouse.context_menu", "session.ended"])

        // Vetoes hold on this path as well.
        for mode in ["title", "secure", "permission", "pause"] {
            let blocked = Sink()
            var rights = granted
            let title = fixture.window.title
            let (s, p) = try open(fixture, blocked, excluded: ["^Restricted"], permissions: { rights })
            var alone = p
            alone.late = true
            let field = NSSecureTextField(frame: .zero)
            if mode == "title" { fixture.window.title = "Restricted" }
            if mode == "secure" { fixture.window.contentView?.addSubview(field) }
            if mode == "pause" { s.pause() }
            let through = mode == "secure" ? p : alone
            try through.send(.leftMouseDown)
            try through.send(.leftMouseUp)
            if mode == "permission" { rights = CapturePermissions(accessibilityTrusted: true, secureInput: true) }
            drain(0.5)
            try check("no click is written after a \(mode) veto", clicks(blocked).isEmpty)
            field.removeFromSuperview()
            fixture.window.title = title
            rights = granted
            try s.stop()
            try check("stop writes none either after a \(mode) veto", clicks(blocked).isEmpty)
        }
    }
}
