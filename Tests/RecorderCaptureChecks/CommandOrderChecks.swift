import AppKit
import ApplicationServices
import Carbon.HIToolbox
import RecorderCapture
import RecorderStore

private let permit = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)

/// The next operation is queued after the host has installed the preceding
/// command's result. No elapsed time is used to synchronize the two actions.
/// Spec: capture.md 共同字段, 记录项
@MainActor
func commandOrderChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let field = NSTextField(string: "Start")
        let window = fixture.window
        window.contentView!.addSubview(field)
        app.fixtureFocus = field.cell
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordKeyboard: true)
        for mode in ["inline", "queued", "held", "cleared", "busy"] {
            field.stringValue = "Start"
            var observed = [String]()
            let first = mode == "cleared" ? "" : "Version45"
            let rows = try storedEvents { store in
                let session = CaptureSession(configuration: config, sink: store,
                    source: .inProcess(bundleIdentifier: bundle) { permit })
                try session.start(pollingInterval: nil)
                try session.captureOwnAX(window: window)
                session.ownAXBatch = { names, values in
                    if let role = names.firstIndex(of: kAXRoleAttribute), values[role] as? String == kAXTextFieldRole,
                       let slot = names.firstIndex(of: kAXValueAttribute), let value = values[slot] as? String {
                        observed.append(value)
                    }
                    return values
                }
                let command = try session.ownKeyboard()
                let second = try commandValue(kVK_Escape)
                command(.keyDown, try commandValue(kVK_Return))
                if mode != "queued" { field.stringValue = first }
                if mode == "held" {
                    // Reproduce a busy main thread without changing the
                    // recorder or advancing the host to another operation.
                    Thread.sleep(forTimeInterval: 0.13)
                }
                if mode == "busy" {
                    // Same ordering as the Receiver's finite run-loop slice:
                    // an overlong main-queue job consumes the entire slice.
                    // On return the host advances to the next operation.
                    DispatchQueue.main.async { Thread.sleep(forTimeInterval: 0.135) }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.11))
                    field.stringValue = "Version46"
                    command(.keyDown, second)
                } else {
                    DispatchQueue.main.async {
                        if mode == "queued" { field.stringValue = first }
                        DispatchQueue.main.async {
                            field.stringValue = "Version46"
                            command(.keyDown, second)
                        }
                    }
                }
                let deadline = Date().addingTimeInterval(1)
                while session.status.eventCount < 4 && Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.01))
                }
                try session.stop()
                return Date()
            }.flatMap(\.events)
            let keys = rows.filter { ($0["kind"] as? String)?.hasPrefix("keyboard.") == true }
            let target = keys.map { (($0["keyboard"] as? [String:Any])?["target"] as? [String:String])?["value"] }
            print("ORDER \(mode) observations=\(observed) target=\(target.map { $0 ?? "<omitted>" })")
            try check("\(mode) the later command never supplies the earlier target",
                      keys.compactMap { $0["kind"] as? String } == ["keyboard.submit", "keyboard.shortcut"] &&
                      target == [first.isEmpty ? nil : first, "Version46"] && observed == [first, "Version46"])
        }
    }
}

/// Spec: capture.md 记录项
@MainActor
func handoffCommandChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { item in
        let window = item.window, rect = CGRect(x: 8, y: 12, width: 400, height: 210)
        let entry: NSDictionary = [kCGWindowOwnerPID as String: getpid(), kCGWindowNumber as String: 70,
                                   kCGWindowBounds as String: rect.dictionaryRepresentation]
        let field = NSTextField(string: "Trial value")
        field.setAccessibilityLabel("Single")
        window.contentView!.addSubview(field)
        defer { app.fixtureAXActive = false; app.fixtureHit = nil }
        let keys: [(Int, CGEventFlags)] = [
            (kVK_Tab, []), (kVK_Return, []), (kVK_Escape, []), (kVK_Tab, .maskShift),
            (kVK_RightArrow, .maskShift), (kVK_LeftArrow, []), (kVK_UpArrow, []), (kVK_DownArrow, []),
            (kVK_ANSI_K, [.maskCommand, .maskShift]), (kVK_ANSI_A, .maskCommand)
        ]
        let expected = ["tab","return","escape","tab","right_arrow","left_arrow","up_arrow","down_arrow","K","a"]
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true,
                                          recordActions: true, recordKeyboard: true)
        let rows = try storedEvents { store in
            let session = CaptureSession(configuration: config, sink: store,
                                         source: .inProcess(bundleIdentifier: bundle) { permit })
            session.ownWindowGeometry = ({ rect }, { [entry] })
            app.fixtureWindow = nil
            app.fixtureFocus = nil
            app.fixtureHit = window
            try session.start(pollingInterval: nil)
            let tap = try session.watchOwnMouse(window: window)
            app.fixtureAXActive = true
            app.fixtureWindow = window
            app.fixtureFocus = field.cell
            for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                let event = try mouseValue(type)
                event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: 70)
                tap.event(type, event)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.12))
            let port = try session.ownKeyboard()
            for (key, flags) in keys { port(.keyDown, try commandValue(key, flags)) }
            for key in [kVK_ANSI_X, kVK_Space, kVK_Delete] { port(.keyDown, try commandValue(key)) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            try session.stop()
            return Date()
        }.flatMap(\.events)
        let events = rows.filter { $0["keyboard"] != nil }
        let fields = events.compactMap { $0["keyboard"] as? [String:Any] }
        let names = fields.compactMap { $0["keyEquivalent"] as? String }
        print("DIRECTED expected=\(keys.count) observed=\(names)")
        try check("ordinary typing is absent, all verified commands keep their names and order", names == expected &&
                  rows.count == 3 + expected.count && events[1]["kind"] as? String == "keyboard.submit" &&
                  events.filter { $0["kind"] as? String == "keyboard.shortcut" }.count == 9)
        try check("directed commands use real focus, window and modifiers",
                  fields[8]["modifiers"] as? [String] == ["command","shift"] &&
                  fields[3]["modifiers"] as? [String] == ["shift"] &&
                  fields.allSatisfy { ($0["target"] as? [String:String])?["value"] == "Trial value" && $0["text"] == nil } &&
                  events.allSatisfy { ($0["window"] as? [String:Any])?["windowID"] as? Int == 70 })
    }
}
