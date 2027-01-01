import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore
/// Helper
@MainActor
func siteRuleChecks(_ app: FixtureApplication) throws {
    try unreadAddressChecks(app)
    try besidePageChecks(app)
    try earlyChecks(app)
}

/// A page that names its address counts from the first
/// action on, also beside the page and before the window was read as a whole.
/// Spec: capture.md 排除
@MainActor
private func earlyChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, title = window.title, page = NSView(frame: window.contentView!.bounds)
        page.setAccessibilityElement(true)
        page.setAccessibilityRole(.init(rawValue: "AXWebArea"))
        window.contentView?.addSubview(page)
        (app.fixtureHit, app.fixtureFocus) = (fixture.button.cell, fixture.button.cell)
        defer { page.removeFromSuperview(); app.fixtureHit = nil; app.fixtureFocus = fixture.text; window.title = title }
        let block = try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["books.invalid"])
        for (address, review, kept) in [("https://books.invalid/", false, false), ("https://books.invalid/", true, false),
                                        ("https://news.invalid/", true, true), (nil, true, true)] as [(String?, Bool, Bool)] {
            page.setAccessibilityURL(address.flatMap(URL.init(string:)))
            window.title = "Early title"
            let sink = Sink(), session = daily(sink, name: "com.google.Chrome", sites: block)
            try session.start(pollingInterval: nil)
            let send = try session.watchOwnPress()
            session.announceOwnWindow(try ownElement(kAXFocusedWindowAttribute))
            send(.scrollWheel, try specWheel(-10))
            settle(0.8)
            if review { try session.captureOwnAX(window: window); settle(0.8) }
            try session.stop()
            try check("actions beside \(address ?? "a page without an address") before the window is read\(review ? "" : ", which never happens"): \(kept ? "kept" : "nothing")",
                      try kept ? sink.rows("mouse.scroll").count == 1 : sink.events.map(\.kind) == ["session.started", "session.ended"] && !sink.contains("Early title"))
        }
        // The page changes in a window that was read before.
        page.setAccessibilityURL(URL(string: "https://news.invalid/"))
        let sink = Sink(), session = daily(sink, name: "com.google.Chrome", sites: block)
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: window)
        let send = try session.watchOwnPress()
        window.title = "Statement"
        page.setAccessibilityURL(URL(string: "https://books.invalid/"))
        send(.keyDown, try specKey(8, "c", .maskCommand))
        settle(0.5)
        try session.captureOwnAX(window: window)
        settle(0.5)
        try session.stop()
        try check("nor does an earlier page lend its permission", try !sink.contains("Statement") && sink.rows("keyboard.shortcut").isEmpty)
    }
}

/// A website rule reaches as far as an address can be
/// read. Without one the application rule alone decides, in every browser.
/// Spec: capture.md 排除, 不记什么
@MainActor
private func unreadAddressChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, title = window.title
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil; app.fixtureFocus = fixture.text; window.title = title; window.setAccessibilityDocument(nil) }
        let page = NSView(frame: window.contentView!.bounds)
        page.setAccessibilityElement(true)
        page.setAccessibilityRole(.init(rawValue: "AXWebArea"))
        let text = NSAccessibilityElement()
        text.setAccessibilityRole(.staticText)
        text.setAccessibilityValue("Words of the page")
        text.setAccessibilityParent(page)
        text.setAccessibilityWindow(window)
        page.setAccessibilityChildren([text])
        window.contentView?.addSubview(page)
        defer { page.removeFromSuperview() }

        /// Opens the page and clicks, through both readers.
        @MainActor func record(_ rules: WebsitePolicy, _ name: String) throws -> Sink {
            let sink = Sink(), session = daily(sink, name: name, sites: rules)
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            let press = try session.watchOwnPress()
            for type in [CGEventType.leftMouseDown, .leftMouseUp] { press(type, try mouseValue(type)) }
            settle(0.5)
            try session.stop()
            return sink
        }
        func whole(_ sink: Sink) throws -> Bool { try sink.contains("Words of the page") && sink.rows("mouse.click").count == 1 }
        func nothing(_ sink: Sink) -> Bool { sink.events.map(\.kind) == ["session.started", "session.ended"] }

        let block = try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["bank.invalid"])
        let only = try WebsitePolicy(defaultBehavior: .deny, allowedDomains: ["books.invalid"])
        for name in ["com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox"] {
            page.setAccessibilityURL(nil)
            try check("\(name): a page without a readable address is recorded under both kinds of rule",
                      try whole(record(block, name)) && whole(record(only, name)))
            page.setAccessibilityURL(URL(string: "https://my.bank.invalid/account"))
            try check("\(name): a page whose address is excluded is not", try nothing(record(block, name)) && nothing(record(only, name)))
            page.setAccessibilityURL(nil)
            window.title = "Notes - Private Browsing"
            try check("\(name): a private window is not, address or none", try nothing(record(block, name)) && nothing(record(only, name)))
            window.title = title
        }
        // The window names the page that did not name itself.
        window.setAccessibilityDocument("https://bank.invalid/account")
        try check("an excluded address that the window gives still counts", try nothing(record(block, "com.google.Chrome")))
        window.setAccessibilityDocument(nil)
        // Readable addresses that are not a plain site.
        for (address, blocked, listed) in [("about:blank", true, false), ("https://name:word@bank.invalid/", false, false),
                                           ("blob:https://bank.invalid/1", false, false), ("view-source:https://bank.invalid/", false, false),
                                           ("blob:https://books.invalid/1", true, true)] {
            page.setAccessibilityURL(URL(string: address))
            try check("\(address): the site in it decides, or the default where there is none",
                      try whole(record(block, "com.google.Chrome")) == blocked && whole(record(only, "com.google.Chrome")) == listed)
        }
    }
}

/// The rule covers the page and what is done in its
/// window, on every route. The page's own address decides, not one named in it.
/// Spec: capture.md 排除
@MainActor
private func besidePageChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window
        defer { app.fixtureHit = nil; app.fixtureFocus = fixture.text; window.setAccessibilityDocument(nil) }
        @MainActor func page(_ address: String?, holding: NSAccessibilityElement? = nil) -> (NSView, NSAccessibilityElement) {
            let page = NSView(frame: window.contentView!.bounds), item = NSAccessibilityElement()
            page.setAccessibilityElement(true)
            page.setAccessibilityRole(.init(rawValue: "AXWebArea"))
            page.setAccessibilityURL(address.flatMap(URL.init(string:)))
            item.setAccessibilityRole(.button)
            item.setAccessibilityTitle("In the page")
            item.setAccessibilityParent(page)
            item.setAccessibilityWindow(window)
            page.setAccessibilityChildren([item] + (holding.map { [$0] } ?? []))
            return (page, item)
        }
        let block = try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["books.invalid"])
        /// What every route writes about one control.
        @MainActor func record(on hit: AnyObject?) throws -> Sink {
            let sink = Sink(), session = daily(sink, name: "com.apple.Safari", sites: block)
            app.fixtureHit = hit
            app.fixtureFocus = hit
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            let send = try session.watchOwnPress()
            for type in [CGEventType.leftMouseDown, .leftMouseUp] { send(type, try mouseValue(type)) }
            send(.keyDown, try specKey(8, "c", .maskCommand))
            send(.keyDown, try specKey(0, "a"))
            send(.scrollWheel, try specWheel(-10))
            session.announceOwnWindow(try ownElement(kAXFocusedWindowAttribute))
            settle(1.8)
            try session.stop()
            return sink
        }
        let all = ["keyboard.shortcut", "keyboard.text_input", "local.interface_snapshot", "mouse.click", "mouse.scroll"]
        for (address, native, blocked) in [("https://books.invalid/a", nil, true), ("https://my.books.invalid/a", "file:///tmp/notes.txt", true),
                                           ("https://news.invalid/a", nil, false), (nil, "https://books.invalid/", true),
                                           (nil, nil, false)] as [(String?, String?, Bool)] {
            let (view, inside) = page(address)
            window.contentView?.addSubview(view)
            window.setAccessibilityDocument(native)
            for (place, hit) in [("beside", fixture.button.cell as AnyObject?), ("in", inside)] {
                let sink = try record(on: hit), kinds = Set(sink.events.map(\.kind))
                try check("page \(address ?? "unread"), window \(native ?? "none"), \(place) it: \(blocked ? "nothing" : "every route")",
                          blocked ? kinds == ["session.started", "session.ended"] : all.allSatisfy(kinds.contains))
            }
            view.removeFromSuperview()
        }
        window.setAccessibilityDocument(nil)
        // A page that shows a part of an excluded one is still the page it says.
        let (inner, _) = page("https://books.invalid/embedded")
        let frame = NSAccessibilityElement()
        frame.setAccessibilityRole(.init(rawValue: "AXWebArea"))
        frame.setAccessibilityURL(URL(string: "https://books.invalid/embedded"))
        frame.setAccessibilityChildren(inner.accessibilityChildren())
        let inFrame = inner.accessibilityChildren()?.first as? NSAccessibilityElement
        inFrame?.setAccessibilityParent(frame)
        let (outer, inOuter) = page("https://news.invalid/", holding: frame)
        frame.setAccessibilityParent(outer)
        frame.setAccessibilityWindow(window)
        window.contentView?.addSubview(outer)
        for hit in [inOuter, inFrame] {
            try check("the address of the tab decides, not the one of a frame, \(hit === inOuter ? "beside" : "in") that frame", try !record(on: hit).rows("mouse.click").isEmpty)
        }
        for (address, listed) in [("data:text/html,https://books.invalid/", false), ("blob:https://books.invalid/1", true),
                                  ("about:reader?url=https%3A%2F%2Fbooks.invalid%2F", true)] {
            outer.setAccessibilityURL(URL(string: address))
            try check("\(address): \(listed ? "a known wrapper names the site" : "an address in the content does not")",
                      try record(on: inOuter).rows("mouse.click").isEmpty == listed)
        }
        outer.removeFromSuperview()
    }
}
