import AppKit
import RecorderCapture
import RecorderStore

/// Two objects with one title each time,
/// observed once each. Through the interface and through a click alone.
/// Spec: capture.md 能找回源头的线索
@MainActor
func clueChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        window.title = "报告"
        defer { app.fixtureHit = nil; app.fixtureFocus = fixture.text; window.title = "Hidden self check" }

        /// The rows of a window that is opened, then clicked.
        @MainActor func observe() throws -> [Event] {
            let sink = Sink(), session = daily(sink)
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            let press = try session.watchOwnPress()
            for type in [CGEventType.leftMouseDown, .leftMouseUp] { press(type, try mouseValue(type)) }
            settle(0.5)
            try session.stop()
            let rows = sink.events.filter { !$0.kind.hasPrefix("session.") }
            guard rows.map(\.kind) == ["local.interface_snapshot", "mouse.click"],
                  rows.allSatisfy({ $0.body["window"]?["title"] == .string("报告") }) else { throw Failed(label: "clue fixture") }
            return rows
        }
        func all(_ rows: [Event], _ test: (Event) -> Bool) -> Bool { rows.allSatisfy(test) }

        let bare = try observe()
        try check("a window with a title alone names the missing identifiers",
                  all(bare) { $0.body["clues"] == .object(["unknown": .array(["url", "document", "windowIdentifier"].map(JSONValue.string))]) &&
                      $0.body["window"]?["url"] == nil && $0.body["app"] != nil && $0.body["observed"] != nil })

        for path in ["/Volumes/example/甲/报告.txt", "/Volumes/example/乙/报告.txt"] {
            window.representedURL = URL(fileURLWithPath: path)
            let rows = try observe(), expected = URL(fileURLWithPath: path).absoluteString
            try check("two files of one name differ by their path, and the row says where it came from",
                      all(rows) { $0.body["window"]?["url"] == .string(expected) && $0.body["clues"]?["urlFrom"] == .string("AXWindow.AXDocument") &&
                          $0.body["clues"]?["unknown"] == nil })
        }
        window.representedURL = nil

        for channel in ["channel-C1", "channel-C2"] {
            window.setAccessibilityIdentifier(channel)
            try check("two channels of one name differ by the identifier the application gives",
                      all(try observe()) { $0.body["clues"]?["windowIdentifier"] == .string(channel) &&
                          $0.body["clues"]?["unknown"] == .array([.string("url"), .string("document")]) })
        }
        window.setAccessibilityIdentifier("")

        // One window, one title. The page also links to the other address.
        let page = NSView(frame: fixture.window.contentView?.bounds ?? .zero), link = NSView(frame: .zero)
        page.setAccessibilityElement(true)
        page.setAccessibilityRole(.init(rawValue: "AXWebArea"))
        page.setAccessibilityTitle("报告")
        link.setAccessibilityElement(true)
        link.setAccessibilityRole(.link)
        link.setAccessibilityTitle("另一篇")
        let button = NSButton(title: "In page", target: nil, action: nil)
        fixture.window.contentView?.addSubview(page)
        page.addSubview(link)
        page.addSubview(button)
        page.setAccessibilityChildren([link, button])
        app.fixtureHit = button.cell
        app.fixtureFocus = button.cell
        defer { page.removeFromSuperview() }
        let addresses = ["https://one.invalid/报告".addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)!, "https://two.invalid/b"]
        for (own, other) in [(addresses[0], addresses[1]), (addresses[1], addresses[0])] {
            page.setAccessibilityURL(URL(string: own))
            link.setAccessibilityURL(URL(string: other))
            let rows = try observe()
            try check("two tabs of one title differ by the address of the page, never by a link in it",
                      all(rows) { $0.body["window"]?["url"] == .string(own) && $0.body["clues"] == .object(["urlFrom": .string("AXWebArea.AXURL")]) })
        }
    }
}
