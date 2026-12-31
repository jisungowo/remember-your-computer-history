import AppKit
import RecorderCapture
import RecorderStore

/// How long a window was in front shows even if what came next is not
/// recorded, without a word about what that was.
/// Spec: capture.md 记录项, 排除
@MainActor
func leavingChecks(_ app: FixtureApplication) throws {
    let chrome = "com.google.Chrome"
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, title = window.title
        let other = Fixture("Page - Incognito", deferCreation: false)
        let page = NSView(frame: window.contentView!.bounds)
        page.setAccessibilityElement(true)
        page.setAccessibilityRole(.init(rawValue: "AXWebArea"))
        page.setAccessibilityURL(URL(string: "https://news.invalid/"))
        window.contentView?.addSubview(page)
        app.setAccessibilityWindows([window, other.window])
        @MainActor func go(_ place: Fixture) { (app.fixtureWindow, app.fixtureFocus) = (place.window, place.text) }
        defer { page.removeFromSuperview(); app.setAccessibilityWindows([window]); go(fixture); window.title = title }
        @MainActor func start(_ sites: WebsitePolicy? = nil) throws -> (Sink, CaptureSession) {
            go(fixture)
            let sink = Sink(), session = daily(sink, name: chrome, sites: sites)
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            return (sink, session)
        }
        /// The row, which names the window before and nothing else.
        func ended(_ sink: Sink, _ count: Int = 1) throws -> Event? {
            let rows = sink.rows("local.front_ended"), seen = sink.events.first { $0.body["window"] != nil }
            guard rows.count == count, try !sink.contains("Incognito"), try !sink.contains("bank") else { return nil }
            return rows.first { $0.own.keys.sorted() == ["app", "window"] && $0.own["window"] == .object(["windowID": seen?.body["window"]?["windowID"] ?? .null]) }
        }
        func tick(_ event: Event?) -> Int64 {
            guard case .int(let value)? = event?.body["observed"]?["tick"] else { return 0 }
            return value
        }

        // An application that is left out comes to the front.
        let (away, leaving) = try start()
        try leaving.capture(window: window, isFrontmost: false)
        let moment = Moment.now.tick
        try leaving.capture(window: window, isFrontmost: false)
        let early = away.rows("local.front_ended").isEmpty
        settle(1)
        for _ in 0..<3 { try leaving.capture(window: window, isFrontmost: false) }
        let row = try ended(away)
        try check("an application that is left out ends the window before, at the time it was left", early && row != nil && abs(tick(row) - moment) < 300_000)
        try leaving.captureOwnAX(window: window)
        try check("and the way back is recorded", away.last?.kind == "window.changed")
        try leaving.capture(window: window, isFrontmost: false)
        settle(0.2)
        try leaving.captureOwnAX(window: window)
        settle(1)
        try leaving.captureOwnAX(window: window)
        try check("a moment between two windows is none", away.rows("local.front_ended").count == 1)
        // Nobody looked in between, and the window is back by the next look.
        try leaving.capture(window: window, isFrontmost: false)
        let gone = Moment.now.tick
        settle(1)
        let known = away.events.count
        try leaving.captureOwnAX(window: window)
        try check("gone for longer than that shows, also if it is back by the next look", away.events.dropFirst(known).map(\.kind) == ["local.front_ended", "window.changed"] && abs(tick(away.rows("local.front_ended").last) - gone) < 300_000)
        // One that is known to be another application, for however short a time.
        try leaving.capture(window: window, isFrontmost: false, otherInFront: true)
        try leaving.captureOwnAX(window: window)
        try check("another application that is not recorded shows at once", away.events.suffix(2).map(\.kind) == ["local.front_ended", "window.changed"] && away.rows("local.front_ended").count == 3)
        try leaving.capture(window: window, isFrontmost: false)
        let second = Moment.now.tick
        settle(1)
        try leaving.capture(window: window, isFrontmost: false)
        try leaving.stop()
        try check("the next time counts from its own beginning", abs(tick(away.rows("local.front_ended").last) - second) < 300_000)

        // A private window of the same browser.
        let (hidden, turning) = try start()
        go(other)
        for _ in 0..<3 { try turning.captureOwnAX(window: other.window) }
        let kept = try ended(hidden) != nil
        go(fixture)
        try turning.captureOwnAX(window: window)
        try turning.stop()
        try check("so does a private window", kept && hidden.events.suffix(2).map(\.kind) == ["window.changed", "session.ended"])

        // The page in the same window changes to a site that is left out.
        let (site, browsing) = try start(WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["bank.invalid"]))
        page.setAccessibilityURL(URL(string: "https://bank.invalid/"))
        for _ in 0..<4 { settle(0.4); try browsing.captureOwnAX(window: window) }
        let left = try ended(site) != nil
        page.setAccessibilityURL(URL(string: "https://news.invalid/"))
        // A refused page is not read again at once.
        for _ in 0..<14 where site.rows("window.changed").isEmpty { settle(0.5); try browsing.captureOwnAX(window: window) }
        try browsing.stop()
        try check("and a page that is left out, in the same window", left && site.rows("window.changed").count == 1)

        // A password field is part of a window that is still in front.
        let (form, typing) = try start(), secret = NSSecureTextField(string: "SECRET")
        window.contentView?.addSubview(secret)
        app.fixtureFocus = secret.cell
        for _ in 0..<3 { settle(0.4); try typing.captureOwnAX(window: window) }
        secret.removeFromSuperview()
        try typing.stop()
        try check("a password field does not", form.rows("local.front_ended").isEmpty)
    }
}
