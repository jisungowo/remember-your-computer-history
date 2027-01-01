import AppKit
import RecorderCapture
import RecorderStore

// Checks written from spec/capture.md, about one file per section. Only
// synthetic text, the hidden test window and events that stay in this process.

/// The options of the installed app, for one synthetic application.
/// Helper
@MainActor
func daily(_ sink: Sink, name: String = bundle, sites: WebsitePolicy? = nil,
           permissions: @escaping () -> CapturePermissions = { specGranted }) -> CaptureSession {
    let configuration = CaptureConfiguration(
        bundleIdentifiers: [name], recordContent: true, recordActions: true, recordKeyboard: true, recordKeyboardText: true,
        websitePolicy: sites, compactTrees: true, privateTitlesInBrowsersOnly: true, labelsPasswordFields: true,
        skipsUnreadableParts: true, settlesBursts: true, marksShown: true, readsLightly: true)
    return CaptureSession(configuration: configuration, sink: sink,
                          source: .inProcess(bundleIdentifier: name, permissionProvider: permissions))
}

let specGranted = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)

/// Helper
@MainActor
func settle(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

/// A key that exists only in this process.
/// Helper
func specKey(_ code: Int, _ text: String, _ flags: CGEventFlags = []) throws -> CGEvent {
    guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true) else {
        throw Failed(label: "missing in-memory key")
    }
    event.flags = flags
    event.timestamp = DispatchTime.now().uptimeNanoseconds
    event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
    let units = Array(text.utf16)
    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
    return event
}

/// An in-memory wheel event for this process.
/// Helper
func specWheel(_ y: Int32, phase: Int64 = 0, momentum: Int64 = 0, source: Int64 = 0, at point: CGPoint = .zero) throws -> CGEvent {
    guard let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: y, wheel2: 0, wheel3: 0) else {
        throw Failed(label: "missing in-memory wheel event")
    }
    event.location = point
    event.timestamp = DispatchTime.now().uptimeNanoseconds
    event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
    event.setIntegerValueField(.eventSourceUnixProcessID, value: source)
    event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
    event.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
    event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
    return event
}

extension Sink {
    var typed: [String] { rows("keyboard.text_input").compactMap { $0.body["keyboard"]?["text"]?.text } }
    func rows(_ kind: String) -> [Event] { events.filter { $0.kind == kind } }
}

/// Runs one group by its name, or all of them.
/// Helper
@MainActor
func captureSpecChecks(_ app: FixtureApplication, only name: String? = nil) throws {
    let groups: [(String, @MainActor (FixtureApplication) throws -> Void)] = [
        ("range", rangeChecks), ("private", privateChecks), ("names", privateNameChecks), ("excursion", excursionChecks), ("password", passwordChecks), ("moment", momentChecks), ("sites", siteRuleChecks), ("change", changeChecks), ("repeat", repeatChecks), ("tick", tickChecks), ("unread", unreadChecks),
        ("order", orderChecks), ("emitter", emitterChecks), ("clue", clueChecks), ("gap", gapChecks),
        ("receiver", receiverChecks), ("activation", activationChecks), ("pair", handoffPairChecks), ("shown", shownChecks), ("scroll", scrollChecks), ("leaving", leavingChecks), ("light", lightChecks)
    ]
    let chosen = groups.filter { name == nil || $0.0 == name }
    guard !chosen.isEmpty else { throw Failed(label: "no such group") }
    for group in chosen { try group.1(app) }
}
