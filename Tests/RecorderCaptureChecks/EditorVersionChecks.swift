import AppKit
import ApplicationServices
import Carbon.HIToolbox
import RecorderCapture
import RecorderStore

/// Actual AX values and notices from an unmodified, hidden NSTextView.
/// All ordinary-activity markers are the same opaque in-memory value.
/// No input is delivered to the text system or to any application.
/// Spec: capture.md 记录项, 共同字段, 不记什么
/// Mechanism: which of two values a change is compared with.
@MainActor
func editorVersionChecks(_ app: FixtureApplication, returnOnly: Bool = false) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { fixture in
        let window = fixture.window
        let text = NSTextView(frame: fixture.text.frame)
        text.isRichText = false
        text.setAccessibilityLabel("Test body")
        window.contentView?.addSubview(text)
        app.fixtureFocus = text
        let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true,
                                          excludedWindowTitlePatterns: ["excluded"], recordKeyboard: true)
        var access = granted, samples = 0, notices = 0
        func drain(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        @MainActor func start(_ sink: EventSink, initial: String, omitBegan: Bool = false) throws -> CaptureSession {
            text.string = initial
            text.setSelectedRange(NSRange(location: 0, length: 0))
            drain(0.09)
            let session = CaptureSession(configuration: config, sink: sink,
                source: .inProcess(bundleIdentifier: bundle, permissionProvider: { access }))
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            try session.watchOwnAXChanges(window: window, valueNoticed: { notices += 1 },
                                          evidenceSampled: { _ in samples += 1 }, registrationFailure: { name in
                let began = NSAccessibility.Notification.NSAccessibilityTextInputMarkingSessionBegan
                return omitBegan && name == began.rawValue ? .notificationUnsupported : nil
            })
            text.string = "Q17"
            text.setSelectedRange(NSRange(location: 1, length: 2))
            drain(0.15)
            if let trace = sink as? Sink {
                guard trace.last?.kind == "selection.changed",
                      trace.last?.body["selection"]?["target"]?["value"] == .string("Q17"),
                      trace.last?.body["selection"]?["selectedText"] == .string("17")
                else { throw Failed(label: "no fresh preselection before the replacement") }
            }
            return session
        }
        @MainActor func mark(_ marked: String, in session: CaptureSession) throws {
            let port = try session.ownKeyboard(), prior = samples
            port(.keyDown, try commandValue(kVK_ANSI_X))
            text.setMarkedText(marked, selectedRange: NSRange(location: marked.utf16.count, length: 0),
                               replacementRange: text.selectedRange())
            // Wait for the AX observation itself. The deadline is only
            // a failure bound and never a grouping or recording rule.
            let deadline = Date().addingTimeInterval(0.5)
            while samples == prior && Date() < deadline { drain(0.004) }
            guard samples > prior else { throw Failed(label: "no observation of the live mark") }
        }
        @MainActor func confirm(_ marked: String, in session: CaptureSession) throws {
            try mark(marked, in: session)
            try session.ownKeyboard()(.keyDown, commandValue(kVK_Return))
        }
        for (marked, commit, rewrite) in [("x", "x", "before"), ("x", "x", "after"), ("x y", "xy", "none")] {
            let sink = Sink(), session = try start(sink, initial: "")
            var actual: String?
            sink.onAppend = { if $0 == "keyboard.shortcut" { actual = text.string } }
            try confirm(marked, in: session)
            text.insertText(commit, replacementRange: text.markedRange())
            if rewrite == "before" { text.string = "Replaced" }
            if rewrite == "after" {
                let deadline = Date().addingTimeInterval(0.5)
                while actual == nil && Date() < deadline { drain(0.004) }
                text.insertText("Replaced", replacementRange: NSRange(location: 0, length: text.string.utf16.count))
            }
            drain(1.15)
            try session.stop()
            let commands = sink.events.filter { $0.kind.hasPrefix("keyboard.") }
            let edits = sink.events.filter { $0.kind.hasPrefix("local.editor_") }
            let target = commands.first?.body["keyboard"]?["target"]
            let values = edits.compactMap { $0.body["editor"]?["value"]?.text }
            let sources = edits.map { $0.body["edit"]?["source"]?.text ?? $0.kind }
            print("RETURN rewrite=\(rewrite) control=\(actual ?? "-") target=\(target?["value"]?.text ?? "-") " +
                  "editors=\(values) sources=\(sources)")
            try check("the command is precisely the approved multiline Return",
                      commands.count == 1 && commands.first?.kind == "keyboard.shortcut" &&
                      commands.first?.body["keyboard"]?["keyEquivalent"] == .string("return") &&
                      target?["role"] == .string("AXTextArea") && target?["title"] == .string("Test body"))
            try check("Return uses the control actually observed, rewrite=\(rewrite)",
                      actual == (rewrite == "before" ? "Replaced" : "Q" + commit) &&
                      target?["value"]?.text == actual)
            if rewrite != "none" {
                try check("the verified earlier mark survives separately from the rewrite, rewrite=\(rewrite)",
                          values == ["Qx", "Replaced"] && edits.first?.kind == "local.editor_edit" &&
                          edits.first?.body["edit"]?["source"] == .string("axMarkedText") &&
                          edits.first?.body["edit"]?["text"] == .string("x") &&
                          (edits.first?.time ?? .distantFuture) <= (commands.first?.time ?? .distantPast))
                try check("the whole-field rewrite remains unattributed, rewrite=\(rewrite)",
                          edits.last?.kind == "local.editor_value_changed" && edits.last?.body["edit"] == nil)
            }
        }
        for veto in ["pause", "permission", "secure input", "secure field", "private", "excluded", "focus"] {
            let sink = Sink(), session = try start(sink, initial: "")
            let sibling = NSSecureTextField(frame: .zero)
            defer {
                sibling.removeFromSuperview()
                app.fixtureFocus = text
                window.title = "Test window"
                access = granted
            }
            try confirm("pending", in: session)
            switch veto {
            case "pause": session.pause()
            case "permission": access = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: false)
            case "secure input": access = CapturePermissions(accessibilityTrusted: true, secureInput: true, inputMonitoring: true)
            case "secure field": window.contentView?.addSubview(sibling)
            case "focus": app.fixtureFocus = fixture.text
            default: window.title = veto == "private" ? "Private Browsing" : veto
            }
            text.insertText("pending", replacementRange: text.markedRange())
            // Monitoring permission alone is independent of AX consent.
            if veto != "permission" { text.string = "protected-rewrite" }
            drain(1.15)
            try session.stop()
            let leaked = try sink.contains("protected-rewrite")
            let marks = sink.events.filter { $0.body["edit"]?["source"] == .string("axMarkedText") }
            // A focus edge may finalize evidence sampled under the old
            // focus. It may not retarget Return or include the later rewrite.
            let priorOnly = veto == "focus" && marks.count == 1 &&
                marks.first?.body["editor"]?["value"] == .string("Qpending")
            try check("pending composition cannot rebind its command across \(veto)",
                      !leaked && (marks.isEmpty || priorOnly) &&
                      !sink.events.contains { $0.kind == "keyboard.shortcut" || $0.kind == "keyboard.submit" })
        }
        if returnOnly { return }

        var results = [String]()
        for (old, next) in [("", "你"), ("Qxy", "x"), ("Qxy", " ")] {
            let sink = Sink(), session = try start(sink, initial: old)
            try session.ownKeyboard()(.keyDown, commandValue(kVK_ANSI_X))
            if next == "你" {
                text.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                                   replacementRange: text.selectedRange())
            }
            text.insertText(next, replacementRange: text.hasMarkedText() ? text.markedRange() : text.selectedRange())
            drain(1.15)
            try session.stop()
            let edits = sink.events.filter { $0.kind.hasPrefix("local.editor_") }
            let change = edits.first?.body["edit"]
            let delta = change?["text"]?.text
            print("BASE old=\(old.debugDescription) observed=Q17 after=Q\(next) delta=\(delta?.debugDescription ?? "missing")")
            if edits.count == 1 && change?["source"] == .string("axValueDelta") &&
               change?["location"] == .int(1) && delta == next &&
               edits.first?.body["editor"]?["value"] == .string("Q" + next) { results.append(next) }
        }
        try check("the comparison uses the preselection without consuming independent edit evidence",
                  results == ["你", "x", " "])

        // Receiver selects the new value before the evidence timer runs.
        // A real AX read of that selection must not erase the old suffix.
        let selected = Sink(), reselected = try start(selected, initial: "Q17")
        let priorNotices = notices
        try reselected.ownKeyboard()(.keyDown, commandValue(kVK_ANSI_X))
        text.insertText("42", replacementRange: text.selectedRange())
        text.setSelectedRange(NSRange(location: 0, length: 3))
        try reselected.captureOwnAX(window: window)
        let all = selected.last?.body["selection"]
        try check("replacement is already selected before its own value notice",
                  notices == priorNotices && all?["selectedText"] == .string("Q42") &&
                  all?["target"]?["value"] == .string("Q42"))
        drain(1.15)
        try reselected.stop()
        let changed = selected.events.filter { $0.kind.hasPrefix("local.editor_") }
        print("RESELECT notices=\(notices - priorNotices) kinds=\(changed.map(\.kind))")
        try check("a post-replacement selection cannot be the baseline of the same replacement",
                  notices > priorNotices && changed.count == 1 && changed.first?.kind == "local.editor_edit" &&
                  changed.first?.body["edit"]?["source"] == .string("axValueDelta") &&
                  changed.first?.body["edit"]?["text"] == .string("42") &&
                  changed.first?.body["editor"]?["value"] == .string("Q42"))

        let moved = Sink(), movedSession = try start(moved, initial: "Q17")
        text.setSelectedRange(NSRange(location: 0, length: 0))
        drain(0.15)
        try movedSession.ownKeyboard()(.keyDown, commandValue(kVK_ANSI_X))
        text.insertText("x", replacementRange: text.selectedRange())
        drain(1.15)
        try movedSession.stop()
        let change = moved.events.first { $0.kind == "local.editor_edit" }
        try check("a cleared selection does not constrain a subsequent edit at the new caret",
                  change?.body["edit"]?["location"] == .int(0) &&
                  change?.body["edit"]?["text"] == .string("x") &&
                  change?.body["editor"]?["value"] == .string("xQ17"))

        // Distinguish a publicly observable interim composition from the
        // collapsed single-turn replacement above. Never derive a key or
        // infer how the host ended its marked text.
        typealias Row = [String: Any]
        var beforeCommit = Date.distantPast
        let records = try storedEvents { store in
            let session = try start(store, initial: "")
            try mark("n", in: session)
            let previous = notices, initial = samples
            text.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                               replacementRange: text.markedRange())
            let deadline = Date().addingTimeInterval(0.5)
            while (notices == previous || samples == initial) && Date() < deadline { drain(0.004) }
            try check("the host delivered its second value while ni was visibly marked",
                      previous < notices && samples > initial && text.string == "Qni" &&
                      text.markedRange() == NSRange(location: 1, length: 2))
            beforeCommit = Date()
            text.insertText("你", replacementRange: text.markedRange())
            drain(1.15)
            try session.stop()
            return Date()
        }.flatMap(\.events)
        let phases = records.filter { ($0["kind"] as? String)?.hasPrefix("local.editor_") == true }
        let values = phases.compactMap { ($0["editor"] as? Row)?["value"] as? String }
        let edit = phases.first?["edit"] as? Row
        let stamp = ISO8601DateFormatter().date(from: phases.first?["timestamp"] as? String ?? "")
        print("PREEDIT verified phases=\(values)")
        try check("strict readback has one verified composition and one terminal value without a per-change stream",
                  values == ["Qni", "Q你"] && phases.count == 2 && edit?["source"] as? String == "axMarkedText" &&
                  edit?["text"] as? String == "ni" && (stamp ?? .distantFuture) <= beforeCommit)
        try check("local observations keep their minimal editor fields and never carry commands or trees",
                  phases.allSatisfy { row in
                      guard let fields = row["editor"] as? Row else { return false }
                      return Set(fields.keys).isSubset(of: ["role", "subrole", "identifier", "value"]) &&
                          row["keyboard"] == nil && row["ax"] == nil
                  })

        // An application can expose the active marked range through AX
        // without delivering a separate marking-session notification.
        let rapid = Sink(), burst = try start(rapid, initial: "", omitBegan: true)
        let prior = notices
        try burst.ownKeyboard()(.keyDown, commandValue(kVK_ANSI_X))
        text.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: text.selectedRange())
        let end = Date().addingTimeInterval(0.5)
        while notices == prior && Date() < end { drain(0.004) }
        try check("a real value notice arrives before the host replaces its mark",
                  notices > prior && text.string == "Qni" && text.hasMarkedText())
        drain(0.004)
        text.insertText("你", replacementRange: text.markedRange())
        drain(1.15)
        try burst.stop()
        let burstEdits = rapid.events.filter { $0.kind.hasPrefix("local.editor_") }
        let burstValues = burstEdits.compactMap { $0.body["editor"]?["value"]?.text }
        print("NO-BEGIN verified phases=\(burstValues)")
        try check("visible composition survives a missing marking-session notification",
                  burstValues == ["Qni", "Q你"] &&
                  burstEdits.first?.body["edit"]?["source"] == .string("axMarkedText"))

        let repeated = Sink(), repeatSession = try start(repeated, initial: "")
        try mark("ni", in: repeatSession)
        let before = samples
        text.insertText("你", replacementRange: text.markedRange())
        let limit = Date().addingTimeInterval(0.5)
        while samples == before && Date() < limit { drain(0.004) }
        let received = notices
        text.insertText("你", replacementRange: NSRange(location: 1, length: 1))
        drain(1.15)
        try repeatSession.stop()
        try check("the host repeats a value notice after the first terminal observation",
                  samples > before && notices > received && text.string == "Q你")
        let duplicate = repeated.events.filter { $0.kind.hasPrefix("local.editor_") }
            .compactMap { $0.body["editor"]?["value"]?.text }
        print("REPEATED verified phases=\(duplicate)")
        try check("repeated terminal values neither erase the preceding composition nor duplicate the terminal",
                  duplicate == ["Qni", "Q你"])

        // The same NSTextInputClient methods are callable by the program
        // itself. A real mark is evidence of an editor state, not its actor.
        let scripted = Sink(), silent = try start(scripted, initial: "")
        text.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0),
                           replacementRange: text.selectedRange())
        drain(0.15)
        text.insertText("你", replacementRange: text.markedRange())
        drain(1.15)
        try silent.stop()
        let observed = scripted.events.filter { $0.kind.hasPrefix("local.editor_") }
        try check("a programmatic marked range has no keyboard provenance even when it matches the visible input",
                  observed.map(\.kind) == ["local.editor_edit", "local.editor_value_changed"] &&
                  observed.first?.body["edit"]?["source"] == .string("axMarkedText") &&
                  observed.first?.body["edit"]?["keyActivity"] == .bool(false) &&
                  observed.first?.body["editor"]?["value"] == .string("Qni") &&
                  observed.last?.body["editor"]?["value"] == .string("Q你") &&
                  !scripted.events.contains { $0.kind.hasPrefix("keyboard.") })
    }
}
