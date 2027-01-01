import AppKit
import RecorderCapture
import RecorderStore

/// Pure checks for the typed-text coalescing buffer and the printable filter.
/// No live tap or fixture, so these run wherever the module builds.
/// Spec: capture.md 记录项
/// Mechanism: the size at which a run is written.
@MainActor
func typedTextBufferChecks() throws {
    // Visible insertions pass through unchanged, multibyte included.
    try check("plain text is visible", TypedText.visible("hello") == "hello")
    try check("space is visible", TypedText.visible(" ") == " ")
    try check("accented and CJK pass", TypedText.visible("é你") == "é你")
    // Empty, control, delete and function-key private-use codes are rejected.
    try check("empty rejected", TypedText.visible("") == nil)
    try check("nil rejected", TypedText.visible(nil) == nil)
    try check("newline rejected", TypedText.visible("\n") == nil)
    try check("tab rejected", TypedText.visible("\t") == nil)
    try check("delete rejected", TypedText.visible("\u{7F}") == nil)
    try check("arrow private-use rejected", TypedText.visible("\u{F702}") == nil)
    try check("any control in the run rejects it", TypedText.visible("a\u{01}") == nil)

    // A run accumulates in order and is taken exactly once.
    var buffer = TypedTextBuffer()
    try check("starts empty", buffer.isEmpty && buffer.take() == nil)
    _ = buffer.append("he")
    let overflowed = buffer.append("llo")
    try check("below the cap does not ask to flush", !overflowed)
    try check("accumulates in order", buffer.text == "hello")
    try check("take returns the run", buffer.take() == "hello")
    try check("take clears", buffer.isEmpty && buffer.take() == nil)

    // The byte cap asks for a flush and keeps the whole bounded run.
    var capped = TypedTextBuffer()
    let chunk = String(repeating: "x", count: TypedTextBuffer.byteLimit - 1)
    try check("one byte under the cap does not flush", !capped.append(chunk))
    try check("reaching the cap asks to flush", capped.append("yy"))
    try check("the whole run is kept", capped.take() == chunk + "yy")

    // UTF-8 bytes, not character count, drive the cap.
    var wide = TypedTextBuffer()
    let cjk = String(repeating: "你", count: TypedTextBuffer.byteLimit / 3 + 1)
    try check("a multibyte run reaches the cap by bytes", wide.append(cjk))
}

// Key events stay in memory and go straight to the reader. No port exists.
/// Spec: capture.md 记录项, 不记什么
@MainActor
func typedRunChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
    func drain(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
    func key(_ code: Int, _ text: String, _ flags: CGEventFlags = [], repeated: Bool = false) throws -> CGEvent {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true) else {
            throw Failed(label: "missing in-memory key")
        }
        event.flags = flags
        event.timestamp = UInt64(ProcessInfo.processInfo.systemUptime * 1e9)
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
        event.setIntegerValueField(.keyboardEventAutorepeat, value: repeated ? 1 : 0)
        let units = Array(text.utf16)
        event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
        return event
    }
    func rows(_ sink: Sink) -> [Event] { sink.events.filter { $0.kind.hasPrefix("keyboard.") || $0.kind.hasPrefix("mouse.") } }
    func texts(_ sink: Sink) -> [String] { rows(sink).compactMap { $0.body["keyboard"]?["text"]?.text } }


    // A Chinese layout types full-width punctuation for the same keys.
    if let pinyin = KeyLayout.installed("com.apple.keylayout.PinyinKeyboard"), let plain = KeyLayout.installed("com.apple.keylayout.ABC") {
        let keys: [(Int, String, CGEventFlags)] = [(41, ";", []), (43, ",", []), (47, ".", []), (50, "`", []), (0, "a", []), (18, "1", []),
                                                   (44, "?", .maskShift), (8, "c", .maskCommand), (49, " ", [])]
        try check("the Pinyin layout turns ; , . ` ? into ；，。·？ and keeps letters, digits, chords and spaces",
                  keys.map { pinyin.text(code: $0.0, flags: $0.2, typed: $0.1) } == ["；", "，", "。", "·", "a", "1", "？", "c", " "])
        try check("the plain layout keeps every key as typed", keys.allSatisfy { plain.text(code: $0.0, flags: $0.2, typed: $0.1) == $0.1 })
    } else { try check("the Pinyin and ABC layouts are installed", false) }

    try withHiddenWindow(app) { fixture in
        app.fixtureFocus = fixture.text
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil }
        @MainActor func open(_ sink: Sink, text: Bool = true, reviewed: Bool = true, queued: Bool = false,
                             permissions: @escaping () -> CapturePermissions = { granted }) throws
            -> (CaptureSession, @MainActor (CGEventType, CGEvent) -> Void) {
            let session = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                                              excludedWindowTitlePatterns: ["^Restricted"],
                                                              recordKeyboard: true, recordKeyboardText: text),
                                         sink: sink, source: .inProcess(bundleIdentifier: bundle, permissionProvider: permissions))
            try session.start(pollingInterval: nil)
            if reviewed { try session.captureOwnAX(window: fixture.window) }
            return (session, try session.watchOwnPress(queued: queued))
        }
        let sink = Sink()
        let (session, send) = try open(sink)
        for letter in ["h", "i", " ", "你"] { send(.keyDown, try key(0, letter)) }
        drain(0.5)
        try check("a run stays open inside the pause", texts(sink).isEmpty)
        drain(1.0)
        try check("750 ms after the last key one run is written with its own editor and no tree",
                  texts(sink) == ["hi 你"] && rows(sink)[0].mode == nil &&
                  rows(sink)[0].body["keyboard"]?["target"]?["role"] == .string("AXTextArea"))

        send(.keyDown, try key(0, "o"))
        send(.keyDown, try key(0, "k"))
        send(.keyDown, try key(36, "\r"))
        drain(0.5)
        try check("a command closes the run before it", rows(sink).suffix(2).map(\.kind) == ["keyboard.text_input", "keyboard.shortcut"] &&
                  texts(sink).last == "ok" && sink.last?.body["keyboard"]?["keyEquivalent"] == .string("return"))

        send(.keyDown, try key(0, "x"))
        for kind in [CGEventType.leftMouseDown, .leftMouseUp] { send(kind, try mouseValue(kind)) }
        drain(0.5)
        try check("a press closes the run before the click", rows(sink).suffix(2).map(\.kind) == ["keyboard.text_input", "mouse.click"] &&
                  texts(sink).last == "x")

        send(.keyDown, try key(0, "tail"))
        app.fixtureFocus = fixture.button.cell
        drain(1.5)
        try check("a focus change inside the pause neither loses nor moves the text",
                  texts(sink).last == "tail" && sink.last?.body["keyboard"]?["target"]?["role"] == .string("AXTextArea"))
        app.fixtureFocus = fixture.text

        let before = rows(sink).count
        send(.keyDown, try key(51, "\u{7F}"))
        for _ in 0..<4 { send(.keyDown, try key(51, "\u{7F}", repeated: true)) }
        send(.keyDown, try key(123, "\u{F702}", [.maskSecondaryFn, .maskNumericPad]))
        send(.keyDown, try key(8, "c", .maskCommand))
        send(.keyDown, try key(18, "1", .maskCommand))
        drain(0.5)
        let added = rows(sink).dropFirst(before)
        try check("delete, arrows and Command letters are named once, other chords are not text",
                  added.compactMap { $0.body["keyboard"]?["keyEquivalent"]?.text } == ["delete", "left_arrow", "c"] &&
                  Array(added)[1].body["keyboard"]?["modifiers"] == .array([.string("function")]) && texts(sink).last == "tail")

        send(.keyDown, try key(0, "end"))
        try session.stop()
        try check("stop writes the open run first", texts(sink).last == "end" && sink.last?.kind == "session.ended")

        // Exercise the actual queues, including an open run, a quick
        // command and a press without an intervening typing pause.
        let live = Sink()
        let (ordered, enqueue) = try open(live, queued: true)
        enqueue(.keyDown, try key(0, "a"))
        enqueue(.keyDown, try key(36, "\r"))
        enqueue(.keyDown, try key(1, "s"))
        for kind in [CGEventType.leftMouseDown, .leftMouseUp] { enqueue(kind, try mouseValue(kind)) }
        drain(0.8)
        try ordered.stop()
        try check("the queued reader writes each open run before the command or press closing it",
                  texts(live) == ["a", "s"] &&
                  rows(live).map(\.kind) == ["keyboard.text_input", "keyboard.shortcut", "keyboard.text_input", "mouse.click"])

        // The daily scope keeps each repetition that changes the text.
        let daily = Sink()
        let held = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                                       recordKeyboard: true, skipsUnreadableParts: true, settlesBursts: true),
                                  sink: daily, source: .inProcess(bundleIdentifier: bundle) { granted })
        try held.start(pollingInterval: nil)
        try held.captureOwnAX(window: fixture.window)
        let press = try held.watchOwnPress()
        for code in [51, 36] {
            press(.keyDown, try key(code, code == 51 ? "\u{7F}" : "\r"))
            for _ in 0..<4 { press(.keyDown, try key(code, code == 51 ? "\u{7F}" : "\r", repeated: true)) }
        }
        drain(0.8)
        try held.stop()
        try check("daily: a held deletion is kept each time, a held Return once",
                  rows(daily).compactMap { $0.body["keyboard"]?["keyEquivalent"]?.text } == Array(repeating: "delete", count: 5) + ["return"])

        let quiet = Sink()
        let (commands, only) = try open(quiet, text: false)
        only(.keyDown, try key(0, "a"))
        only(.keyDown, try key(36, "\r"))
        drain(1.5)
        try check("without the text option only the command is written",
                  rows(quiet).map(\.kind) == ["keyboard.shortcut"] && (try? quiet.contains("\"text\":\"a\"")) == false)
        try commands.stop()

        let unseen = Sink()
        let (unread, type) = try open(unseen, reviewed: false)
        type(.keyDown, try key(0, "secret"))
        drain(1.5)
        try check("text waits for its window's first review", texts(unseen).isEmpty)
        try unread.stop()
        try check("unreviewed text is dropped, never written", texts(unseen).isEmpty && unread.mouseRegistration.totals["dropUnreviewed"] == 1)

        for mode in ["title", "password", "permission"] {
            let blocked = Sink()
            var rights = granted
            let (s, press) = try open(blocked, permissions: { rights })
            let title = fixture.window.title
            let field = NSSecureTextField(frame: .zero)
            if mode == "title" { fixture.window.title = "Restricted" }
            if mode == "password" {
                fixture.window.contentView?.addSubview(field)
                app.fixtureFocus = field.cell
            }
            press(.keyDown, try key(0, "hidden"))
            press(.keyDown, try key(36, "\r"))
            if mode == "permission" { rights = CapturePermissions(accessibilityTrusted: true, secureInput: true, inputMonitoring: true) }
            drain(1.5)
            try s.stop()
            fixture.window.title = title
            field.removeFromSuperview()
            app.fixtureFocus = fixture.text
            try check("no key is written after a \(mode) veto", rows(blocked).isEmpty)
        }

        // Command W can take the focus and the window away before the read.
        for (mode, name, excluded, tolerant, kept) in [("daily", bundle, [], true, true), ("strict", bundle, [], false, false),
                                                       ("title rules", bundle, ["^Restricted"], true, false),
                                                       ("a browser", "com.google.Chrome", [], true, false)] as [(String, String, [String], Bool, Bool)] {
            let sink = Sink(), window = app.fixtureWindow
            let session = CaptureSession(configuration: .init(bundleIdentifiers: [name], recordContent: true, recordActions: true,
                                                              excludedWindowTitlePatterns: excluded, recordKeyboard: true, recordKeyboardText: true,
                                                              privateTitlesInBrowsersOnly: true, labelsPasswordFields: true,
                                                              skipsUnreadableParts: tolerant),
                                         sink: sink, source: .inProcess(bundleIdentifier: name, permissionProvider: { granted }))
            try session.start(pollingInterval: nil)
            let press = try session.watchOwnPress()
            app.fixtureFocus = nil
            app.fixtureWindow = nil
            press(.keyDown, try key(0, "lost"))
            press(.keyDown, try key(13, "w", .maskCommand))
            drain(1.2)
            try session.stop()
            app.fixtureFocus = fixture.text
            app.fixtureWindow = window
            let keys = rows(sink).compactMap { $0.body["keyboard"]?["keyEquivalent"]?.text }
            try check("a command without a readable focus, \(mode): \(kept ? "kept alone" : "not written"), and never the text",
                      keys == (kept ? ["w"] : []) && texts(sink).isEmpty && rows(sink).allSatisfy { $0.body["window"] == nil })
        }
    }
}
