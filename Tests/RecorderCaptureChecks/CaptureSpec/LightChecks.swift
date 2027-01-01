import AppKit
@testable import RecorderCapture
import RecorderStore

private final class Counted: NSButton {
    static var asked = 0
    override func accessibilityRole() -> NSAccessibility.Role? {
        Self.asked += 1
        return super.accessibilityRole()
    }
}

/// An application answers on the thread that takes its keys. While somebody
/// types, the rest of the window is not gone through at every pause.
/// Spec: product.md 承诺和目标
/// Mechanism: the way from the field up to the window, in place of a walk through all of it.
@MainActor
func lightChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        for index in 0..<150 {
            let button = Counted(title: "Part \(index)", target: nil, action: nil)
            button.frame = NSRect(x: 0, y: 130, width: 40, height: 20)
            fixture.window.contentView?.addSubview(button)
        }
        app.fixtureFocus = fixture.text
        fixture.text.string = "one"
        let sink = Sink(), session = daily(sink)
        try session.start(pollingInterval: nil)
        Counted.asked = 0
        try session.captureOwnAX(window: fixture.window)
        let whole = Counted.asked
        try session.watchOwnAXChanges(window: fixture.window)
        let send = try session.watchOwnPress(), regular = try session.ownKeyboard()
        Counted.asked = 0
        for (letter, value) in [("a", "one a"), ("b", "one ab")] {
            let key = try specKey(0, letter)
            send(.keyDown, key)
            regular(.keyDown, key)
            fixture.text.string = value
            NSAccessibility.post(element: fixture.text, notification: .valueChanged)
            settle(0.2)
        }
        settle(1.5)
        let typing = Counted.asked
        var pastes = 0
        session.pasting = { pastes += 1 }
        send(.keyDown, try specKey(8, "c", .maskCommand))
        send(.keyDown, try specKey(9, "v"))
        let none = pastes
        send(.keyDown, try specKey(9, "v", .maskCommand))
        try session.stop()
        let edits = sink.events.filter { $0.body["editor"] != nil }
        try check("a window is gone through once (\(whole)), and typing asks nothing of its other parts (\(typing))", whole >= 150 && typing == 0)
        try check("a paste is told at once, before the clipboard is another again", none == 0 && pastes == 1)
        try check("what was typed and what the field holds are recorded all the same",
                  sink.typed == ["abv"] || sink.typed == ["ab", "v"] && edits.last?.body["editor"]?["value"] == .string("one ab"))
    }
}
