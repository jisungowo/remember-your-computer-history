import AppKit
import CryptoKit
@testable import RecorderCapture
import RecorderStore

/// What changed in a field, from the start of a
/// burst to its end, without the parts of a masked credential. All are made up.
/// Spec: capture.md 记录项, 共同字段
/// Spec: privacy.md 产品选择
/// Mechanism: the directory of field lengths in a row, and the longest run of typing.
@MainActor
func changeChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        app.fixtureFocus = fixture.text
        try delayedReadings()
        try selectionChanges(app, fixture)
        /// Each step changes the field, then waits for the reading or the end of the burst.
        @MainActor func edit(_ start: String, _ steps: [(String, TimeInterval)], keys: [String] = []) throws -> Sink {
            fixture.text.string = start
            let sink = Sink(), session = daily(sink)
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: fixture.window)
            try session.watchOwnAXChanges(window: fixture.window)
            let send = try session.watchOwnPress(), regular = try session.ownKeyboard()
            for (index, (value, pause)) in steps.enumerated() {
                if index < keys.count {
                    let key = try specKey(0, keys[index])
                    send(.keyDown, key)
                    regular(.keyDown, key)
                }
                fixture.text.string = value
                NSAccessibility.post(element: fixture.text, notification: .valueChanged)
                settle(pause)
            }
            settle(1.5)
            try session.captureOwnAX(window: fixture.window)
            try session.stop()
            return sink
        }
        func edits(_ sink: Sink) -> [Event] { sink.events.filter { $0.body["editor"] != nil } }
        let words = try edit("word", [("word one", 0.3), ("word one two", 0.3)], keys: ["o", "t"])
        try check("a burst is one record: what the field holds at its end, and what that adds to its start",
                  edits(words).count == 1 && edits(words)[0].body["editor"]?["value"] == .string("word one two") &&
                  edits(words)[0].body["edit"]?["text"] == .string(" one two") && words.typed == ["ot"])
        for (name, start, steps) in [("in two parts", "token=", [("token=abcd", 0.3), ("token=abcdefgh", 0.3)]),
                                     ("in two records", "token=", [("token=abcd", 1.7), ("token=abcdefgh", 1.7)]),
                                     ("and taken back", "token=", [("token=abcdefgh", 0.3), ("token= x", 0.3)])] {
            let sink = try edit(start, steps, keys: ["abcd", "efgh"])
            try check("a credential typed \(name) leaves no part of itself",
                      try !sink.contains("abcd") && !sink.contains("efgh") && !edits(sink).isEmpty && !sink.typed.isEmpty)
        }
        let beside = try edit("token=abcdefgh ", [("token=abcdefgh one", 0.3)], keys: ["o"])
        try check("a change beside one is kept, at its place in the stored text",
                  edits(beside).last?.body["edit"]?["text"] == .string("one") && edits(beside).last?.body["edit"]?["location"] == .int(24) &&
                  (try !beside.contains("abcdefgh")))
        // Typed into the middle, where only what follows makes the value whole.
        for cleared in [false, true] {
            fixture.text.string = "password=; mode=dev"
            fixture.text.setSelectedRange(NSRange(location: 9, length: 0))
            let middle = Sink(), typing = daily(middle)
            try typing.start(pollingInterval: nil)
            try typing.captureOwnAX(window: fixture.window)
            let send = try typing.watchOwnPress()
            for letter in ["hunter", "22"] { send(.keyDown, try specKey(0, letter)) }
            fixture.text.string = cleared ? "" : "password=hunter22; mode=dev"
            settle(1.2)
            try typing.stop()
            try check("a credential typed into the middle of a field is masked\(cleared ? ", also once the field is empty" : "")",
                      try middle.typed == ["[REDACTED_SECRET]"] && !middle.contains("hunter"))
        }
        // Several at once, each by its own name.
        fixture.text.string = "password=hunter22; token=abcdefgh"
        let both = Sink(), wide = daily(both)
        try wide.start(pollingInterval: nil)
        try wide.captureOwnAX(window: fixture.window)
        _ = try wide.watchOwnPress()
        try wide.watchOwnAXChanges(window: fixture.window)
        fixture.text.setSelectedRange(NSRange(location: 9, length: 24))
        NSAccessibility.post(element: fixture.text, notification: .selectedTextChanged)
        settle(1.5)
        try wide.captureOwnAX(window: fixture.window)
        try wide.stop()
        let parts = both.rows("selection.changed").compactMap { $0.body["selection"]?["selectedText"]?.text }
        try check("both readers report one selection with both credentials masked", try parts == ["[REDACTED_SECRET]; token=[REDACTED_SECRET]"] &&
                  !both.contains("hunter22") && !both.contains("abcdefgh"))
        try check("the place of a selection tells a credential from the same word beside it",
                  Redaction.clean("abcd", in: "abcd password=abcd", at: NSRange(location: 14, length: 4)) == "[REDACTED_SECRET]" &&
                  Redaction.clean("abcd", in: "abcd password=abcd", at: NSRange(location: 0, length: 4)) == "abcd")
        // What an input method marks stays whole beside a credential.
        let value = "token=abcd ni", mark = VisibleEdit(before: "token=abcd n", selection: nil, after: value, marked: NSRange(location: 11, length: 2), keyActivity: true)
        try check("a mark is stored whole, at its place in the stored text", mark?.stored.insertedText == "ni" && mark?.stored.oldRange.location == 24)
        let inside = VisibleEdit(before: "token=abc", selection: nil, after: "token=abcd", marked: NSRange(location: 9, length: 1), keyActivity: true)
        try check("a mark inside a credential is not", inside?.stored.insertedText == "[REDACTED_SECRET]")
        // The lengths in a row count what is stored.
        fixture.text.string = "token=abcdefgh, Value: 12"
        let sized = Sink(), whole = daily(sized)
        try whole.start(pollingInterval: nil)
        try whole.captureOwnAX(window: fixture.window)
        try whole.stop()
        let row = sized.events.compactMap(\.text).first?.split(separator: "\n").first { $0.contains("token=") }.map(String.init) ?? ""
        let entry = row.firstMatch(of: #/v([0-9]+)\+([0-9]+)/#), start = row.range(of: "] ").map { row.utf8.distance(from: row.startIndex, to: $0.upperBound) } ?? 0
        let from = start + (entry.flatMap { Int($0.1) } ?? 0), size = entry.flatMap { Int($0.2) } ?? 0
        try check("the directory of a row holds the lengths of the masked fields",
                  String(decoding: Array(row.utf8).dropFirst(from).prefix(size), as: UTF8.self) == "token=[REDACTED_SECRET], Value: 12")
        // Long typing without a pause.
        let span = PressPins.typingSpan
        PressPins.typingSpan = 200_000
        defer { PressPins.typingSpan = span }
        let long = try edit("", (0..<8).map { (String(repeating: "x", count: $0 + 1), 0.1) }, keys: Array(repeating: "x", count: 8))
        try check("typing without a pause is written in parts, none of which spans long",
                  long.typed.count > 1 && long.typed.joined() == "xxxxxxxx")
        // Selecting the credential alone does not show it either.
        fixture.text.string = "token=abcdefgh"
        let picked = Sink(), session = daily(picked)
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: fixture.window)
        _ = try session.watchOwnPress()
        try session.watchOwnAXChanges(window: fixture.window)
        fixture.text.setSelectedRange(NSRange(location: 6, length: 8))
        NSAccessibility.post(element: fixture.text, notification: .selectedTextChanged)
        settle(1.5)
        try session.stop()
        try check("nor does a selection of it", !picked.rows("selection.changed").isEmpty && (try !picked.contains("abcdefgh")))
    }
}

/// Mechanism: a whole batch can arrive after its observations have finished.
/// Spec: capture.md 记录项, 共同字段
@MainActor
private func delayedReadings() throws {
    var history = RecentSelections()
    func accepted(_ offset: Int?, _ step: Int64) -> Bool {
        let sample = RecentSelections.Sample(pid: 1, tick: step * 100_000, control: "editor",
                                            text: "word", range: offset.map { NSRange(location: $0, length: 4) })
        guard !history.matches(sample) else { return false }
        history.remember(sample)
        return true
    }
    try check("delayed delivery preserves a return to an earlier selection",
              accepted(0, 1) && accepted(5, 2) && accepted(0, 3) && !accepted(0, 4))
    history = RecentSelections()
    try check("a reading without a position cannot hide two known positions",
              accepted(nil, 1) && !accepted(0, 2) && accepted(5, 3))
    history = RecentSelections()
    try check("late observations match only their neighbors, within the coalescing window",
              accepted(5, 6) && accepted(0, 2) && !accepted(0, 1) && !accepted(5, 5) &&
              accepted(0, 7) && accepted(0, 40))
}

/// Spec: capture.md 记录项, 共同字段
/// Spec: architecture.md 承诺
@MainActor
private func selectionChanges(_ app: FixtureApplication, _ fixture: Fixture) throws {
    // Both words look the same and occupy the same range. Only the
    // third observation repeats the bytes already written.
    let distinct = ["\u{00C5}", "\u{212B}"]
    let changed = Sink(), reader = daily(changed)
    fixture.text.string = distinct[0]
    fixture.text.setSelectedRange(NSRange(location: 0, length: 0))
    try reader.start(pollingInterval: nil)
    try reader.captureOwnAX(window: fixture.window)
    _ = try reader.watchOwnPress()
    var samples = 0
    try reader.watchOwnAXChanges(window: fixture.window, sampled: { _ in samples += 1 })
    for word in distinct + [distinct[1]] {
        let before = samples
        fixture.text.string = word
        fixture.text.setSelectedRange(NSRange(location: 0, length: 1))
        NSAccessibility.post(element: fixture.text, notification: .selectedTextChanged)
        let limit = Date().addingTimeInterval(2)
        while samples == before && Date() < limit { settle(0.02) }
        guard samples > before else { throw Failed(label: "selection notification missing") }
    }
    // Let the separate control reading settle before checking for duplicates.
    settle(0.8)
    try reader.stop()
    let selections = changed.events.compactMap { $0.body["selection"]?["selectedText"]?.text }
    try check("settling repeated selections preserves byte changes in the same range",
              selections.map { Array($0.utf8) } == distinct.map { Array($0.utf8) })

    // One app can have two editors with identical selected words.
    let another = ProbeView(frame: NSRect(x: 0, y: 134, width: 320, height: 64))
    fixture.window.contentView?.addSubview(another)
    let matching = Sink(), observers = daily(matching)
    try observers.start(pollingInterval: nil)
    func select(_ field: NSTextView) throws {
        app.fixtureFocus = field
        field.string = "one word"
        field.setSelectedRange(NSRange(location: 0, length: 0))
        try observers.captureOwnAX(window: fixture.window)
        field.setSelectedRange(NSRange(location: 0, length: 3))
        try observers.captureOwnAX(window: fixture.window)
    }
    func words() -> [String] {
        matching.events.compactMap { $0.body["selection"]?["selectedText"]?.text }
    }
    try select(fixture.text)
    try select(another)
    try check("the same selection in a second editor belongs to that editor", words() == ["one", "one"])
    try select(fixture.text)
    try check("a return to the first editor starts a new selection", words() == ["one", "one", "one"])
    try select(fixture.text)
    try check("selecting the word again after a recorded clear is a new change",
              words() == Array(repeating: "one", count: 4))
    observers.pause()
    fixture.text.setSelectedRange(NSRange(location: 0, length: 0))
    observers.resume()
    try observers.captureOwnAX(window: fixture.window)
    fixture.text.setSelectedRange(NSRange(location: 0, length: 3))
    try observers.captureOwnAX(window: fixture.window)
    try observers.stop()
    app.fixtureFocus = fixture.text
    another.removeFromSuperview()
    try check("a new selection after resuming is separate from the one before the pause",
              words() == Array(repeating: "one", count: 5))
}

/// A window nobody touches, in which something goes back and forth. What it
/// shows is recorded, and not again and again.
/// Spec: capture.md 记哪些窗口, 没记到或只记到一部分
/// Mechanism: how often the same state of a window is written.
@MainActor
func repeatChecks(_ app: FixtureApplication) throws {
    let pause = CaptureSession.streamPause
    CaptureSession.streamPause = .milliseconds(750)
    defer { CaptureSession.streamPause = pause }
    try withHiddenWindow(app) { fixture in
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        let label = NSTextField(labelWithString: "Lamp on")
        label.frame = NSRect(x: 10, y: 145, width: 320, height: 35)
        fixture.window.contentView?.addSubview(label)
        defer { label.removeFromSuperview(); app.fixtureHit = nil; app.fixtureFocus = fixture.text }
        let sink = Sink(), session = daily(sink)
        try session.start(pollingInterval: nil)
        // Later segments begin with nothing to continue from.
        var hours = 0.0
        session.clock = { Date().addingTimeInterval(hours) }
        @MainActor func show(_ text: String) throws {
            label.stringValue = text
            settle(0.8)
            try session.captureOwnAX(window: fixture.window, at: Date().addingTimeInterval(hours))
        }
        func trees() -> [Event] { sink.rows("local.interface_snapshot") }
        func returns() -> [Event] { sink.rows("local.interface_returned") }
        func tick(_ event: Event) -> JSONValue? { event.body["observed"]?["tick"] }
        for n in 0..<8 { try show(n % 2 == 0 ? "Lamp on" : "Lamp off") }
        try check("two states that alternate are written once each", trees().count == 2 && returns().isEmpty)
        hours = 1200
        for n in 0..<4 { try show(n % 2 == 0 ? "Lamp on" : "Lamp off") }
        try check("nor again at the start of a new file", trees().count == 2)
        settle(3)
        try show("Lamp broken")
        var times: Int64 = 0
        if case .int(let count)? = returns().first?.body["returned"]?["count"] { times = count }
        try check("a new state is recorded, whole, after a word on where the others ended and how often they came back",
                  trees().count == 3 && trees().last?.mode == "fullTree" && trees().last?.text?.contains("Lamp broken") == true && (3...10).contains(times) &&
                  returns().count == 1 && returns()[0].body["returned"]?["tick"] == tick(trees()[1]) && returns()[0].own.keys.sorted() == ["app", "returned", "window"])
        try session.captureOwnAX(window: fixture.window, action: .click(), at: Date().addingTimeInterval(hours))
        for n in 0..<2 { try show(n % 2 == 0 ? "Lamp on" : "Lamp off") }
        try check("after an action every state counts anew", trees().count == 5)
        try show("Lamp on")
        try session.stop()
        let ends = sink.events.suffix(2)
        try check("the end says where the window was back at",
                  trees().count == 5 && ends.first?.kind == "local.interface_returned" && ends.last?.kind == "session.ended" && ends.first?.body["returned"]?["tick"] == tick(trees()[3]))

        var many = Repeats()
        let digest = { (n: Int) in SHA256.hash(data: Data("\(n)".utf8)) }, app = AppInfo(bundle: bundle, name: bundle, pid: 1), blank = Snapshot(title: nil, url: nil, rows: [])
        for n in 0..<100 { many.wrote(Look(blank, screen: digest(n)), tick: Int64(n)) }
        let known = many.isBack(at: digest(0), app: app, window: 1, seen: .now), end = many.take()?.end
        try check("a state is not forgotten for many others", known && { if case .written(0)? = end { true } else { false } }() && many.take() == nil && !many.isBack(at: digest(100), app: app, window: 1, seen: .now))
        var idle = Repeats(), waits = (0..<20).map { _ in idle.rest(changed: false) }
        try check("an unchanged window is read less and less often, at least every three seconds",
                  waits.first == .milliseconds(750) && waits == waits.sorted() && waits.last == .seconds(3))
        waits = [idle.rest(changed: true)]
        try check("and at the usual pace once it changes", waits == [.milliseconds(750)])
    }
}

/// A clock or a progress figure is not recorded at every step, only where it
/// ended up. Whatever says something new is recorded as it comes.
/// Spec: capture.md 记哪些窗口
@MainActor
func tickChecks(_ app: FixtureApplication) throws {
    let pause = CaptureSession.streamPause, still = Repeats.still
    (CaptureSession.streamPause, Repeats.still) = (.milliseconds(750), .seconds(600))
    defer { (CaptureSession.streamPause, Repeats.still) = (pause, still) }
    try withHiddenWindow(app) { fixture in
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: 10, y: 140, width: 320, height: 35)
        fixture.window.contentView?.addSubview(label)
        defer { label.removeFromSuperview(); app.fixtureHit = nil; app.fixtureFocus = fixture.text }
        /// Every text in turn, each until it was looked at.
        @MainActor func run(_ texts: [String], then: (CaptureSession) throws -> Void = { _ in }) throws -> [Event] {
            let sink = Sink(), session = daily(sink)
            label.stringValue = "Ready"
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: fixture.window)
            for text in texts {
                label.stringValue = text
                // An idle window is looked at every three seconds at the latest.
                for _ in 0..<4 { settle(0.8); try session.captureOwnAX(window: fixture.window) }
            }
            try then(session)
            if session.status.state != .stopped { try session.stop() }
            // Without the one that every session begins with.
            return Array(sink.rows("local.interface_snapshot").dropFirst())
        }
        func count(_ row: Event?) -> JSONValue? { row?.body["returned"]?["count"] }
        /// What the label shows after each row.
        func shown(_ rows: [Event], _ text: String) -> Int { rows.filter { $0.text?.contains(text) == true || "\($0.body)".contains(text) }.count }

        // Seconds, a day's time, and figures of a download, each past a longer number.
        for texts in [["Working 58s", "Working 59s", "Working 60s", "Working 101s"], ["It is 9:59", "It is 10:00", "It is 10:01"], ["980 of 1,200.5 MB, 81%", "1,000 of 1,200.5 MB, 83%", "1,200.5 of 1,200.5 MB, 100%"]] {
            let rows = try run(texts)
            try check("\(texts[0]): the first and the last look, and how many changes there were",
                      rows.count == 2 && shown(rows, texts[0]) == 1 && shown(Array(rows.suffix(1)), texts.last!) == 1 && count(rows.last) == .int(Int64(texts.count - 1)) && count(rows.first) == nil)
        }
        // What follows says so, after the last look.
        var rows = try run(["Working 1s", "Working 2s", "Working 3s", "Done after 3s"])
        try check("the last look comes before what is new", rows.count == 3 && shown([rows[1]], "Working 3s") == 1 && count(rows[1]) == .int(2) && shown([rows[2]], "Done after 3s") == 1 && count(rows[2]) == nil)
        rows = try run(["Working 1s", "Working 2s"]) { try $0.captureOwnAX(window: fixture.window, action: .click()) }
        try check("also before an action", rows.count == 2 && shown([rows[1]], "Working 2s") == 1)
        // Each tree goes on from the row before it, the late one as well.
        let whole = Sink(), replayed = daily(whole)
        let other = NSTextField(labelWithString: "Quiet")
        other.frame = NSRect(x: 10, y: 175, width: 320, height: 30)
        fixture.window.contentView?.addSubview(other)
        label.stringValue = "Ready"
        try replayed.start(pollingInterval: nil)
        try replayed.captureOwnAX(window: fixture.window)
        for text in ["Working 1s", "Working 2s", "Working 3s", "", "Working 5s"] {
            if !text.isEmpty { label.stringValue = text }
            // Somewhere else, with the figure as it was in the late one.
            if text.isEmpty { other.stringValue = "Done" }
            for _ in 0..<4 { settle(0.8); try replayed.captureOwnAX(window: fixture.window) }
        }
        label.stringValue = "Working 6s"
        try replayed.captureOwnAX(window: fixture.window, action: .click())
        try replayed.stop()
        other.removeFromSuperview()
        var tree = [String](), states = [String]()
        for row in whole.events {
            guard let ax = row.body["ax"] else { continue }
            if case .array(let edits)? = ax["edits"] {
                var next = [String](), at = 0
                for edit in edits {
                    guard case .int(let from)? = edit["at"], case .int(let gone)? = edit["remove"], case .array(let rows)? = edit["rows"] else { throw Failed(label: "an edit that cannot be read") }
                    next += tree[at..<Int(from)] + rows.compactMap(\.text)
                    at = Int(from + gone)
                }
                tree = next + tree[at...]
            } else { tree = (ax["text"]?.text ?? "").components(separatedBy: "\n") }
            states.append(tree.compactMap { row in row.range(of: "(Working|Done|Ready|Quiet).*", options: .regularExpression).map { String(row[$0]) } }.joined(separator: "|"))
        }
        try check("every tree can be put together again: \(states)", states.map { $0.split(separator: "|").sorted().joined(separator: " ") } == ["Quiet Ready", "Quiet Working 1s", "Quiet Working 3s", "Done Working 3s", "Done Working 5s", "Done Working 6s"])
        // It stops, and nothing follows.
        Repeats.still = .seconds(1)
        rows = try run(["Unread 1", "Unread 2"]) { session in
            settle(3)
            try session.captureOwnAX(window: fixture.window)
            let before = session.status.eventCount
            session.pause()
            try check("a last look is on record before anything else happens", session.status.eventCount == before)
        }
        try check("once it is still, it is written without waiting for anything", rows.count == 2 && shown([rows[1]], "Unread 2") == 1)
        Repeats.still = .seconds(600)

        // An answer that arrives in pieces, while a clock is running.
        var said = "The answer is", pieces = [String]()
        for word in ["41", "or 42", "because of 3 reasons", "and 4 more"] { said += " " + word; pieces.append("\(pieces.count + 1)s\n" + said) }
        rows = try run(pieces)
        try check("an answer that arrives in pieces is recorded piece by piece", rows.count == pieces.count && pieces.allSatisfy { shown(rows, String($0.split(separator: "\n")[1])) >= 1 } && rows.allSatisfy { count($0) == nil })
        // Output that goes on, with nothing but other numbers in each line.
        let ping = { (n: Int) in "64 bytes: icmp_seq=\(n) time=\(n * 7 % 50).\(n) ms" }
        rows = try run((1...5).map { (1...$0).map(ping).joined(separator: "\n") })
        try check("the output of a command that goes on is recorded, also where only numbers differ", rows.count == 5 && (1...5).allSatisfy { shown(rows, "icmp_seq=\($0) ") >= 1 })
        // A terminal that only shows its last lines.
        rows = try run((0..<4).map { first in (first..<first + 24).map(ping).joined(separator: "\n") })
        try check("and where it moves through a window of the same height", rows.count == 4 && shown([rows[3]], "icmp_seq=26 ") == 1)
        rows = try run(["Loading 0%", "Loading 50%", "3 results\nFirst 1\nSecond 2\nThird 3"])
        try check("a page that has loaded is recorded", rows.count == 3 && shown([rows[1]], "Loading 50%") == 1 && shown([rows[2]], "Third 3") == 1)

        // It turns private, before a reading or in the middle of one.
        let title = fixture.window.title
        defer { fixture.window.title = title }
        for during in [false, true] {
            fixture.window.title = title
            let sink = Sink(), session = daily(sink, name: "com.google.Chrome")
            try session.start(pollingInterval: nil)
            for text in ["Working 1s", "Working 2s"] {
                label.stringValue = text
                for _ in 0..<4 { try session.captureOwnAX(window: fixture.window); settle(0.8) }
            }
            label.stringValue = "Working 777s"
            if during {
                session.ownAXBatch = { names, values in
                    if values.contains(where: { $0 as? String == "Working 777s" }) { fixture.window.title = "Private Browsing" }
                    return values
                }
            } else { fixture.window.title = "Private Browsing" }
            for _ in 0..<4 { try session.captureOwnAX(window: fixture.window); settle(0.8) }
            try session.stop()
            try check("nothing of a window that turns private \(during ? "while it is read" : "") is kept for later", try fixture.window.title != title && !sink.contains("Working 777s") && sink.contains("Working 2s"))
        }
        try check("numbers are told apart as they are written", Look.withoutNumbers("9:59, 1,024.5 MB. v2.") == "#, # MB. v#." && Look.withoutNumbers("a.b:c") == "a.b:c")
    }
}
