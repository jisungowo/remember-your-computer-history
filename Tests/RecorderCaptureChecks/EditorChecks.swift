import AppKit
import ApplicationServices
import Foundation
import RecorderCapture
import RecorderStore

private let editKind = "local.editor_value_changed"

/// Helper
@MainActor
private func runLoop(_ seconds: TimeInterval) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
}

/// Helper
@MainActor
private func replace(_ text: NSTextView, with value: String) {
    text.insertText(value, replacementRange: NSRange(location: 0, length: text.string.utf16.count))
}

/// Only the initial window and explicit scope changes/actions are sampled
/// manually. AppKit generates the notifications for each programmatic edit.
@MainActor
private final class EditProbe {
    let sink = Sink()
    let session: CaptureSession
    let fixture: Fixture
    private(set) var registered = false
    private(set) var notices = 0
    private(set) var samples: [Double] = []

    init(_ fixture: Fixture, content: Bool = true, actions: Bool = true,
         permissions: (() -> CapturePermissions)? = nil) throws {
        self.fixture = fixture
        session = local(sink, content: content, actions: actions, excluded: ["^excluded"],
                        permissions: permissions)
        fixture.text.setSelectedRange(NSRange(location: 0, length: 0))
        try session.start(pollingInterval: nil)
        try watch()
    }

    func watch() throws {
        try session.captureOwnAX(window: fixture.window)
        try session.watchOwnAXChanges(window: fixture.window, valueNoticed: { [weak self] in
            self?.notices += 1
        }, valueSampled: { [weak self] time in
            self?.samples.append(time)
        }, registration: { [weak self] name, result in
            if name == kAXValueChangedNotification { self?.registered = result == .success }
        })
    }

    func begin(_ value: String, wait: TimeInterval = 0.12) throws {
        let before = notices
        replace(fixture.text, with: value)
        runLoop(wait)
        guard notices > before else { throw Failed(label: "missing own AXValueChanged during edit") }
    }

    var edits: [Event] { sink.events.filter { $0.kind == editKind } }
    var writes: Int { sink.events.count + sink.suppressed.count }
}

/// Helper
@MainActor
func selfEditChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        // Preserve literal quotes and punctuation regardless of host defaults.
        fixture.text.isAutomaticQuoteSubstitutionEnabled = false
        fixture.text.isAutomaticDashSubstitutionEnabled = false
        fixture.text.isContinuousSpellCheckingEnabled = false
        fixture.text.isGrammarCheckingEnabled = false
        try editReadback(fixture)
        try editRetention(fixture)
        try editTransitions(app, fixture)
        try editPrivacy(fixture)
    }
}

/// Spec: capture.md 记录项
/// Mechanism: how many reads a burst takes.
@MainActor
private func editRetention(_ fixture: Fixture) throws {
    let editor = fixture.text, window = fixture.window
    editor.string = "abc"
    let probe = try EditProbe(fixture)
    let sink = probe.sink, session = probe.session
    defer { try? session.stop() }
    try check("real own-PID AXValueChanged registered after one full tree, polling off",
              probe.registered && sink.events.map(\.kind) == ["session.started", "local.interface_snapshot"] &&
              sink.last?.mode == "fullTree")
    let reads = editor.reads
    let letters = "abcdefghijklmnopqrst"
    for (index, letter) in letters.enumerated() {
        editor.insertText(String(letter), replacementRange: NSRange(location: 3 + index, length: 0))
        if index == 9 { runLoop(0.55) }
    }
    runLoop(0.65)
    let earlyReads = editor.reads - reads
    try check("two bursts span one second with one provisional read each and no intermediate writes",
              probe.notices > 1 && probe.writes == 2 && probe.samples.isEmpty && earlyReads == 2)
    runLoop(0.65)
    let final = "abc" + letters
    print("EDIT insertions=20 AXValueChanged=\(probe.notices) provisionalReads=\(earlyReads) settledSamples=\(probe.samples.count) edits=\(probe.edits.count) suppressed=\(sink.suppressed.count)")
    guard let event = sink.last else { throw Failed(label: "missing final event") }
    try check("20 real insertions leave exactly one final value and no other writes",
              probe.samples.count == 1 && probe.writes == 3 && event.kind == editKind &&
              event.body["editor"]?["value"] == .string(final) && editor.reads == reads + earlyReads + 1)
    try check("local editor payload scoped to original app and window, no AX, input or submission",
              Set(event.own.keys) == ["app", "window", "editor"] &&
              event.body["editor"]?["role"] == .string(kAXTextAreaRole) &&
              event.body["app"] == sink.events[1].body["app"] &&
              event.body["window"] == sink.events[1].body["window"])
    // Fix the AX segment for this comparison even if the real clock crosses
    // a ten-minute boundary while the observer is settling.
    let segmentTime = sink.events[1].time
    try session.captureOwnAX(window: window, action: .click(), at: segmentTime)
    let changed = sink.last
    try session.captureOwnAX(window: window, action: .click(), at: segmentTime)
    try check("first action carries its full tree, second is no_change",
              changed?.kind == "mouse.click" && changed?.mode == "fullTree" &&
              changed?.text?.contains(final) == true && sink.last?.text == "no_change" && probe.edits.count == 1)

    let sameLength = "abd" + letters
    try probe.begin(sameLength)
    runLoop(1.1)
    try check("same-length abc to abd replacement retained exactly once",
              probe.edits.count == 2 && sink.last?.body["editor"]?["value"] == .string(sameLength))
    let count = probe.writes
    try probe.begin(sameLength)
    runLoop(1.1)
    let idleReads = editor.reads
    for _ in 0..<20 { try session.captureOwnAX(window: window) }
    runLoop(1.1)
    try check("repeated identical AXValueChanged and idle probes cause zero writes",
              probe.writes == count && probe.samples.count == 3 && editor.reads == idleReads)
    try probe.begin("transient")
    try probe.begin(sameLength)
    runLoop(1.1)
    try check("editing and undoing before quiet time leaves no change", probe.writes == count)

    try probe.begin("action already observed")
    try session.captureOwnAX(window: window, action: .click(), at: segmentTime)
    runLoop(1.1)
    try check("an action diff never consumes a pending editor change",
              probe.writes == count + 2 && sink.events[count].kind == "mouse.click" &&
              sink.events[count].text?.contains("action already observed") == true &&
              probe.edits.count == 3 && sink.last?.body["editor"]?["value"] == .string("action already observed"))
    try probe.begin("selection already observed")
    editor.setSelectedRange(NSRange(location: 0, length: 9))
    runLoop(1.2)
    let selection = sink.events[count + 2]
    try check("selection before settlement retains its target and one independent editor change",
              probe.writes == count + 4 && selection.kind == "selection.changed" && selection.mode == nil &&
              selection.body["selection"]?["selectedText"] == .string("selection") &&
              selection.body["selection"]?["target"]?["value"] == .string("selection already observed") &&
              probe.edits.count == 4 && sink.last?.body["editor"]?["value"] == .string("selection already observed"))
    editor.setSelectedRange(NSRange(location: 0, length: 0))
    runLoop(0.5)
    try check("clearing a selection does not add window or editor events",
              probe.writes == count + 5 && sink.last?.kind == "selection.changed" &&
              sink.last?.body["selection"]?["selectedItems"] == nil &&
              sink.events.filter { $0.kind == "local.interface_snapshot" }.count == 1 &&
              !sink.events.contains { $0.kind.hasPrefix("keyboard.") })
    try probe.begin("")
    runLoop(1.1)
    try check("deleting the entire value records one explicit empty string",
              probe.writes == count + 6 && sink.last?.kind == editKind &&
              sink.last?.body["editor"]?["value"] == .string(""))
}

/// Spec: capture.md 记录项, 不记什么
@MainActor
private func editTransitions(_ app: FixtureApplication, _ fixture: Fixture) throws {
    let window = fixture.window, text = fixture.text
    let other = Fixture(window.title, deferCreation: false)
    app.setAccessibilityWindows([window, other.window])
    let probe = try EditProbe(fixture)
    defer { try? probe.session.stop() }
    try probe.begin("pending on old window")
    app.fixtureWindow = other.window
    app.fixtureFocus = other.text
    try probe.session.captureOwnAX(window: other.window)
    runLoop(1.1)
    try check("verified old edit precedes the next hidden window's full tree and keeps the old ID",
              probe.samples.isEmpty && probe.writes == 4 && !other.window.isVisible &&
              probe.sink.events[2].kind == editKind &&
              probe.sink.events[2].body["editor"]?["value"] == .string("pending on old window") &&
              probe.sink.events[2].body["window"] == probe.sink.events[1].body["window"] &&
              probe.sink.last?.kind == "window.changed" && probe.sink.last?.mode == "fullTree" &&
              probe.sink.last?.body["window"]?["windowID"] != probe.sink.events[1].body["window"]?["windowID"])
    try probe.session.stop()
    app.fixtureWindow = window
    app.fixtureFocus = text
    app.setAccessibilityWindows([window])

    let background = try EditProbe(fixture)
    try background.begin("lost foreground")
    try background.session.capture(window: window, isFrontmost: false)
    runLoop(1.1)
    try check("foreground exit finishes a verified pending edit once and cancels its timer",
              background.writes == 3 && background.samples.isEmpty &&
              background.edits.first?.body["editor"]?["value"] == .string("lost foreground"))
    try background.session.stop()

    let second = ProbeView(frame: NSRect(x: 0, y: 145, width: 210, height: 30))
    second.isAutomaticSpellingCorrectionEnabled = false
    second.isContinuousSpellCheckingEnabled = false
    second.isGrammarCheckingEnabled = false
    second.string = "other"
    window.contentView?.addSubview(second)
    let focus = try EditProbe(fixture)
    replace(second, with: "unfocused")
    runLoop(1.2)
    try check("real notification from an unfocused editor is ignored",
              focus.notices > 0 && focus.samples.isEmpty && focus.writes == 2)
    try focus.begin("lost focus")
    app.fixtureFocus = second
    runLoop(1.1)
    try check("changing focus retains the verified old value without a window switch",
              focus.writes == 3 && focus.edits.first?.body["editor"]?["value"] == .string("lost focus"))
    app.fixtureFocus = text
    try focus.session.captureOwnAX(window: window)
    try focus.begin("read only by settlement")
    text.isEditable = false
    runLoop(1.1)
    try check("a control that became read-only cannot emit an edit", focus.writes == 3)
    try focus.session.stop()
    text.isEditable = true

    let moved = try EditProbe(fixture)
    text.setSelectedRange(NSRange(location: 0, length: 2))
    runLoop(0.5)
    app.fixtureFocus = second
    try moved.session.captureOwnAX(window: window)
    replace(second, with: "new focused editor")
    runLoop(1.2)
    try check("moving from a selection to a new editor retains the change without a false clear or window event",
              moved.sink.events.map(\.kind) == ["session.started", "local.interface_snapshot", "selection.changed", editKind] &&
              moved.sink.last?.body["editor"]?["value"] == .string("new focused editor"))
    try moved.session.stop()
    app.fixtureFocus = text
    second.removeFromSuperview()

    // Keep the paused-only sentinel out of the resumed screen. This
    // control must stay completely silent, including all prior callbacks.
    let unchanged = "Editor before interruption"
    text.string = unchanged
    let paused = try EditProbe(fixture, actions: false)
    try paused.begin("pending before pause")
    paused.session.pause()
    let delivered = paused.notices
    replace(text, with: "during pause")
    runLoop(1.1)
    try check("pause cancels the timer and detaches the real observer",
              paused.notices == delivered && paused.samples.isEmpty && paused.writes == 2)
    text.string = unchanged
    paused.session.resume()
    try paused.watch()
    try paused.begin(unchanged)
    runLoop(1.1)
    try check("resume primes silently and never drains paused edits", paused.writes == 2)
    try paused.begin("after resume")
    runLoop(1.1)
    let pausedValue = try paused.sink.contains("during pause")
    try check("new stable value after resume works with action capture disabled",
              !pausedValue && paused.edits.count == 1 && paused.writes == 3 &&
              paused.edits.first?.body["editor"]?["value"] == .string("after resume"))
    try paused.begin("pending before stop")
    try paused.session.stop()
    runLoop(1.1)
    try check("stop leaves only the lifecycle marker after the last settled edit",
              paused.writes == 4 && paused.sink.last?.kind == "session.ended")
}

/// Spec: capture.md 不记什么, 排除, 没记到或只记到一部分
/// Mechanism: the option of the command line that leaves content out.
@MainActor
private func editPrivacy(_ fixture: Fixture) throws {
    let window = fixture.window, text = fixture.text
    let secret = "SYNTHETIC-BLOCKED"
    for barrier in ["secure focus", "secure sibling", "private title", "excluded title"] {
        text.string = "ordinary"
        let probe = try EditProbe(fixture)
        let reads = text.reads
        for _ in 0..<5 { replace(text, with: secret) }
        // Block the first possible read, including the provisional one.
        runLoop(0.02)
        let secure = NSSecureTextField(frame: NSRect(x: 0, y: 145, width: 210, height: 30))
        secure.stringValue = secret
        let title = window.title
        switch barrier {
        case "secure focus": text.setAccessibilitySubrole(.secureTextField)
        case "secure sibling": window.contentView?.addSubview(secure)
        case "private title": window.title = "Private Browsing"
        default: window.title = "Excluded window"
        }
        runLoop(1.15)
        for _ in 0..<10 { try probe.session.captureOwnAX(window: window) }
        let leaked = try probe.sink.contains(secret)
        // A title takes the whole window out. A password field leaves it in front.
        let ended = barrier.hasSuffix("title") ? 1 : 0
        try check("\(barrier) blocks one burst once, no values or idle suppressions",
                  probe.notices >= 1 && probe.sink.events.count == 2 + ended && !leaked &&
                  probe.sink.events.filter { $0.kind == "local.front_ended" }.count == ended &&
                  probe.session.status.suppressedEventCount == 1 && probe.sink.suppressed.count == 1 &&
                  text.reads == reads)
        try probe.session.stop()
        text.setAccessibilitySubrole(nil)
        window.title = title
        secure.removeFromSuperview()
    }

    let off = try EditProbe(fixture, content: false)
    let reads = text.reads
    replace(text, with: "SYNTHETIC-DISABLED")
    runLoop(1.2)
    let leaked = try off.sink.contains("SYNTHETIC")
    try check("content off registers no value observer and reads, writes or suppresses no edit",
              !off.registered && !leaked && off.writes == 2 && text.reads == reads)
    try off.session.stop()

    let skipped = Sink(), unselected = local(skipped, selected: [])
    try unselected.start(pollingInterval: nil)
    try unselected.captureOwnAX(window: window)
    do {
        try unselected.watchOwnAXChanges(window: window)
        throw Failed(label: "observer installed for unselected source")
    } catch CaptureError.wrongSource {}
    replace(text, with: "unselected")
    runLoop(1.1)
    try check("unselected bundle installs no observer or activity",
              skipped.events.map(\.kind) == ["session.started"] && skipped.suppressed.isEmpty && text.reads == reads)
    try unselected.stop()

    for secure in [true, false] {
        var state = CapturePermissions(accessibilityTrusted: true, secureInput: false)
        let probe = try EditProbe(fixture, permissions: { state })
        let before = text.reads
        try probe.begin(secure ? "secure input" : "revoked", wait: 0.02)
        state = CapturePermissions(accessibilityTrusted: secure, secureInput: secure)
        runLoop(1.15)
        try check("\(secure ? "secure input" : "AX revocation") invalidates the timer and degrades before reading",
                  probe.writes == 2 && text.reads == before && probe.session.status.state == .degraded &&
                  probe.session.status.reason == (secure ? .secureInputActive : .accessibilityDenied))
        try probe.session.stop()
    }

    let interrupted = try EditProbe(fixture)
    try interrupted.begin("pause during read")
    text.onRead = { interrupted.session.pause() }
    runLoop(1.1)
    text.onRead = nil
    try check("pause inside the settled AX read discards the in-flight edit",
              interrupted.session.status.state == .paused && interrupted.writes == 2)
    try interrupted.session.stop()

    let failed = try EditProbe(fixture)
    try failed.begin("failed append")
    failed.sink.fail = true
    runLoop(1.1)
    try check("failed edit append latches sink failure without advancing event count",
              failed.session.status.reason == .sinkFailure && failed.session.status.eventCount == 2 &&
              failed.writes == 2)
    failed.sink.fail = false
    try failed.session.stop()
}

/// Spec: capture.md 记录项
@MainActor
private func editReadback(_ fixture: Fixture) throws {
    var template = Array("/tmp/test-C-edits.XXXXXX".utf8CString)
    guard mkdtemp(&template) != nil else { throw Failed(label: "create private store") }
    let root = URL(fileURLWithPath: String(cString: template), isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try SegmentStore(root: root)
    let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true)
    let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
    fixture.text.string = ""
    try session.start(pollingInterval: nil)
    try session.captureOwnAX(window: fixture.window)
    var notices = 0, samples = 0
    try session.watchOwnAXChanges(window: fixture.window, valueNoticed: { notices += 1 },
                                  valueSampled: { _ in samples += 1 })
    let value = "Final 📝\n~0 \"synthetic\""
    replace(fixture.text, with: value)
    runLoop(1.3)
    try session.stop()
    try store.close(at: Date())
    let verified = try SegmentVerifier.verify(root: root)
    let directories = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    var events = [[String: Any]]()
    for directory in directories.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
        let data = try Data(contentsOf: directory.appendingPathComponent("events.jsonl"))
        for line in data.split(separator: 0x0a) {
            guard let object = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                throw Failed(label: "invalid event object")
            }
            events.append(object)
        }
    }
    print("STORE verified=\(verified.ok) events=\(events.count) AXValueChanged=\(notices) samples=\(samples) inputUnchanged=\(fixture.text.string == value)")
    try check("SegmentVerifier and JSONL readback preserve a first multiline edit from an empty value",
              verified.ok && notices > 0 && samples == 1 && fixture.text.string == value &&
              events.compactMap { $0["kind"] as? String } ==
                  ["session.started", "local.interface_snapshot", editKind, "session.ended"] &&
              (events[2]["editor"] as? [String: String])?["value"] == value &&
              events[2]["ax"] == nil && events[2]["keyboard"] == nil)
}

/// Spec: capture.md 记录项
@MainActor
func selfBoundaryChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let second = ProbeView(frame: NSRect(x: 0, y: 145, width: 210, height: 30))
        second.string = "abc"
        fixture.window.contentView?.addSubview(second)
        let first = try EditProbe(fixture)
        defer { try? first.session.stop() }
        app.fixtureFocus = second
        // No poll, focus snapshot or run-loop turn between focus and edit.
        replace(second, with: "abd")
        runLoop(1.35)
        print("FIRST realNotices=\(first.notices) settled=\(first.samples.count) edits=\(first.edits.count)")
        try check("immediate first edit after changing focus survives without an initial value sample",
                  first.notices > 0 && first.edits.count == 1 &&
                  first.edits.first?.body["editor"]?["value"] == .string("abd"))
        replace(second, with: "abd")
        runLoop(1.15)
        try check("subsequent identical notification uses the newly established digest",
                  first.notices > 1 && first.edits.count == 1)
        try first.session.stop()
        app.fixtureFocus = fixture.text

        let raced = try EditProbe(fixture)
        app.fixtureFocus = second
        replace(second, with: "ace")
        // A concurrent polling tick can see the new focus and the post-edit
        // text before the queued AX notification is serviced.
        try raced.session.captureOwnAX(window: fixture.window)
        let observed = raced.notices
        runLoop(1.3)
        print("RACE noticesAtPoll=\(observed) realNotices=\(raced.notices) edits=\(raced.edits.count)")
        try check("a silent focus poll before notification delivery cannot swallow the first edit",
                  raced.notices > 0 && raced.edits.count == 1 &&
                  raced.edits.first?.body["editor"]?["value"] == .string("ace"))
        try raced.session.stop()
        app.fixtureFocus = fixture.text

        let chain = try EditProbe(fixture)
        try chain.begin("old editor final")
        app.fixtureFocus = second
        replace(second, with: "new editor final")
        runLoop(1.3)
        try check("new editor notification finishes the old burst before retaining the new one",
                  chain.edits.compactMap { $0.body["editor"]?["value"]?.text } ==
                    ["old editor final", "new editor final"] && chain.writes == 4)
        try chain.session.stop()
        app.fixtureFocus = fixture.text
        second.removeFromSuperview()
        try boundaryPrivacy(app, fixture)
    }
}

/// Spec: capture.md 不记什么, 排除
/// Mechanism: the counts of what was held back at a boundary.
@MainActor
private func boundaryPrivacy(_ app: FixtureApplication, _ fixture: Fixture) throws {
    let window = fixture.window, editor = fixture.text, title = window.title
    let other = Fixture(title, deferCreation: false)
    app.setAccessibilityWindows([window, other.window])
    defer {
        app.fixtureWindow = window
        app.fixtureFocus = editor
        app.setAccessibilityWindows([window])
    }
    func switchWindow(_ probe: EditProbe) throws {
        app.fixtureWindow = other.window
        app.fixtureFocus = other.text
        defer {
            app.fixtureWindow = window
            app.fixtureFocus = editor
        }
        try probe.session.captureOwnAX(window: other.window)
    }
    let marker = "old-sensitive"
    for barrier in ["private title", "excluded title", "secure sibling", "secure focus", "read-only", "detached"] {
        editor.string = "public"
        let probe = try EditProbe(fixture)
        let secure = NSSecureTextField(frame: NSRect(x: 0, y: 150, width: 200, height: 24))
        secure.stringValue = marker
        try probe.begin(marker)
        let before = editor.reads
        switch barrier {
        case "private title": window.title = "Private Browsing"
        case "excluded title": window.title = "Excluded editor"
        case "secure sibling": window.contentView?.addSubview(secure)
        case "secure focus": editor.setAccessibilitySubrole(.secureTextField)
        case "read-only": editor.isEditable = false
        default: editor.removeFromSuperview()
        }
        try switchWindow(probe)
        let blocked = barrier == "read-only" || barrier == "detached" ? 0 : 1
        let leaked = try probe.sink.contains(marker)
        try check("boundary \(barrier) reads no old value and counts \(blocked) suppression",
                  !leaked && editor.reads == before && probe.sink.suppressed.count == blocked &&
                  probe.sink.events.map(\.kind) == ["session.started", "local.interface_snapshot", "window.changed"])
        try probe.session.stop()
        window.title = title
        secure.removeFromSuperview()
        editor.setAccessibilitySubrole(nil)
        editor.isEditable = true
        if editor.superview == nil { window.contentView?.addSubview(editor) }
    }
    for secure in [false, true] {
        editor.string = "public"
        var state = CapturePermissions(accessibilityTrusted: true, secureInput: false)
        let probe = try EditProbe(fixture, permissions: { state })
        try probe.begin(marker)
        let before = editor.reads
        state = CapturePermissions(accessibilityTrusted: secure, secureInput: secure)
        try switchWindow(probe)
        try check("boundary \(secure ? "secure input" : "revocation") invalidates before reading",
                  editor.reads == before && probe.writes == 2 && probe.session.status.state == .degraded)
        try probe.session.stop()
    }
    editor.string = "public"
    let paused = try EditProbe(fixture)
    try paused.begin(marker)
    let reads = editor.reads
    editor.onRoleRead = {
        editor.onRoleRead = nil
        paused.session.pause()
    }
    try switchWindow(paused)
    editor.onRoleRead = nil
    try check("pause during boundary validation prevents old and new writes",
              paused.session.status.state == .paused && paused.writes == 2 && editor.reads == reads)
    try paused.session.stop()

    editor.string = "public"
    let repeated = try EditProbe(fixture)
    try repeated.begin("public")
    try switchWindow(repeated)
    try check("same value at a boundary emits only the real window switch",
              repeated.writes == 3 && repeated.edits.isEmpty && repeated.sink.last?.mode == "fullTree")
    try repeated.session.stop()

    let retained = try EditProbe(fixture)
    try retained.begin("retained in selection")
    editor.setSelectedRange(NSRange(location: 0, length: 8))
    runLoop(0.42)
    window.title = "Private Browsing"
    try switchWindow(retained)
    window.title = title
    try check("a private boundary suppresses the pending edit even after an earlier public selection",
              retained.sink.events.map(\.kind) == ["session.started", "local.interface_snapshot", "selection.changed",
                                                  "window.changed"] && retained.sink.suppressed.count == 1 &&
              retained.sink.events[2].body["selection"]?["target"]?["value"] == .string("retained in selection"))
    try retained.session.stop()

    let failed = try EditProbe(fixture)
    try failed.begin("boundary sink failure")
    failed.sink.fail = true
    do {
        try switchWindow(failed)
        throw Failed(label: "boundary append failure was not propagated")
    } catch Sink.Failure.simulated {}
    try check("failed boundary append prevents the next window from overtaking it",
              failed.session.status.reason == .sinkFailure && failed.writes == 2)
    failed.sink.fail = false
    try failed.session.stop()
    try check("second fixture also stayed hidden and inactive", !other.window.isVisible && !other.window.isKeyWindow)
}

/// Helper
@MainActor
func selfSentinelChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        fixture.text.isContinuousSpellCheckingEnabled = false
        fixture.text.isGrammarCheckingEnabled = false
        let other = Fixture(fixture.window.title, deferCreation: false)
        app.setAccessibilityWindows([fixture.window, other.window])
        defer {
            app.fixtureWindow = fixture.window
            app.fixtureFocus = fixture.text
            app.setAccessibilityWindows([fixture.window])
        }
        try fastSwitch(app, fixture, other, rewrite: true)
        try fastSwitch(app, fixture, other, rewrite: false)
        try interruptedSwitches(app, fixture, other)
    }
}

private let sentinel = "ONLY-AFTER-FOCUS-LEFT"

/// Spec: capture.md 记哪些窗口, 共同字段
@MainActor
private func fastSwitch(_ app: FixtureApplication, _ a: Fixture, _ b: Fixture, rewrite: Bool) throws {
    let sibling = ProbeView(frame: NSRect(x: 0, y: 145, width: 210, height: 30))
    sibling.isAutomaticSpellingCorrectionEnabled = false
    sibling.isContinuousSpellCheckingEnabled = false
    sibling.isGrammarCheckingEnabled = false
    sibling.string = "start"
    a.window.contentView?.addSubview(sibling)
    defer { sibling.removeFromSuperview() }
    a.text.string = "alpha"
    app.fixtureWindow = a.window
    app.fixtureFocus = a.text
    let probe = try EditProbe(a)
    defer { try? probe.session.stop() }
    try probe.begin("delta")
    runLoop(1.1)
    let before = probe.notices
    replace(a.text, with: "gamma")
    runLoop(0.18)
    guard probe.notices > before else { throw Failed(label: "no genuine second AXValueChanged") }
    let reads = a.text.reads
    app.fixtureWindow = b.window
    app.fixtureFocus = b.text
    if rewrite { a.text.string = sentinel }
    try probe.session.captureOwnAX(window: b.window)
    let leaked = try probe.sink.contains(sentinel)
    print("FAST rewrite=\(rewrite) oldValueReads=\(a.text.reads - reads) sentinelInOutput=\(leaked)")
    try check("switch never reads the inactive editor's value or publishes the sentinel",
              !leaked && a.text.reads == reads && !b.window.isVisible && !b.window.isKeyWindow)
    try check("verified gamma precedes B's full tree and retains A's ID",
              probe.sink.events.map(\.kind) == ["session.started", "local.interface_snapshot", editKind, editKind, "window.changed"] &&
              probe.sink.events[3].body["editor"]?["value"] == .string("gamma") &&
              probe.sink.events[3].body["window"] == probe.sink.events[1].body["window"] &&
              probe.sink.last?.mode == "fullTree" && probe.sink.last?.body["window"] != probe.sink.events[1].body["window"])
    if rewrite { a.text.string = "gamma" }
    app.fixtureWindow = a.window
    app.fixtureFocus = a.text
    try probe.watch()
    app.fixtureFocus = sibling
    replace(sibling, with: "omega")
    runLoop(1.35)
    try probe.session.stop()
    let allFields = try probe.sink.contains(sentinel)
    let versions = probe.edits.compactMap { $0.body["editor"]?["value"]?.text }
    print("FAST rewrite=\(rewrite) versions=\(versions.count)/3 suppressed=\(probe.sink.suppressed.count) sentinelInOutput=\(allFields)")
    try check("all three versions retained in order, absent sentinel across every serialized field",
              !allFields && versions == ["delta", "gamma", "omega"] && probe.sink.suppressed.isEmpty)
}

/// Spec: capture.md 记哪些窗口, 记录项
/// Mechanism: evidence that a newer notice retires.
@MainActor
private func interruptedSwitches(_ app: FixtureApplication, _ a: Fixture, _ b: Fixture) throws {
    func start() throws -> EditProbe {
        a.text.string = "public"
        app.fixtureWindow = a.window
        app.fixtureFocus = a.text
        return try EditProbe(a)
    }
    for foregroundExit in [false, true] {
        let probe = try start()
        try probe.begin("while focused")
        let reads = a.text.reads
        if foregroundExit {
            app.fixtureWindow = nil
            app.fixtureFocus = nil
            a.text.string = sentinel
            try probe.session.capture(window: a.window, isFrontmost: false)
        } else {
            app.fixtureFocus = a.button
            // Deliver another real AXValueChanged for the now unfocused editor.
            let before = probe.notices
            replace(a.text, with: sentinel)
            runLoop(0.12)
            guard probe.notices > before else { throw Failed(label: "no unfocused value notification") }
            try probe.session.captureOwnAX(window: a.window)
        }
        runLoop(1.1)
        try probe.session.stop()
        let leaked = try probe.sink.contains(sentinel)
        try check("\(foregroundExit ? "foreground exit" : "same-window focus loss") retains only focused evidence despite an inactive rewrite",
                  !leaked && a.text.reads == reads && probe.writes == 4 && probe.edits.count == 1 &&
                  probe.edits.first?.body["editor"]?["value"] == .string("while focused"))
    }

    let superseded = try start()
    try superseded.begin("superseded")
    let reads = a.text.reads
    try superseded.begin("too late to verify", wait: 0.02)
    app.fixtureWindow = b.window
    app.fixtureFocus = b.text
    a.text.string = sentinel
    try superseded.session.captureOwnAX(window: b.window)
    try superseded.session.stop()
    let leaked = try superseded.sink.contains(sentinel)
    try check("a newer notice invalidates provisional evidence even when there is no time for a new sample",
              !leaked && a.text.reads == reads &&
              superseded.sink.events.map(\.kind) == ["session.started", "local.interface_snapshot", "window.changed", "session.ended"] &&
              superseded.sink.suppressed.isEmpty)

    let interrupted = try start()
    a.text.onRead = {
        a.text.onRead = nil
        app.fixtureFocus = a.button
        a.text.string = sentinel
    }
    try interrupted.begin("focus changes inside the provisional read")
    try interrupted.session.captureOwnAX(window: a.window)
    try interrupted.session.stop()
    let inFlightLeak = try interrupted.sink.contains(sentinel)
    try check("losing focus inside AXValue rejects the in-flight sentinel",
              app.fixtureFocus === a.button && !inFlightLeak && interrupted.edits.isEmpty)

    // A silent background rewrite can outlive a brief focus excursion.
    // The settlement timer must not attribute it to the earlier notice.
    let returned = try start()
    try returned.begin("before brief focus loss")
    let previous = returned.notices
    app.fixtureFocus = a.button
    a.text.string = sentinel
    app.fixtureFocus = a.text
    runLoop(1.1)
    try returned.session.stop()
    let onReturnLeak = try returned.sink.contains(sentinel)
    print("RETURN extraNotices=\(returned.notices - previous) edits=\(returned.edits.count) sentinelInOutput=\(onReturnLeak)")
    try check("returning to the same editor cannot substitute an unnotified background value at settlement",
              returned.notices == previous && !onReturnLeak && returned.edits.isEmpty)

    // Here AXValueChanged itself reveals the loss, before the focus poll
    // and even before the first provisional sample could run.
    let early = try start()
    try early.begin("briefly focused", wait: 0.02)
    let count = early.notices
    app.fixtureFocus = a.button
    replace(a.text, with: sentinel)
    runLoop(0.02)
    guard early.notices > count else { throw Failed(label: "missing early inactive AXValueChanged") }
    app.fixtureFocus = a.text
    runLoop(1.1)
    try early.session.stop()
    let earlyLeak = try early.sink.contains(sentinel)
    print("EARLY inactiveNotices=\(early.notices - count) edits=\(early.edits.count) sentinelInOutput=\(earlyLeak)")
    try check("an inactive notification before the first sample ends the burst even on immediate return",
              !earlyLeak && early.edits.isEmpty)

    let paused = try start()
    try paused.begin("before pause")
    paused.session.pause()
    app.fixtureWindow = b.window
    app.fixtureFocus = b.text
    a.text.string = sentinel
    try paused.session.captureOwnAX(window: b.window)
    a.text.string = "public"
    app.fixtureWindow = a.window
    app.fixtureFocus = a.text
    paused.session.resume()
    try paused.watch()
    runLoop(1.1)
    try paused.session.stop()
    let pausedLeak = try paused.sink.contains(sentinel)
    try check("pause drops the candidate and resume cannot replay either version",
              !pausedLeak && paused.writes == 3 && paused.edits.isEmpty)
}
