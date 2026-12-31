import AppKit
import ApplicationServices
import RecorderCapture

/// Vary exactly one CG field after a successful AX hit. In particular,
/// mouseValue supplies the same event number for both endpoints by default.
/// Spec: capture.md 记录项, 不记什么
/// Mechanism: telling the press from the release of one click.
@MainActor
func handoffPairChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { item in
        let window = item.window
        window.styleMask = [.titled, .closable]
        let sibling = Fixture("Sibling", deferCreation: false)
        app.setAccessibilityWindows([window, sibling.window])
        defer { app.fixtureHit = nil; app.fixtureAXActive = false; app.emptyHits = 0 }
        let rect = CGRect(x: 8, y: 12, width: 400, height: 210)
        let entry: NSDictionary = [kCGWindowOwnerPID as String: getpid(), kCGWindowNumber as String: 70,
                                   kCGWindowBounds as String: rect.dictionaryRepresentation]
        app.fixtureHit = nil
        var empty: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(getpid()), 208, 18, &empty)
        print("EMPTY synthetic hit AXError=\(status.rawValue) missing=\(empty == nil)")
        for mode in ["matched", "different number", "missing number", "different pointer", "missing pointer",
                     "zero count", "control on up", "mismatched button", "changed hit", "no press hit",
                     "conflict", "no ID", "not active", "late", "reversed", "moved", "out of bounds", "changed count",
                     "foreign", "other hit", "secure", "excluded", "wrong geometry", "drag",
                     "transient", "absent", "other window", "title button", "wrong key", "no AX key",
                     "no AX key with control", "no AX key with foreign control", "switched owner"] {
            app.fixtureAXActive = false
            app.fixtureWindow = nil
            app.fixtureFocus = nil
            app.fixtureHit = mode == "no press hit" ? nil : window
            // Real AppKit title-bar control; never invoke its action.
            if mode == "title button" { app.fixtureHit = window.standardWindowButton(.closeButton)?.cell }
            let sink = Sink(), session = local(sink, excluded: ["Excluded"], permissions: {
                CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
            })
            session.ownWindowGeometry = ({ rect }, { [entry] })
            try session.start(pollingInterval: nil)
            defer { try? session.stop() }
            let tap = try session.watchOwnMouse(window: window)
            window.title = mode == "excluded" ? "Excluded" : "Public"
            let secure = NSSecureTextField(frame: item.button.frame)
            if mode == "secure" { window.contentView?.addSubview(secure) }
            defer { secure.removeFromSuperview() }
            let point = mode == "out of bounds" ? CGPoint.zero : CGPoint(x: rect.midX, y: rect.minY + 6)
            let down = try mouseValue(.leftMouseDown, at: point)
            let up = try mouseValue(.leftMouseUp, count: mode == "zero count" ? 0 : mode == "changed count" ? 2 : 1,
                                    at: mode == "moved" ? CGPoint(x: point.x + 10, y: point.y) : point)
            up.timestamp = down.timestamp + 4_000_000
            down.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: 70)
            up.setIntegerValueField(.mouseEventWindowUnderMousePointer, value:
                mode == "different pointer" ? 99 : (mode == "missing pointer" ? 0 : 70))
            let alternate = !["matched", "missing pointer", "zero count", "control on up", "mismatched button",
                               "changed hit", "no press hit"].contains(mode)
            if alternate { up.setIntegerValueField(.mouseEventNumber, value: 8) }
            if mode == "no ID" || mode == "wrong geometry" {
                for event in [down, up] {
                    event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: mode == "no ID" ? 0 : 99)
                }
            }
            if mode == "conflict" { up.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: 99) }
            if mode == "late" { up.timestamp = down.timestamp + 5_000_000_000 }
            if mode == "reversed" { up.timestamp = down.timestamp - 1 }
            if mode == "foreign" { up.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()+1)) }
            if mode == "missing number" { up.setIntegerValueField(.mouseEventNumber, value: 0) }
            if mode == "control on up" { up.flags = .maskControl }
            if mode == "mismatched button" { up.setIntegerValueField(.mouseEventButtonNumber, value: 2) }
            app.fixtureAXActive = mode != "not active"
            let before = app.hits
            tap.event(.leftMouseDown, down)
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
            if mode != "not active" { app.fixtureFocus = window; app.fixtureWindow = window }
            if mode != "title button" { app.fixtureHit = mode == "changed hit" || mode == "other hit" ? item.button.cell : window }
            if mode == "other window" { app.fixtureHit = sibling.window }
            if mode == "wrong key" { app.fixtureWindow = sibling.window; app.fixtureFocus = sibling.window }
            if mode.hasPrefix("no AX key") {
                app.fixtureWindow = nil
                app.fixtureFocus = mode == "no AX key" ? nil :
                    mode == "no AX key with control" ? item.text : sibling.text
            }
            if mode == "switched owner" {
                app.setAccessibilityWindows([sibling.window])
                app.fixtureHit = sibling.window
            }
            if mode == "transient" { app.emptyHits = 1 }
            if mode == "absent" { app.fixtureHit = nil }
            if mode == "drag" { tap.event(.leftMouseDragged, try mouseValue(.leftMouseDragged, at: point)) }
            tap.event(mode == "mismatched button" ? .otherMouseUp : .leftMouseUp, up)
            RunLoop.main.run(until: Date().addingTimeInterval(0.055))
            let counts = session.mouseRegistration.counts
            app.setAccessibilityWindows([window, sibling.window])
            let matches = counts[.invalid] == 1 && counts[.reset] == 1 && counts[.written] == nil &&
                counts[.received] == 2 && counts[.down] == 1 && counts[.up] == 1
            print("PAIR \(mode) hits=\(app.hits-before) sameSignature=\(matches) \(session.mouseRegistration.summary)")
            // The receiver identified the same window before its AX
            // frontmost flag became true. Only the click has evidence.
            let valid = ["matched", "different number", "missing pointer", "not active", "transient", "title button",
                         "no AX key", "no AX key with control"].contains(mode)
            let summary = session.mouseRegistration.summary
            if mode == "absent" {
                try check("no result on either request never inherits the press hit",
                          counts[.upMiss] == 1 && counts[.reset] == 1 && summary.contains("upEmpty=1"))
            }
            if mode == "transient" {
                try check("only an empty directed hit may retry", summary.contains("upRetry=1") && counts[.upMiss] == nil)
            }
            if mode == "other window" {
                try check("two live AX windows with no independent geometry cannot share a pointer claim",
                          summary.contains("upOtherWindow=1") && summary.contains("bothOwnersListed=1") &&
                          summary.contains("splitHit=1") && counts[.cancelled] == 1 && !summary.contains("upRetry"))
            }
            if mode == "switched owner" {
                try check("a retired press handle cannot be borrowed by a new one",
                          summary.contains("upOtherWindow=1") && summary.contains("firstOwnerGone=1") &&
                          counts[.upMiss] == 1 && !summary.contains("upRetry"))
            }
            if mode == "wrong key" {
                try check("a different key window veto is visible",
                          counts[.cancelled] == 1 && summary.contains("vetoFocus=1") && summary.contains("otherKey=1"))
            }
            if mode.hasPrefix("no AX key") {
                try check("\(mode) has separate focus and receiver evidence",
                          summary.contains("missingKey=1") && !summary.contains("otherKey=") &&
                          summary.contains(mode == "no AX key" ? "noFocusElement=1" : "focusIsControl=1") &&
                          summary.contains(valid ? "pointerMatched=1" : "vetoFocusOwner=1"))
            }
            if mode == "secure" || mode == "excluded" {
                try check("privacy veto stays visible for \(mode)",
                          counts[.cancelled] == 1 && summary.contains(mode == "secure" ? "vetoSecure=1" : "vetoPress=1"))
            }
            if valid {
                let role = mode == "title button" ? "Button" : "Window"
                try check("both hit roles survive the \(mode) observation",
                          summary.contains("down" + role + "=1") && summary.contains("up" + role + "=1") &&
                          sink.last?.body["mouse"]?["target"]?["role"]?.text == "AX" + role)
            }
            // The receiver's coarse AXWindow gets a fresh hit test after
            // activation. A direct button or an undirected pair needs none.
            let expectedHits = 2 + (mode == "transient" ? 1 : 0) + (alternate && mode != "title button" ? 1 : 0)
            try check("\(mode) preserves the actual receiving window or rejects an unverified gesture",
                      sink.events.filter { $0.kind == "mouse.click" }.count == (valid ? 1 : 0) &&
                      (!valid || (app.hits - before == expectedHits && counts[.written] == 1 &&
                                  sink.last?.body["window"]?["windowID"] == .int(70))))
        }
    }
}
