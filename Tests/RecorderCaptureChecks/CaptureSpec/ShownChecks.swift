import AppKit
import RecorderCapture
import RecorderStore

/// Everything the window hands over is kept.
/// What was confirmed to be on the screen is marked, the rest is unknown.
/// Spec: capture.md 窗口里记多少
/// Spec: concepts.md 窗口和内容
@MainActor
func shownChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window
        app.fixtureFocus = fixture.button.cell
        defer { app.fixtureFocus = fixture.text }
        func run(_ value: JSONValue?) -> [[Int]] {
            guard case .array(let runs)? = value else { return [] }
            return runs.map { run in
                guard case .array(let pair) = run else { return [] }
                return pair.compactMap { if case .int(let n) = $0 { return Int(n) } else { return nil } }
            }
        }
        /// The text of the rows that a field lists.
        func rows(_ event: Event?, _ name: String) -> [String] {
            let lines = (event?.text ?? "").split(separator: "\n").map(String.init)
            return run(event?.body["shown"]?[name]).flatMap { ($0[0]..<$0[0] + $0[1]).map { lines[$0] } }
        }
        // The page is as tall as a long article, in a window of 210 points.
        let origin = window.convertPoint(toScreen: .zero), height = NSScreen.screens[0].frame.maxY
        let area = CGRect(x: origin.x, y: height - origin.y - 210, width: 400, height: 210)
        func paragraph(_ text: String, at y: CGFloat, _ parent: NSView) -> NSAccessibilityElement {
            let item = NSAccessibilityElement()
            item.setAccessibilityRole(.staticText)
            item.setAccessibilityValue(text)
            item.setAccessibilityParent(parent)
            item.setAccessibilityWindow(window)
            // AppKit measures from the bottom of the first screen.
            item.setAccessibilityFrame(NSRect(x: area.minX + 10, y: height - area.minY - y - 20, width: 300, height: 20))
            return item
        }
        let page = NSView(frame: window.contentView!.bounds)
        page.setAccessibilityElement(true)
        page.setAccessibilityRole(.init(rawValue: "AXWebArea"))
        page.setAccessibilityURL(URL(string: "https://article.invalid/long"))
        window.contentView?.addSubview(page)
        defer { page.removeFromSuperview() }
        let first = paragraph("First screen", at: 20, page), edge = paragraph("On the edge", at: 200, page)
        let far = paragraph("Far below", at: 12_000, page), claims = paragraph(String(repeating: "far too long ", count: 900), at: 60, page)
        page.setAccessibilityChildren([first, edge, far, claims])

        let screen = CGRect(x: area.minX - 100, y: area.minY - 100, width: 2000, height: 1400)
        @MainActor func observe(_ displays: [CGRect]?) throws -> Event? {
            let sink = Sink(), session = daily(sink)
            session.ownDisplays = { displays }
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            try session.stop()
            return sink.events.first { $0.body["ax"] != nil }
        }
        let read = try observe([screen])
        try check("the whole page is kept, and only what was confirmed to be on the screen is marked",
                  read?.text?.contains("First screen") == true && read?.text?.contains("Far below") == true &&
                  rows(read, "rows").contains { $0.contains("First screen") } && !rows(read, "rows").contains { $0.contains("Far below") })
        try check("a paragraph cut by the edge is unknown, and so is one with more text than room",
                  !rows(read, "rows").contains { $0.contains("On the edge") || $0.contains("far too long") })
        let absent = try observe(nil)
        try check("a window that is on no screen confirms nothing", absent?.text?.contains("First screen") == true && absent?.body["shown"] == nil)

        // Scrolling moves the text, not the tree.
        let sink = Sink(), session = daily(sink)
        session.ownDisplays = { [screen] }
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: window)
        let before = sink.events.count
        settle(0.8)
        try session.captureOwnAX(window: window)
        try check("an unchanged screen is not written again", sink.events.count == before)
        for (item, y) in [(first, -11_900.0), (far, 80)] { item.setAccessibilityFrame(NSRect(x: area.minX + 10, y: height - area.minY - y - 20, width: 300, height: 20)) }
        settle(0.8)
        try session.captureOwnAX(window: window)
        let bytes = try JSONSerialization.data(withJSONObject: sink.last?.json ?? [:]).count
        try check("after scrolling, a small record says what is on the screen now",
                  sink.events.count == before + 1 && sink.last?.body["ax"]?["edits"] == .array([]) && bytes < 1000 &&
                  run(sink.last?.body["shown"]?["rows"]) != run(sink.events[before - 1].body["shown"]?["rows"]))
        try session.stop()
    }
}
