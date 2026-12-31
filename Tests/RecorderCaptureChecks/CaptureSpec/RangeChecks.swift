import AppKit
import RecorderCapture
import RecorderStore
/// Spec: capture.md 记哪些窗口, 开关
@MainActor
func rangeChecks(_ app: FixtureApplication) throws {
    // Nothing here presses, sets, scrolls or posts. The scan reads the sources.
    try checkNoPosting()
    // Without the first group nothing is looked for.
    let off = CaptureSession(configuration: CaptureConfiguration(bundleIdentifiers: [], settlesBursts: true), sink: Sink(), source: .system)
    try off.start(pollingInterval: 0.5)
    try check("a session that covers no application does not go through them", !off.polls)
    try off.stop()
    try withHiddenWindow(app) { fixture in
        let window = fixture.window
        app.fixtureFocus = fixture.button.cell
        defer { app.fixtureFocus = fixture.text }
        let page = NSView(frame: window.contentView!.bounds)
        page.setAccessibilityElement(true)
        page.setAccessibilityRole(.init(rawValue: "AXWebArea"))
        page.setAccessibilityURL(URL(string: "https://news.invalid/today"))
        window.contentView?.addSubview(page)
        defer { page.removeFromSuperview() }
        func paragraph(_ text: String) -> NSAccessibilityElement {
            let item = NSAccessibilityElement()
            item.setAccessibilityRole(.staticText)
            item.setAccessibilityValue(text)
            item.setAccessibilityParent(page)
            item.setAccessibilityWindow(window)
            return item
        }
        let first = paragraph("Loading")
        page.setAccessibilityChildren([first])
        let sink = Sink(), session = daily(sink)
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: window)
        settle(0.9)
        // The page alone acts from here. No notification, no click, no key.
        page.setAccessibilityChildren([first, paragraph("Arrived by itself")])
        try session.captureOwnAX(window: window)
        try session.stop()
        let arrived = sink.events.filter { String(describing: $0.json).contains("Arrived by itself") }
        try check("a page in front that adds a paragraph by itself is recorded with it",
                  arrived.count == 1 && arrived[0].kind == "local.interface_snapshot" && arrived[0].body["input"] == nil)
    }
}
