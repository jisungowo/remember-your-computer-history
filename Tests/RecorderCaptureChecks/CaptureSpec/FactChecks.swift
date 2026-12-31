import AppKit
import RecorderCapture
import RecorderStore

/// Helper
private func number(_ value: JSONValue?) -> Int64? { if case .int(let n)? = value { return n } else { return nil } }
/// Helper
private func list(_ value: JSONValue?) -> [JSONValue] { if case .array(let items)? = value { return items } else { return [] } }

/// What every record carries, and an order that
/// survives a late write.
/// Spec: capture.md 共同字段
@MainActor
func orderChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let text = NSTextView(frame: fixture.text.frame)
        text.isRichText = false
        fixture.window.contentView?.addSubview(text)
        app.fixtureFocus = text
        defer { text.removeFromSuperview(); app.fixtureFocus = fixture.text }

        // A run is written once it is over. A click in between is written at once.
        let sink = Sink(), session = daily(sink)
        text.string = "正文"
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: fixture.window)
        try session.watchOwnAXChanges(window: fixture.window)
        let press = try session.watchOwnPress(), regular = try session.ownKeyboard()
        for letter in ["j", "y"] {
            let event = try specKey(0, letter)
            press(.keyDown, event)
            regular(.keyDown, event)
        }
        try session.captureOwnAX(window: fixture.window, action: .click())
        text.insertText("甲乙", replacementRange: NSRange(location: 2, length: 0))
        settle(1.8)
        try session.stop()
        guard let typed = sink.rows("keyboard.text_input").first, let start = number(typed.body["observed"]?["tick"]) else {
            throw Failed(label: "no typed run")
        }
        let kinds = ["keyboard.text_input", "mouse.click"], pair = sink.events.filter { kinds.contains($0.kind) }
        try check("a record that is written late still sorts to where it was observed",
                  pair.map(\.kind) == ["mouse.click", "keyboard.text_input"] &&
                  pair.sorted { number($0.body["observed"]?["tick"]) ?? 0 < number($1.body["observed"]?["tick"]) ?? 0 }.map(\.kind) == kinds &&
                  pair.allSatisfy { ($0.body["observed"]?["at"]?.text ?? "").prefix(17) == (pair[0].body["observed"]?["at"]?.text ?? "").prefix(17) })
        let fields = sink.events.filter { $0.body["editor"] != nil }
        try check("only the last value of the field was read: one change of both characters, no share for either key",
                  fields.count == 1 && fields[0].body["edit"]?["text"] == .string("甲乙") &&
                  typed.body["keyboard"]?["text"] == .string("jy") && !String(describing: typed.json).contains("甲"))

        let rows = sink.events
        try check("every record says when, by which route and in which order it was observed",
                  rows.allSatisfy { row in
                      let seen = row.body["observed"]
                      return seen?["at"]?.text?.range(of: #"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z$"#, options: .regularExpression) != nil &&
                          (number(seen?["tick"]) ?? 0) > 0 && seen?["route"]?.text != nil
                  })
        try check("an event time stands beside the observation time, and only where the system gave one",
                  rows.allSatisfy { ($0.body["occurred"] != nil) == ($0.body["input"] != nil) } &&
                  (number(typed.body["occurred"]?["tick"]) ?? .max) <= start)
        try check("a reading of the interface says from when to when it was read",
                  sink.events.filter { $0.body["ax"] != nil }.allSatisfy { row in
                      let span = list(row.body["observed"]?["screen"]).compactMap(number)
                      return span.count == 2 && span[0] <= span[1]
                  })
    }
}
/// Spec: capture.md 输入是谁发出的
@MainActor
func emitterChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { fixture in
        app.fixtureFocus = fixture.text
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil }
        func from(_ source: Int64, _ state: Int64, _ event: CGEvent) -> CGEvent {
            event.setIntegerValueField(.eventSourceUnixProcessID, value: source)
            event.setIntegerValueField(.eventSourceStateID, value: state)
            return event
        }
        func raw(_ event: CGEvent) -> JSONValue {
            .object(["sourceProcess": .int(event.getIntegerValueField(.eventSourceUnixProcessID)),
                     "sourceState": .int(event.getIntegerValueField(.eventSourceStateID)),
                     "targetProcess": .int(event.getIntegerValueField(.eventTargetUnixProcessID))])
        }
        for both in [false, true] {
            let sink = Sink(), session = daily(sink), path = both ? "the full observation" : "the press reader"
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: fixture.window)
            let press = try session.watchOwnPress(), regular = both ? try session.watchOwnMouse(window: fixture.window).event : nil
            @MainActor func send(_ type: CGEventType, _ event: CGEvent) { press(type, event); regular?(type, event) }
            let down = from(4321, 0, try mouseValue(.leftMouseDown)), up = from(4321, 0, try mouseValue(.leftMouseUp))
            send(.leftMouseDown, down)
            send(.leftMouseUp, up)
            settle(0.5)
            let click = sink.rows("mouse.click")
            try check("\(path): a click carries the three numbers as the system gives them, zero included",
                      click.count == 1 && click[0].body["input"] == raw(down) && raw(down)["sourceState"] == .int(0) &&
                      raw(down)["sourceProcess"] == .int(4321) && click[0].body["inputEnd"] == nil &&
                      click[0].body["occurred"]?["tick"] == .int(Int64(down.timestamp / 1000)))
            send(.leftMouseDown, from(0, 1, try mouseValue(.leftMouseDown)))
            send(.leftMouseUp, from(4321, 1, try mouseValue(.leftMouseUp)))
            settle(0.5)
            let mixed = sink.rows("mouse.click").last
            try check("\(path): a release from another program is kept beside the press",
                      mixed?.body["input"]?["sourceProcess"] == .int(0) && mixed?.body["inputEnd"]?["sourceProcess"] == .int(4321))
            let chord = from(0, 1, try specKey(8, "c", .maskCommand))
            press(.keyDown, chord)
            if both { try session.ownKeyboard()(.keyDown, chord) }
            settle(0.5)
            try check("\(path): a command carries them as well",
                      sink.rows("keyboard.shortcut").map { $0.body["input"] } == [raw(chord)])
            try session.stop()
        }

        // One program, two source types. Then another program with the same type.
        let sink = Sink(), session = daily(sink)
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: fixture.window)
        let press = try session.watchOwnPress()
        for (letter, source, state) in [("a", 77, 0), ("b", 77, 0), ("c", 77, 1), ("d", 78, 1), ("e", 78, 1)] as [(String, Int64, Int64)] {
            press(.keyDown, from(source, state, try specKey(0, letter)))
        }
        settle(1.4)
        let runs = sink.rows("keyboard.text_input")
        try check("a typed run ends where the emitter or its type changes, and only there",
                  runs.map { $0.body["keyboard"]?["text"]?.text } == ["ab", "c", "de"] &&
                  runs.map { number($0.body["input"]?["sourceState"]) } == [0, 1, 1] &&
                  runs.map { number($0.body["input"]?["sourceProcess"]) } == [77, 77, 78])
        // The field changes without any key. Only the change is on record.
        let before = sink.events.count
        fixture.text.string = "written by somebody"
        try session.captureOwnAX(window: fixture.window, action: nil)
        settle(0.9)
        try session.captureOwnAX(window: fixture.window)
        let changed = sink.events.dropFirst(before)
        try check("a change without input events is a change of the interface, from nobody in particular",
                  changed.contains { String(describing: $0.json).contains("written by somebody") } &&
                  changed.allSatisfy { $0.body["input"] == nil && $0.body["observed"]?["route"] == .string("accessibility") })
        try session.stop()
    }
}
