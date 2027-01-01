import AppKit
import ApplicationServices
@testable import RecorderCapture
import RecorderStore

/// Not every browser says in the title that a window is private, and every
/// language has its own word for it. Ordinary pages about it are kept.
/// Spec: capture.md 不记什么, 承诺和目标
@MainActor
func privateNameChecks(_ app: FixtureApplication) throws {
    let arc = "company.thebrowser.Browser", mark = "PRIVATE-MARK"
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, title = window.title
        app.fixtureHit = fixture.text
        fixture.text.string = mark
        defer { app.fixtureHit = nil; window.title = title; window.setAccessibilityIdentifier(nil); fixture.text.string = "sample-v1" }
        /// What every route writes about the window as it is now.
        @MainActor func record(_ name: String) throws -> Sink {
            let sink = Sink(), session = daily(sink, name: name)
            try session.start(pollingInterval: nil)
            let send = try session.watchOwnPress()
            session.announceOwnWindow(try ownElement(kAXFocusedWindowAttribute))
            try session.captureOwnAX(window: window)
            for type in [CGEventType.leftMouseDown, .leftMouseUp] { send(type, try mouseValue(type)) }
            send(.keyDown, try specKey(8, "c", .maskCommand))
            send(.keyDown, try specKey(0, "a"))
            send(.scrollWheel, try specWheel(-10))
            settle(1.3)
            try session.captureOwnAX(window: window)
            try session.stop()
            return sink
        }
        func nothing(_ sink: Sink) -> Bool { sink.events.map(\.kind) == ["session.started", "session.ended"] }
        for (identifier, name, hidden) in [("bigIncognitoBrowserWindow-5F2C", arc, true), ("littleIncognitoBrowserWindow-1", arc, true), ("bigBrowserWindow-5F2C", arc, false),
                                           ("privateNotesWindow", "com.example.notes", false)] {
            window.setAccessibilityIdentifier(identifier)
            let sink = try record(name)
            try check("\(name), \(identifier): \(hidden ? "nothing is recorded" : "an ordinary window")",
                      try hidden ? nothing(sink) : sink.contains(mark) && sink.typed == ["a"] && sink.rows("mouse.click").count == 1 && sink.rows("mouse.scroll").count == 1)
        }
        // One that comes after an ordinary window only ends that one.
        window.setAccessibilityIdentifier("bigBrowserWindow-1")
        fixture.text.string = "ordinary"
        let sink = Sink(), session = daily(sink, name: arc)
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: window)
        window.setAccessibilityIdentifier("bigIncognitoBrowserWindow-2")
        fixture.text.string = mark
        for _ in 0..<3 { try session.captureOwnAX(window: window) }
        try session.stop()
        try check("a private window known by its identifier ends the one before",
                  try sink.rows("local.front_ended").count == 1 && !sink.contains(mark))
        window.setAccessibilityIdentifier(nil)
        fixture.text.string = mark

        for (name, hidden) in [("Nova guia - Google Chrome (Modo anônimo)", true), ("Nuova scheda — Navigazione anonima", true), ("Новая вкладка — Приватный просмотр", true),
                               ("Yeni sekme (Gizli mod)", true), ("新标签页 - Google Chrome（无痕）", true), ("Neuer Tab - Google Chrome (Anonym)", true),
                               ("Anonym spenden - Google Chrome", false), ("Private API docs - Google Chrome", false), ("Gizli bahçe - Google Chrome", false)] {
            window.title = name
            let sink = try record("com.google.Chrome")
            try check("\"\(name)\" is \(hidden ? "private" : "an ordinary page")", try hidden ? nothing(sink) : sink.contains(mark))
        }
    }
}

/// Typing a password leaves out the keys and what the field holds. The page
/// around it, a login page for one, is recorded like any other.
/// Spec: capture.md 承诺和目标, 不记什么, 没记到或只记到一部分
@MainActor
func passwordChecks(_ app: FixtureApplication) throws {
    let mark = "PASSWORD-MARK", pause = CaptureSession.streamPause
    CaptureSession.streamPause = .milliseconds(750)
    defer { CaptureSession.streamPause = pause; SecretFields.shared.removeAll() }
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, name = NSTextField(string: ""), secret = NSSecureTextField(string: ""), hint = NSTextField(labelWithString: "Eight characters or more")
        name.setAccessibilityLabel("User name")
        secret.setAccessibilityLabel("Password")
        for (n, view) in [name, secret, hint].enumerated() {
            view.frame = NSRect(x: 10, y: 130 + 25 * n, width: 200, height: 22)
            window.contentView?.addSubview(view)
        }
        var secure: Bool? = false
        @MainActor func go(_ focus: AnyObject?) { app.fixtureFocus = focus; app.fixtureHit = focus }
        defer { for view in [name, secret, hint] { view.removeFromSuperview() }; app.fixtureHit = nil; app.fixtureFocus = fixture.text }
        @MainActor func start() throws -> (Sink, CaptureSession) {
            let sink = Sink()
            let session = daily(sink, permissions: { CapturePermissions(accessibilityTrusted: true, secureInput: secure, inputMonitoring: true) })
            try session.start(pollingInterval: nil)
            return (sink, session)
        }
        func gaps(_ event: Event?) -> [JSONValue] { if case .array(let list)? = event?.body["missing"] { return list } else { return [] } }
        let keys = JSONValue.object(["part": .string("keyboard"), "reason": .string("excluded")])
        // Not every field turns on secure input, and not at once.
        for state in [false, true, nil] as [Bool?] {
            (secure, name.stringValue, secret.stringValue, hint.stringValue) = (false, "", "", "Eight characters or more")
            go(name.cell)
            let (sink, session) = try start()
            try session.captureOwnAX(window: window)
            let send = try session.watchOwnPress()
            for letter in ["a", "d", "a"] { send(.keyDown, try specKey(0, letter)) }
            name.stringValue = "ada"
            send(.keyDown, try specKey(48, "\t"))
            settle(0.8)
            try session.captureOwnAX(window: window)
            // Both readers of a click get it, as they do from the system.
            let pointer = try session.watchOwnMouse(window: window).event
            go(secret.cell)
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let event = try mouseValue(type)
                send(type, event)
                pointer(type, event)
            }
            secure = state
            for letter in ["x", "y", "z"] { send(.keyDown, try specKey(0, letter)) }
            send(.keyDown, try specKey(9, "v", .maskCommand))
            secret.stringValue = mark
            hint.stringValue = "The page answers"
            send(.scrollWheel, try specWheel(-10))
            for _ in 0..<8 { settle(0.8); try session.captureOwnAX(window: window) }
            let typed = sink.typed, commands = sink.rows("keyboard.shortcut").count, page = sink.rows("local.interface_snapshot").last
            let click = sink.rows("mouse.click").first
            if state != false { try check("the keyboard is said to be off meanwhile, the rest is not", session.status.keyboard == .suspended && session.status.state == .running) }
            try check("secure input \(state.map(String.init) ?? "unknown"): the user name, the page and what it answers are recorded",
                      try sink.contains("ada") && sink.contains("Eight characters or more") && sink.contains("The page answers") && typed == ["ada"] && sink.rows("mouse.scroll").count == 1)
            try check("neither the password nor a key typed into it", try commands == 1 && !sink.contains(mark) && !typed.joined().contains("x"))
            try check("the field is named, without its value, and the missing keys too",
                      click?.body["mouse"]?["target"]?["description"] == .string("Password") && click?.body["mouse"]?["target"]?["value"] == nil && gaps(page).contains(keys))
            // Back in an ordinary field.
            secure = false
            go(name.cell)
            for _ in 0..<2 { settle(0.8); try session.captureOwnAX(window: window) }
            send(.keyDown, try specKey(0, "b"))
            settle(1.2)
            try session.stop()
            try check("afterwards keys are recorded again", sink.typed.last == "b")
        }

        // A field that does not say what it is for, but turns on secure input.
        (secure, name.stringValue, hint.stringValue) = (true, mark, "Enter the code")
        secret.stringValue = ""
        for focus in [name.cell, nil] {
            app.fixtureFocus = focus
            app.fixtureHit = name.cell
            let (sink, session) = try start()
            try session.captureOwnAX(window: window)
            let send = try session.watchOwnPress()
            for type in [CGEventType.leftMouseDown, .leftMouseUp] { send(type, try mouseValue(type)) }
            settle(0.8)
            try session.captureOwnAX(window: window)
            try session.stop()
            try check("one line with the focus \(focus == nil ? "nowhere" : "in it") counts as a password during secure input, the rest is recorded",
                      try !sink.contains(mark) && sink.contains("Enter the code") && sink.contains("User name") && sink.rows("mouse.click").count == 1)
        }
        // It is the one from then on, wherever the focus goes and however long secure input lasts.
        SecretFields.shared.removeAll()
        (secure, name.stringValue, hint.stringValue) = (true, mark, "Enter the code")
        go(name.cell)
        let (left, leaving) = try start()
        try leaving.captureOwnAX(window: window)
        let after = try leaving.watchOwnPress()
        go(fixture.button.cell)
        for (n, on) in [true, true, false, false].enumerated() {
            secure = on
            hint.stringValue = "Step \(n)"
            settle(0.8)
            try leaving.captureOwnAX(window: window)
        }
        app.fixtureHit = name.cell
        for type in [CGEventType.leftMouseDown, .leftMouseUp] { after(type, try mouseValue(type)) }
        settle(0.8)
        // Coming back to it does not free it at once, for its keys neither.
        app.fixtureFocus = name.cell
        after(.keyDown, try specKey(0, "k"))
        after(.keyDown, try specKey(8, "c", .maskCommand))
        settle(1.2)
        try leaving.stop()
        try check("a field that was one stays one after the focus has left", try !left.contains(mark) && left.contains("Step 3") && left.rows("mouse.click").count == 1 && left.typed.isEmpty && left.rows("keyboard.shortcut").isEmpty)
        // An ordinary field that was only passed on the way is let go again.
        go(name.cell)
        name.stringValue = "ada"
        let (freed, freeing) = try start()
        for _ in 0..<4 { try freeing.captureOwnAX(window: window); hint.stringValue += "."; settle(0.8) }
        try freeing.captureOwnAX(window: window)
        try freeing.stop()
        try check("unless it has the focus for a while without secure input", try freed.contains("ada"))
        // Nobody says where the focus is, but one field says what it is for.
        SecretFields.shared.removeAll()
        (secure, name.stringValue, secret.stringValue, hint.stringValue) = (true, "ada", mark, "Sign in")
        app.fixtureFocus = nil
        let (form, filling) = try start()
        try filling.captureOwnAX(window: window)
        try filling.stop()
        try check("a field that says it is for a password leaves the others alone", try form.contains("ada") && form.contains("Sign in") && !form.contains(mark))
        secret.stringValue = ""

        // It begins in the middle of a run, in the same field.
        secure = false
        name.stringValue = ""
        go(name.cell)
        let (begun, beginning) = try start()
        try beginning.captureOwnAX(window: window)
        let key = try beginning.watchOwnPress()
        key(.keyDown, try specKey(0, "a"))
        secure = true
        key(.keyDown, try specKey(6, "z"))
        secure = false
        settle(1.2)
        try beginning.stop()
        try check("a key during secure input is not added to the ones before", begun.typed == ["a"])
        (secure, name.stringValue) = (true, mark)
        SecretFields.shared.removeAll()
        // Secure input ends while a window is being read.
        go(name.cell)
        let (raced, racing) = try start()
        racing.ownAXBatch = { names, values in
            if names.contains(kAXHelpAttribute) { secure = false }
            return values
        }
        try racing.captureOwnAX(window: window)
        try racing.stop()
        try check("a reading in which secure input changes is not kept", try !raced.contains(mark) && !raced.contains("Enter the code"))
    }
}

/// Whether something may be recorded is asked for the moment it happened, and
/// again once a value has been read.
/// Spec: capture.md 承诺和目标, 不记什么, 排除
@MainActor
func momentChecks(_ app: FixtureApplication) throws {
    let mark = "PRIVATE-MARK", chrome = "com.google.Chrome"
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, text = fixture.text, title = window.title
        var secure = false
        @MainActor func back() {
            (secure, window.title) = (false, title)
            window.setAccessibilityIdentifier(nil)
            window.setAccessibilityDocument(nil)
            text.setAccessibilitySubrole(nil)
            text.string = "sample-v1"
            text.onRead = nil
            (app.fixtureFocus, app.fixtureHit) = (text, text)
            SecretFields.shared.removeAll()
        }
        defer { back(); app.fixtureHit = nil }
        let block = try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["bank.invalid"])
        @MainActor func start(_ sites: WebsitePolicy? = nil) throws -> (Sink, CaptureSession) {
            let sink = Sink()
            let session = daily(sink, name: chrome, sites: sites, permissions: { CapturePermissions(accessibilityTrusted: true, secureInput: secure, inputMonitoring: true) })
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            return (sink, session)
        }
        let states: [(String, WebsitePolicy?, @MainActor () -> Void)] = [
            ("a private window by its identifier", nil, { window.setAccessibilityIdentifier("bigIncognitoBrowserWindow-1") }), ("a private title", nil, { window.title = "Page - Incognito" }),
            ("a password field", nil, { text.setAccessibilitySubrole(.secureTextField) }), ("secure input", nil, { secure = true }),
            ("an excluded site", block, { window.setAccessibilityDocument("https://bank.invalid/") })
        ]
        // The reader is behind, and by the time it gets there all is well again.
        for (name, sites, turn) in states {
            back()
            let (sink, session) = try start(sites)
            let send = try session.watchOwnPress(queued: true)
            send(.keyDown, try specKey(0, "a"))
            settle(0.4)
            session.hold(0.6)
            turn()
            send(.keyDown, try specKey(6, "z"))
            send(.keyDown, try specKey(8, "c", .maskCommand))
            settle(0.3)
            back()
            settle(1.2)
            send(.keyDown, try specKey(1, "s"))
            settle(1.2)
            try session.stop()
            try check("\(name) when the key arrives, not when its turn comes: \(sink.typed)",
                      sink.typed.joined() == "as" && sink.rows("keyboard.shortcut").isEmpty)
        }
        // It turns while the value is being read.
        for (name, sites, turn) in states {
            for typing in [false, true] {
                back()
                let (sink, session) = try start(sites)
                let send = try session.watchOwnPress()
                if typing { send(.keyDown, try specKey(0, "a")) }
                text.string = mark
                text.onRead = { turn() }
                if !typing { for type in [CGEventType.leftMouseDown, .leftMouseUp] { send(type, try mouseValue(type)) } }
                settle(1.3)
                text.onRead = nil
                text.string = "sample-v1"
                try session.stop()
                try check("\(name) while a value is read \(typing ? "after typing" : "for a click"): the value is not written", try !sink.contains(mark))
            }
        }
        // The address is only on the page beside the field.
        back()
        let page = NSView(frame: window.contentView!.bounds)
        page.setAccessibilityElement(true)
        page.setAccessibilityRole(.init(rawValue: "AXWebArea"))
        window.contentView?.addSubview(page)
        defer { page.removeFromSuperview() }
        page.setAccessibilityURL(URL(string: "https://news.invalid/"))
        let (sink, session) = try start(block)
        let send = try session.watchOwnPress()
        for (letters, address) in [("ab", "https://news.invalid/"), ("yz", "https://bank.invalid/"), ("cd", "https://news.invalid/")] {
            page.setAccessibilityURL(URL(string: address))
            for letter in letters { send(.keyDown, try specKey(0, String(letter))) }
        }
        settle(1.3)
        try session.stop()
        try check("keys beside a page that is left out, which only the page itself tells: \(sink.typed)", sink.typed == ["ab", "cd"])
        page.removeFromSuperview()

        // Candidate words, whatever has the focus stays the same.
        let list = NSAccessibilityElement(), word = NSAccessibilityElement()
        for (item, role, parent) in [(list, NSAccessibility.Role.list, window.contentView! as Any), (word, .staticText, list)] {
            item.setAccessibilityRole(role)
            item.setAccessibilityParent(parent)
            item.setAccessibilityWindow(window)
        }
        list.setAccessibilityChildren([word])
        list.setAccessibilitySelectedChildren([word])
        app.fixtureFocus = list
        let element = try ownElement(kAXFocusedUIElementAttribute)
        for (name, sites, turn) in states where name != "a password field" {
            back()
            word.setAccessibilityValue("候选")
            let (words, picking) = try start(sites)
            _ = try picking.watchOwnPress()
            let announce = try picking.watchOwnCandidates()
            announce(element)
            turn()
            word.setAccessibilityValue(mark)
            announce(element)
            back()
            settle(1)
            try picking.stop()
            try check("a candidate word in \(name) is not kept with an earlier permission", try !words.contains(mark))
        }

        // Read away from the main thread in one state, used in another.
        for (name, sites, turn) in states where !["a password field", "secure input"].contains(name) {
            back()
            turn()
            text.string = mark
            let app = AppInfo(bundle: chrome, name: chrome, pid: getpid(), in: CaptureConfiguration(bundleIdentifiers: [chrome], skipsUnreadableParts: true))
            let front = try ownElement(kAXFocusedWindowAttribute), reading = WindowReading(window: front, app: app) { false }
            back()
            _ = sites
            try check("what was collected from \(name) is not taken for the window as it is now", reading.complete && !reading.isCurrent(front))
        }
        back()
        let app = AppInfo(bundle: chrome, name: chrome, pid: getpid(), in: CaptureConfiguration(bundleIdentifiers: [chrome], skipsUnreadableParts: true))
        let front = try ownElement(kAXFocusedWindowAttribute)
        try check("and one of the same window is", WindowReading(window: front, app: app) { false }.isCurrent(front))
        let cancelled = WindowReading(window: front, app: app) { true }
        try check("a cancelled reading never represents the current window", !cancelled.complete && !cancelled.isCurrent(front))

        // The delivery callback can itself end the observation. A request
        // during the first pass must not revive a cancelled repeat.
        let slow = SlowWindows()
        var delivered = 0
        slow.collect(front, app: app) { _ in
            delivered += 1
            slow.cancel()
        }
        slow.collect(front, app: app) { _ in delivered += 1 }
        try waitForFixture("a local window reading did not finish", timeout: .seconds(10)) { delivered > 0 }
        try check("cancelling during delivery retires the pending repeat", delivered == 1 && !slow.isCollecting(front))
    }
}

/// While one runs on under the same control, another page can come and go.
/// Spec: capture.md 不记什么, 排除
@MainActor
func excursionChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, title = window.title, page = NSView(frame: window.contentView!.bounds)
        page.setAccessibilityElement(true)
        page.setAccessibilityRole(.init(rawValue: "AXWebArea"))
        page.setAccessibilityURL(URL(string: "https://news.invalid/"))
        window.contentView?.addSubview(page)
        app.fixtureFocus = fixture.text
        defer { page.removeFromSuperview(); window.title = title; window.setAccessibilityIdentifier(nil); window.setAccessibilityDocument(nil) }
        let block = try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["bank.invalid"])
        for (name, sites, away, back) in [("a private title", nil, { window.title = "Page - Incognito" }, { window.title = title }),
                                          ("a private window by its identifier", nil, { window.setAccessibilityIdentifier("bigIncognitoBrowserWindow-1") }, { window.setAccessibilityIdentifier(nil) }),
                                          ("an excluded site", block, { window.setAccessibilityDocument("https://bank.invalid/") }, { window.setAccessibilityDocument("https://news.invalid/") })]
            as [(String, WebsitePolicy?, () -> Void, () -> Void)] {
            back()
            let sink = Sink(), session = daily(sink, name: "com.google.Chrome", sites: sites)
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            let send = try session.watchOwnPress()
            for letter in ["a", "b"] { send(.keyDown, try specKey(0, letter)) }
            away()
            for letter in ["y", "z"] { send(.keyDown, try specKey(6, letter)) }
            back()
            for letter in ["c", "d"] { send(.keyDown, try specKey(8, letter)) }
            settle(1.3)
            try session.stop()
            try check("keys typed during \(name) between two others are left out: \(sink.typed)", sink.typed == ["ab", "cd"])
        }
    }
}

/// Private windows, password fields and secure
/// input. Nothing of them is written, whatever was open before.
/// Spec: capture.md 不记什么, 排除
@MainActor
func privateChecks(_ app: FixtureApplication) throws {
    let chrome = "com.google.Chrome", mark = "PRIVATE-MARK"
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, text = fixture.text, title = window.title
        let other = Fixture("Page - Incognito", deferCreation: false), secret = NSSecureTextField(string: mark)
        other.text.string = mark
        window.contentView?.addSubview(secret)
        app.setAccessibilityWindows([window, other.window])
        @MainActor func go(_ place: Fixture, _ focus: AnyObject? = nil) {
            app.fixtureWindow = place.window
            app.fixtureFocus = focus ?? place.text
            app.fixtureHit = focus ?? place.text
        }
        defer { secret.removeFromSuperview(); app.setAccessibilityWindows([window]); go(fixture); app.fixtureHit = nil; window.title = title }

        // Every route, going back and forth faster than any pause.
        go(fixture)
        let sink = Sink(), session = daily(sink, name: chrome)
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: window)
        let send = try session.watchOwnPress()
        @MainActor func act(_ letter: String, at x: Double) throws {
            for type in [CGEventType.leftMouseDown, .leftMouseUp] { send(type, try mouseValue(type)) }
            send(.keyDown, try specKey(8, "c", .maskCommand))
            send(.keyDown, try specKey(0, letter))
            send(.scrollWheel, try specWheel(-10, at: CGPoint(x: x, y: 0)))
        }
        try act("a", at: 1)
        go(other)
        try session.captureOwnAX(window: other.window)
        try act("z", at: 2)
        go(fixture)
        try act("s", at: 3)
        settle(1.5)
        try session.stop()
        let count = Dictionary(grouping: sink.events, by: \.kind).mapValues(\.count)
        try check("clicks, commands, keys and scrolling in a private window are not recorded, those around it are",
                  sink.typed == ["a", "s"] && count["mouse.click"] == 2 && count["keyboard.shortcut"] == 2 && count["mouse.scroll"] == 2 &&
                  (try !sink.contains(mark) && !sink.contains("Incognito")))

        // What began in an open place and ends in one that is not.
        for (name, turn, back) in [("the window turns private", { window.title = "Page - Incognito" }, { window.title = title }),
                                   ("the field turns into a password field", { text.setAccessibilitySubrole(.secureTextField) }, { text.setAccessibilitySubrole(nil) })] {
            go(fixture)
            let sink = Sink(), session = daily(sink, name: chrome)
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            let send = try session.watchOwnPress()
            send(.keyDown, try specKey(0, "a"))
            send(.scrollWheel, try specWheel(-10))
            turn()
            text.string = mark
            send(.keyDown, try specKey(6, "z"))
            send(.scrollWheel, try specWheel(-10))
            settle(1.5)
            try session.stop()
            text.string = "sample-v1"
            back()
            // A key typed before is no part of a private window. It can be one of a password.
            let hidden = name.contains("window")
            try check("\(name) before a run or a scroll is over: nothing from then on is written\(hidden ? "" : " but the scroll")",
                      try sink.typed == (hidden ? ["a"] : []) && sink.rows("mouse.scroll").count == (hidden ? 0 : 1) && !sink.contains(mark))
        }
        // The focus moves on in the middle of a run, without a click.
        go(fixture)
        let moved = Sink(), hopping = daily(moved)
        try hopping.start(pollingInterval: nil)
        try hopping.captureOwnAX(window: window)
        let press = try hopping.watchOwnPress()
        for (letter, focus) in [("a", text as AnyObject), ("z", secret.cell! as AnyObject), ("s", text as AnyObject)] {
            go(fixture, focus)
            press(.keyDown, try specKey(0, letter))
        }
        settle(1.4)
        try hopping.stop()
        try check("keys typed into a password field between two others are not recorded with them", moved.typed == ["a", "s"])

        // The control itself turns into a password field and back.
        go(fixture)
        let turned = Sink(), turning = daily(turned)
        try turning.start(pollingInterval: nil)
        try turning.captureOwnAX(window: window)
        let hit = try turning.watchOwnPress()
        for (letter, hidden) in [("a", false), ("z", true), ("s", false)] {
            text.setAccessibilitySubrole(hidden ? .secureTextField : nil)
            hit(.keyDown, try specKey(0, letter))
        }
        settle(1.4)
        try turning.stop()
        try check("nor are keys typed while their own control is a password field", !turned.typed.joined().contains("z") && turned.typed.contains("s"))

        // The window turns private while the last value is being read.
        go(fixture)
        let raced = Sink(), racing = daily(raced, name: chrome)
        try racing.start(pollingInterval: nil)
        try racing.captureOwnAX(window: window)
        let key = try racing.watchOwnPress()
        key(.keyDown, try specKey(0, "a"))
        text.string = mark
        text.onRead = { window.title = "Page - Incognito" }
        settle(1.4)
        text.onRead = nil
        try racing.stop()
        window.title = title
        text.string = "sample-v1"
        try check("a value read while the window turns private is not written", try !raced.contains(mark))

        // Another window comes under a pointer that does not move.
        for notified in [false, true] {
            go(fixture)
            let rolled = Sink(), rolling = daily(rolled, name: chrome)
            try rolling.start(pollingInterval: nil)
            try rolling.captureOwnAX(window: window)
            let wheel = try rolling.watchOwnPress()
            wheel(.scrollWheel, try specWheel(-10))
            go(other)
            if notified { rolling.announceOwnWindow(try ownElement(kAXFocusedWindowAttribute)) }
            wheel(.scrollWheel, try specWheel(-10))
            settle(1)
            try rolling.stop()
            try check("a scroll in a private window at the same point is not added to the one before\(notified ? ", announced" : "")",
                      rolled.rows("mouse.scroll").allSatisfy { $0.body["scroll"]?["events"] == .int(1) } && (try !rolled.contains("Incognito")))
        }

        var secure = false
        let guarded = Sink()
        let third = daily(guarded, permissions: { CapturePermissions(accessibilityTrusted: true, secureInput: secure, inputMonitoring: true) })
        go(fixture)
        try third.start(pollingInterval: nil)
        try third.captureOwnAX(window: window)
        let type = try third.watchOwnPress()
        go(fixture, secret.cell)
        type(.keyDown, try specKey(6, "z"))
        settle(1.4)
        go(fixture)
        secure = true
        type(.keyDown, try specKey(6, "z"))
        type(.keyDown, try specKey(8, "c", .maskCommand))
        settle(1.4)
        try third.stop()
        try check("neither keys in a password field nor keys during secure input", guarded.typed.isEmpty && guarded.rows("keyboard.shortcut").isEmpty && (try !guarded.contains(mark)))

        // The Dock names minimized windows, private ones and those of excluded sites too.
        let rules = try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["bank.invalid"])
        for (title, sites, kept) in [("Notes", nil, true), ("Page - Incognito", nil, false), ("Notes", rules, false)] as [(String, WebsitePolicy?, Bool)] {
            let icon = NSAccessibilityElement(), clicks = Sink(), session = daily(clicks, name: "com.apple.dock", sites: sites)
            icon.setAccessibilityRole(.init(rawValue: "AXDockItem"))
            icon.setAccessibilitySubrole(.init(rawValue: "AXMinimizedWindowDockItem"))
            icon.setAccessibilityTitle(title)
            icon.setAccessibilityParent(window.contentView!)
            icon.setAccessibilityWindow(window)
            (app.fixtureWindow, app.fixtureFocus, app.fixtureHit) = (nil, nil, icon)
            try session.start(pollingInterval: nil)
            let click = try session.watchOwnPress()
            for type in [CGEventType.leftMouseDown, .leftMouseUp] { click(type, try mouseValue(type)) }
            settle(0.6)
            try session.stop()
            try check("a minimized window named \"\(title)\" in the Dock\(sites == nil ? "" : ", under website rules,") is \(kept ? "kept" : "not named")",
                      try clicks.rows("mouse.click").count == (kept ? 1 : 0) && clicks.contains(title) == kept)
        }

        // Candidate words of an input method belong to the window typed into.
        let list = NSAccessibilityElement(), word = NSAccessibilityElement()
        for (item, role, parent) in [(list, NSAccessibility.Role.list, window.contentView! as Any), (word, .staticText, list)] {
            item.setAccessibilityRole(role)
            item.setAccessibilityParent(parent)
            item.setAccessibilityWindow(window)
        }
        word.setAccessibilityValue("候选")
        list.setAccessibilityChildren([word])
        list.setAccessibilitySelectedChildren([word])
        go(fixture, list)
        let element = try ownElement(kAXFocusedUIElementAttribute)
        for name in [title, "Page - Incognito"] {
            go(fixture)
            window.title = name
            let words = Sink(), session = daily(words, name: chrome)
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            _ = try session.watchOwnPress()
            try session.watchOwnCandidates()(element)
            settle(1)
            try session.stop()
            try check("a candidate word typed into \"\(name)\" is \(name == title ? "kept" : "not")",
                      words.rows("selection.changed").count == (name == title ? 1 : 0))
        }
        // The focus moves to a password field and back before the words settle.
        window.title = title
        for (place, name) in [((fixture, secret.cell), "a password field"), ((other, nil), "a private window")] as [((Fixture, AnyObject?), String)] {
            let hidden = Sink(), picking = daily(hidden, name: chrome)
            word.setAccessibilityValue("候选")
            go(fixture)
            try picking.start(pollingInterval: nil)
            try picking.captureOwnAX(window: window)
            _ = try picking.watchOwnPress()
            let announce = try picking.watchOwnCandidates()
            announce(element)
            go(place.0, place.1)
            word.setAccessibilityValue("hiddenCandidate")
            announce(element)
            go(fixture)
            settle(1)
            try picking.stop()
            try check("a candidate word typed into \(name) is not kept with an earlier permission", try !hidden.contains("hiddenCandidate"))
        }
    }
}
