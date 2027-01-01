import AppKit
import Foundation
import RecorderCapture
import RecorderStore

/// Spec: capture.md 窗口里记多少, 记录项
/// Spec: product.md 承诺和目标
@MainActor
func treeChecks() throws -> (frames: [Event], full: [Event]) {
    let first = Fixture(), second = Fixture()
    let sink = Sink(), session = local(sink)
    var frames: [Event] = [], full: [Event] = []
    var previous: NSWindow?
    func sample(_ fixture: Fixture) throws {
        let time = epoch.addingTimeInterval(Double(frames.count))
        let fresh = Sink(), reference = local(fresh)
        let target: NSView = fixture.text.window == nil ? fixture.button : fixture.text
        try reference.start(at: time)
        try reference.capture(window: fixture.window, target: target, at: time)
        let action: CaptureAction? = previous === fixture.window ? .click() : nil
        try session.capture(window: fixture.window, target: target, action: action, at: time)
        previous = fixture.window
        guard let frame = sink.last, let baseline = fresh.last,
              frame.time == time, frame.mode != nil, baseline.mode == "fullTree" else {
            throw Failed(label: "a local AppKit observation did not produce a tree")
        }
        frames.append(frame)
        full.append(baseline)
        try reference.stop(at: time)
    }

    try session.capture(window: first.window, at: epoch)
    try check("default stopped, no implicit recording", sink.events.isEmpty && session.status.state == .stopped)
    try session.start(at: epoch)
    try session.start(at: epoch)
    try sample(first)
    guard let standard = NSAccessibility.Role.window.description(with: .standardWindow),
          let editor = NSAccessibility.Role.textArea.description(with: nil),
          let button = NSAccessibility.Role.button.description(with: nil) else {
        throw Failed(label: "AppKit role localization unavailable")
    }
    try check("hidden real AppKit window, editor and button in a full tree",
              frames[0].kind == "local.interface_snapshot" && frames[0].mode == "fullTree" &&
              frames[0].text?.hasPrefix("0 " + standard + " Fixture") == true &&
              frames[0].text?.contains(editor) == true &&
              frames[0].text?.contains("sample-v1") == true && frames[0].text?.contains(button) == true)
    first.text.string = "sample-v2\n2 fake row\n+\t3 fake edit\nRemoved element IDs: 1-2\n🚀"
    let reads = first.text.reads
    for i in 0..<10 {
        first.text.setSelectedRange(NSRange(location: i, length: 0))
        try session.capture(window: first.window, target: first.text, at: epoch)
    }
    try check("idle edits and caret movement read no values and create no window changes",
              sink.events.count == 2 && first.text.reads == reads)
    try sample(first)
    try check("first click includes the updated escaped text independently", frames[1].kind == "mouse.click" &&
              frames[1].mode == "fullTree" &&
              frames[1].text?.contains("sample-v2") == true && frames[1].text?.hasPrefix("0 ") == true)
    try check("single click omits clickCount, empty modifiers and false secureInput",
              frames[1].body["mouse"]?["clickCount"] == nil && frames[1].body["mouse"]?["modifiers"] == nil &&
              frames[1].body["app"]?["secureInput"] == nil)
    try sample(first)
    try check("unchanged action is no_change", frames[2].mode == "diffFromPrevious" &&
              frames[2].text == "no_change")
    try sample(second)
    try sample(first)
    try check("switching identical-title windows resets the tree in both directions",
              frames[3].mode == "fullTree" && frames[4].mode == "fullTree" &&
              frames[3].body["window"]?["windowID"] != frames[2].body["window"]?["windowID"] &&
              frames[4].body["window"]?["windowID"] == frames[2].body["window"]?["windowID"])
    let extras = [NSTextField(labelWithString: "A"), NSTextField(labelWithString: "B")]
    for view in extras { first.window.contentView?.addSubview(view) }
    try sample(first)
    for view in extras { view.removeFromSuperview() }
    try sample(first)
    try check("real insertion and removal range", frames[5].text?.contains("+") == true &&
              frames[6].text?.hasPrefix("Removed element IDs: ") == true)
    first.text.removeFromSuperview()
    try sample(first)
    first.text.string = "e\u{301}\r\n~0 text\tquoted \"\\\"\0"
    first.window.contentView?.addSubview(first.text)
    try sample(first)
    first.button.removeFromSuperview()
    try sample(first)
    first.window.contentView?.addSubview(first.button)
    try sample(first)
    try session.capture(window: first.window, target: first.text, at: epoch.addingTimeInterval(600))
    try session.capture(window: first.window, target: first.text, action: .click(), at: epoch.addingTimeInterval(600))
    try check("new UTC segment starts its first action with a full tree",
              sink.last?.mode == "fullTree" && sink.last?.kind == "mouse.click")
    session.pause()
    let total = sink.events.count
    try session.capture(window: first.window, at: epoch.addingTimeInterval(601))
    try check("pause ignores samples", session.status.state == .paused && sink.events.count == total)
    session.resume()
    try session.capture(window: first.window, at: epoch.addingTimeInterval(602))
    try check("resume in the same window does not invent a window switch", sink.events.count == total)
    try session.capture(window: first.window, target: first.text, action: .submit, at: epoch.addingTimeInterval(602))
    try check("resume invalidates the baseline", session.status.state == .running && sink.last?.mode == "fullTree" &&
              sink.last?.kind == "keyboard.submit")
    try session.stop(at: epoch.addingTimeInterval(603))
    try session.stop(at: epoch.addingTimeInterval(603))
    try check("idempotent lifecycle, marker bodies empty, sink owns identity",
              sink.events.first?.kind == "session.started" && sink.events.first?.own.isEmpty == true &&
              sink.last?.kind == "session.ended" && sink.last?.own.isEmpty == true &&
              sink.events.count == frames.count + 4 && session.status.eventCount == sink.events.count)
    try check("no window was ordered front or activated",
              !first.window.isVisible && !second.window.isVisible && !first.window.isKeyWindow && !NSApp.isActive)
    return (frames, full)
}

/// Spec: capture.md 记录项
@MainActor
func actionChecks() throws -> [Event] {
    let fixture = Fixture()
    let sink = Sink(), session = local(sink)
    let window = fixture.window, text = fixture.text, button = fixture.button
    try session.start(at: epoch)
    text.string = "hello 🚀 end"
    text.setSelectedRange(NSRange(location: 0, length: 0))
    try session.capture(window: window, target: text, at: epoch)
    text.setSelectedRange(NSRange(location: 6, length: 2))
    try session.capture(window: window, target: text, at: epoch)
    let selection = sink.last?.body["selection"]
    try check("selection.changed includes target, UTF-16 range and selected text",
              sink.last?.kind == "selection.changed" && selection?["selectedText"] == .string("🚀") &&
              selection?["selectedRange"] == .object(["location": .int(6), "length": .int(2)]) &&
              selection?["target"]?["value"] == .string("hello 🚀 end") && selection?["selectedItems"] == nil &&
              sink.last?.body["ax"] == nil)
    text.setSelectedRange(NSRange(location: 8, length: 0))
    try session.capture(window: window, target: text, at: epoch)
    try check("cleared text selection", sink.last?.kind == "selection.changed" &&
              sink.last?.body["selection"]?["selectedRange"]?["length"] == .int(0))

    text.setSelectedRange(NSRange(location: 0, length: 5))
    try session.capture(window: window, target: text, action: .click(clickCount: 2), at: epoch)
    try session.capture(window: window, target: text, at: epoch)
    try check("a concurrent action does not consume an unpublished selection",
              sink.last?.kind == "selection.changed" && sink.last?.body["ax"] == nil &&
              sink.last?.body["selection"]?["selectedText"] == .string("hello"))

    let readsBefore = text.reads
    try session.capture(window: window, target: text, action: .shortcut(.returnKey), at: epoch)
    let keyboard = sink.last?.body["keyboard"]
    try check("AX tree and action share a single control value read", text.reads == readsBefore + 1)
    try check("explicit Return captures pre-clear value, no invented submit or key text",
              sink.last?.kind == "keyboard.shortcut" && keyboard?["keyEquivalent"] == .string("return") &&
              keyboard?["modifiers"] == nil && keyboard?["text"] == nil &&
              keyboard?["target"]?["value"] == .string(text.string))
    try session.capture(window: window, target: text, action: .submit, at: epoch)
    text.string = ""
    try check("explicit submit callback is separate", sink.last?.kind == "keyboard.submit" &&
              sink.last?.body["keyboard"]?["keyEquivalent"] == .string("return") &&
              sink.last?.body["keyboard"]?["target"]?["value"] == .string("hello 🚀 end"))
    try session.capture(window: window, target: button, action: .click(clickCount: 2, modifiers: [.shift]), at: epoch)
    let mouse = sink.last?.body["mouse"]
    try check("mouse.click button, count, modifiers and target", sink.last?.kind == "mouse.click" &&
              mouse?["button"] == .string("left") && mouse?["clickCount"] == .int(2) &&
              mouse?["modifiers"] == .array([.string("shift")]) && mouse?["target"]?["role"] == .string("AXButton"))
    try session.capture(window: window, target: button, action: .contextMenu(), at: epoch)
    try check("explicit context menu", sink.last?.kind == "mouse.context_menu")
    try session.capture(window: window, target: button, action: .drag(origin: text), at: epoch)
    let drag = sink.last?.body["mouse"]
    try check("drag endpoints share selected app and window", sink.last?.kind == "mouse.drag" &&
              drag?["clickCount"] == .int(0) && drag?["target"] == nil && drag?["modifiers"] == nil &&
              drag?["origin"]?["app"] == sink.last?.body["app"] &&
              drag?["destination"]?["window"] == sink.last?.body["window"] &&
              drag?["origin"]?["element"]?["role"] == .string("AXTextArea") &&
              drag?["destination"]?["element"]?["role"] == .string("AXButton"))
    try session.stop(at: epoch)
    return sink.events
}

/// A named diagnostic is opt-in. A typo must never start the entire suite.
/// Helper
@MainActor
private func selectedChecks(_ app: FixtureApplication, _ flag: String, extra: ArraySlice<String>) throws {
    if flag == "--capture-spec", extra.count <= 1 {
        return try captureSpecChecks(app, only: extra.first)
    }
    if flag == "--contract-writer", extra.count == 1, let value = extra.first, let token = UUID(uuidString: value) {
        return try integrationWriter(token)
    }
    guard extra.isEmpty else { throw Failed(label: "unexpected arguments for capture check") }
    switch flag {
    case "--tap-lifecycle": try tapLifecycleChecks()
    case "--ax-resilience": try axResilienceChecks(app)
    case "--early-click":
        try earlyClickChecks(app)
        try pressChecks(app)
    case "--list-selection": try listSelectionChecks(app)
    case "--announced": try announcedChecks(app)
    case "--privacy": _ = try privacyChecks()
    case "--redaction": try redactionChecks()
    case "--attached": try attachedChecks(app)
    case "--compact": try compactChecks(app)
    case "--typed-runs": try typedRunChecks(app)
    case "--recovery-panel", "--recovery-path", "--recovery-scope", "--recovery-return", "--recovery-twins":
        try recoveryChecks(app, group: flag)
    case "--resume-screen", "--address-screen", "--resume-scope":
        try screenChecks(app, group: flag)
    case let name where name.hasPrefix("--cut-"):
        try lifecycleCuts(app, path: String(name.dropFirst("--cut-".count)))
    case "--passive-actions": try passiveActionsChecks(app)
    case "--passive-content": try passiveContentChecks(app)
    case "--command-supplement": try commandSupplementChecks(app)
    case "--app-contract": try integrationChecks(app)
    case "--self-supplement-rotation": try supplementRotationChecks(app)
    case "--self-supplement-scope": try supplementScopeChecks(app)
    case "--self-equal-help": try equalHelpChecks(app)
    case "--excluded-selection": try excludedSelectionChecks(app)
    case "--startup": try startupChecks(app)
    case "--handoff-peer": try serveHandoffPeer(app)
    case "--self-remote-handoff": try remoteHandoffChecks(app)
    case "--self-window-alias": try windowAliasChecks(app)
    case "--self-heading": try headingChecks(app)
    case "--self-control-click": try controlClickChecks(app)
    case "--self-drop": try overlayChecks(app)
    case "--drop-peer": try serveDragPeer(app)
    case "--self-activation": try activationChecks(app)
    case "--handoff-pair": try handoffPairChecks(app)
    case "--command-order": try commandOrderChecks(app)
    case "--handoff-commands": try handoffCommandChecks(app)
    case "--self-handoff": try handoffChecks(app)
    case "--click-range": try clickRangeChecks(app)
    case "--self-list": try listUpdateChecks(app)
    case "--self-replacement": try replacementChecks(app)
    case "--self-web-text": try webTextChecks(app)
    case "--self-web-boundaries": try webBoundaryChecks(app)
    case "--self-page": try pageChecks(app)
    case "--self-sites": try siteChecks(app)
    case "--self-navigation": try navigationChecks(app)
    case "--self-renderer": try rendererChecks(app)
    case "--self-help": try helpChecks(app)
    case "--self-load": try delayedInterfaceChecks(app)
    case "--self-fields": try adjacentFieldChecks(app)
    case "--self-titles": try titleClickChecks(app)
    case "--self-inactive", "--self-inactive-window": try inactiveClickChecks(app, realWindow: flag == "--self-inactive-window")
    case "--ax-syntax", "--ax-words", "--ax-literal", "--ax-search", "--ax-deep", "--ax-small", "--ax-wide",
         "--ax-value", "--ax-help", "--ax-boundaries", "--ax-slow", "--ax-overflow", "--ax-guards", "--ax-capacity":
        try largeInterfaceChecks(app, flag: flag)
    case "--ax-limits": try axLimitChecks(app)
    case "--input-fragments": try inputFragmentChecks(app)
    case "--table-rows": try tableChecks(app)
    case "--byte-fidelity": try byteChecks(app)
    case "--segment-edges": try segmentEdgeChecks(app)
    case "--focus-recovery": try focusRecoveryChecks(app)
    case "--self-form": try formSequenceChecks(app)
    case "--self-initial": try initialEditorChecks(app)
    case "--self-controls": try controlStateChecks(app)
    case "--self-selection-order": try selectionOrderChecks(app)
    case "--self-observer": try selfObserverCheck(app)
    case "--self-window": try selfWindowCheck(app)
    case "--self-geometry": try selfGeometryCheck(app)
    case "--window-retry": try windowRetryChecks(app)
    case "--self-fresh": try freshWindowChecks(app)
    case "--self-edits": try selfEditChecks(app)
    case "--self-boundaries": try selfBoundaryChecks(app)
    case "--self-sentinel": try selfSentinelChecks(app)
    case "--audit":
        try checkNoPosting()
        try checkNothingLeaves()
    case "--source-checks": try sourceChecks()
    case "--self-mouse": try selfMouseChecks(app)
    case "--self-keyboard": try selfKeyboardChecks(app)
    case "--self-versions", "--self-return": try editorVersionChecks(app, returnOnly: flag == "--self-return")
    case "--self-popup": try popupChecks(app)
    case "--self-refocus", "--self-registration": try receiverContinuity(app, recorderFirst: flag == "--self-registration")
    case "--self-scope": try selfScopeChecks(app)
    case "--benchmark": try benchmark(app)
    default: throw Failed(label: "unknown capture check; omit the arguments to run the full suite")
    }
}

/// Mechanism: the hidden process stays in the background.
@MainActor
func runChecks() throws {
    guard let app = FixtureApplication.shared as? FixtureApplication else {
        throw Failed(label: "could not initialize the fixture application")
    }
    app.setActivationPolicy(.prohibited)
    guard !app.isActive, app.keyWindow == nil, app.activationPolicy() != .regular else {
        throw Failed(label: "fixture must be inactive before AX initialization")
    }
    app.finishLaunching()
    let arguments = CommandLine.arguments.dropFirst()
    if let flag = arguments.first { return try selectedChecks(app, flag, extra: arguments.dropFirst()) }

    try checkNothingLeaves()
    try tapLifecycleChecks()
    try typedTextBufferChecks()
    try editorDeltaChecks()
    let frames = try treeChecks()
    let own = try ownAXChecks(app)
    let actions = try actionChecks()
    let edits = try inputChecks()
    let metadata = try privacyChecks()
    let items = try itemChecks()
    let urls = try urlChecks()
    try permissionChecks()
    try observationChecks()
    try failureChecks()
    try redactionChecks()
    try captureSpecChecks(app)
    try verifyDecoder(events: frames.frames, full: frames.full, other: actions + edits + metadata + items + urls + own)
    try check("process stayed inactive", !app.isActive && app.keyWindow == nil)
}

MainActor.assumeIsolated {
    do {
        try runChecks()
        print("PASS recorder-capture-checks")
    } catch let failure as Failed {
        print("FAIL \(failure.label)")
        exit(1)
    } catch {
        print("FAIL unexpected check error")
        exit(1)
    }
}
