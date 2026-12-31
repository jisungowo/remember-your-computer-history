import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

/// Spec: capture.md 窗口里记多少, 记录项
/// Spec: privacy.md 产品选择
@MainActor
func webTextChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, page = Page(window)
        let turns = (0..<28).map { "Turn-\($0)-" + String(repeating: "sample ", count: 30) }
        let hints = (0..<11).map { "Help-\($0)-" }
        let lead = turns.prefix(14).joined(), tail = turns.suffix(14).joined() + "Last🐾"
        let path = "https://library.invalid/view?page=2"
        let secret = "ExcludedSentinel"
        let unsafe = path + "&token=" + secret
        let examples = [
            ("plain", path), ("wrapped", "(" + path + ")"), ("markdown", "[chapter](" + path + ")"),
            ("wide", "（" + path + "）"), ("sentence", "〈" + path + "〉，下文。"),
            ("decorated", "📚" + path + "📎"),
            ("adjacent", path + ", see <" + path + ">"), ("protected", "visit [" + unsafe + "] or " + path),
            ("credentials", "first https://user:" + secret + "@a.invalid/then " + unsafe + " nearby"),
            ("route", path + "#/chapter?password=" + secret),
            ("query", path + "&api_key=" + secret)
        ]
        for (name, middle) in examples {
            let text = lead + middle + " " + tail
            let ordinary = !middle.contains(secret)
            page.lines[0].setAccessibilityValue(text)
            for (i, hint) in hints.enumerated() {
                page.lines[i].setAccessibilityHelp(hint + (i == 5 ? " " + middle + " HintTail" : ""))
            }
            page.button.setAccessibilityTitle("StartTitle " + middle + " EndTitle")
            page.button.setAccessibilityLabel("StartLabel " + middle + " EndLabel")
            fixture.text.string = text
            fixture.text.setSelectedRange(NSRange(location: 0, length: 0))
            let rows = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
                let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle) {
                    CapturePermissions(accessibilityTrusted: true, secureInput: false)
                })
                try session.start(at: epoch, pollingInterval: nil)
                app.fixtureFocus = page.button
                try session.captureOwnAX(window: window, action: .click(), at: epoch)
                app.fixtureFocus = fixture.text
                for portion in ["Last🐾", ordinary ? middle : secret] {
                    fixture.text.setSelectedRange((text as NSString).range(of: portion))
                    try session.captureOwnAX(window: window, at: epoch)
                }
                try session.stop(at: epoch)
                return epoch
            }.flatMap(\.events)
            let selections = rows.compactMap { $0["selection"] as? [String: Any] }
            let click = rows.first { $0["kind"] as? String == "mouse.click" } as NSDictionary?
            let target = click?.value(forKeyPath: "mouse.target") as? [String: String]
            let full = (rows[1]["ax"] as? [String: String])?["text"] ?? ""
            let all = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
            let line = full.components(separatedBy: "\n").first { $0.contains(hints[0]) } ?? ""
            let parts = turns.filter { line.contains($0) }.count
            let help = hints.filter { full.contains($0) }.count
            print("PROSE \(name) body=\(parts)/\(turns.count) help=\(help)/\(hints.count) verbatim=\(line.contains(text)) leak=\(all.contains(secret))")
            try check("\(name) preserves the article and each hint including both sides of the address",
                      parts == turns.count && help == hints.count && line.contains(lead) && line.contains(tail) &&
                      full.contains("HintTail") && (!ordinary || (line.contains(text) && full.contains(middle + " HintTail"))) &&
                      !all.contains(secret))
            let title = target?["title"] ?? "", label = target?["description"] ?? ""
            try check("\(name) preserves the target's title, description and unrelated selected text",
                      title.hasPrefix("StartTitle ") && title.hasSuffix(" EndTitle") &&
                      label.hasPrefix("StartLabel ") && label.hasSuffix(" EndLabel") &&
                      (!ordinary || (title.contains(middle) && label.contains(middle))) &&
                      selections.count == 2 && selections[0]["selectedText"] as? String == "Last🐾" &&
                      (selections[1]["selectedText"] as? String) == (ordinary ? middle : "[REDACTED_SECRET]"))
            let value = (selections[0]["target"] as? [String: String])?["value"] ?? ""
            let position = (selections[0]["selectedRange"] as? [String: Int])?["location"]
            try check("\(name) the actual UTF-16 selection offsets still identify the same text",
                      (!ordinary || (value as NSString).range(of: "Last🐾").location == position) &&
                      (!ordinary || value == text))
        }

        // This native editor is beside the page. A change to the way
        // embedded addresses are handled must not consume a whole version.
        let values = [lead, lead + path, lead + path, lead + "(" + path + ")", lead, tail]
        let offsets = [598.0, 598.2, 598.5, 598.75, 599.5, 600.0]
        let segments = try storedEvents { store in
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
            let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle) {
                CapturePermissions(accessibilityTrusted: true, secureInput: false)
            })
            try session.start(at: epoch, pollingInterval: nil)
            for (value, offset) in zip(values, offsets) {
                fixture.text.string = value
                try session.captureOwnAX(window: window, action: .submit, at: epoch.addingTimeInterval(offset))
                fixture.text.string = "Afterward"
            }
            try session.stop(at: epoch.addingTimeInterval(601))
            return epoch.addingTimeInterval(601)
        }
        let group = segments.map { $0.events.filter { $0["kind"] as? String == "keyboard.submit" } }
        let actual = group.flatMap { $0 }.compactMap { ($0 as NSDictionary).value(forKeyPath: "keyboard.target.value") as? String }
        try check("a web sibling leaves repeated native targets intact over a UTC split",
                  group.map(\.count) == [5, 1] && actual.map { Array($0.utf8) } == values.map { Array($0.utf8) })

        let sink = Sink(), local = local(sink)
        try local.start(at: epoch, pollingInterval: nil)
        for (target, text) in [("cleared", unsafe), ("public", path), (unsafe, "unrelated")] {
            fixture.text.string = target
            try local.capture(window: window, target: fixture.text, action: .textInput(text), at: epoch)
        }
        try local.stop(at: epoch)
        let leaked = try sink.contains(secret)
        let fragments = sink.events.compactMap { $0.body["keyboard"]?["text"]?.text }
        try check("a host fragment keeps its text with the credential masked",
                  !leaked && fragments == [path + "&token=[REDACTED_SECRET]", path, "unrelated"] && sink.suppressed.isEmpty)
    }
}

/// Every value is obtained before the focus change. Only the previous
/// evidence can be written at that edge, even with a sibling web document.
/// Spec: capture.md 记录项
@MainActor
func webBoundaryChecks(_ app: FixtureApplication) throws {
    for scenario in ["exit", "sibling", "idle", "secure", "private", "replaced", "bridge", "mirror", "unverified"] {
        try withHiddenWindow(app) { fixture in
            let window = fixture.window, page = Page(window)
            if scenario == "mirror" {
                window.title = "Introduction to private equity"
                page.area.setAccessibilityLabel(window.title)
            }
            let renderer = try page.renderer()
            fixture.text.isContinuousSpellCheckingEnabled = false
            fixture.text.isGrammarCheckingEnabled = false
            fixture.text.string = "InitialEdit"
            var measured = 0, prepared = 0, reads = 0, notices = 0, lateFields = 0
            let changed = "ObservedEdit", forbidden = "UnfocusedEdit"
            let rows = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true,
                                                  allowedWebsiteHosts: ["books.invalid"])
                let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle) {
                    CapturePermissions(accessibilityTrusted: true, secureInput: false)
                })
                if scenario == "bridge" {
                    session.ownRenderer = { renderer.contains($0) ? (pid_t.max, true) : nil }
                }
                var leaving = false
                session.ownAXBatch = { names, values in
                    if leaving && names.contains(where: {
                        [kAXValueAttribute, kAXSelectedTextAttribute, kAXURLAttribute, kAXDescriptionAttribute,
                         kAXHelpAttribute].contains($0)
                    }) { lateFields += 1 }
                    return values
                }
                try session.start(pollingInterval: nil)
                try session.captureOwnAX(window: window)
                try session.watchOwnAXChanges(window: window, valueNoticed: { notices += 1 },
                                              valueSampled: { _ in measured += 1 }, evidenceSampled: { _ in prepared += 1 })
                fixture.text.insertText(changed, replacementRange: NSRange(location: 0, length: fixture.text.string.utf16.count))
                RunLoop.main.run(until: Date().addingTimeInterval(0.2))
                let prior = fixture.text.reads
                if scenario == "sibling" {
                    app.fixtureFocus = fixture.button.cell
                    fixture.text.string = forbidden
                    try session.captureOwnAX(window: window)
                } else if scenario == "idle" {
                    RunLoop.main.run(until: Date().addingTimeInterval(1.18))
                } else {
                    if scenario == "private" { window.title = "Private Browsing" }
                    if scenario == "unverified" { window.title = "Introduction to private equity" }
                    if scenario == "secure" { page.first.setAccessibilitySubrole(.secureTextField) }
                    if scenario == "replaced" { page.host.removeFromSuperview(); _ = Page(window) }
                    app.fixtureWindow = nil
                    app.fixtureFocus = nil
                    fixture.text.string = forbidden
                    leaving = true
                    try session.capture(window: window, isFrontmost: false)
                }
                reads = fixture.text.reads - prior
                try session.stop()
                return Date()
            }.flatMap(\.events)
            let all = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
            let edits = rows.filter { $0["kind"] as? String == "local.editor_value_changed" }
            let allowed = ["exit", "sibling", "idle", "bridge", "mirror"].contains(scenario)
            print("WEB-EDGE \(scenario) notices=\(notices) prepared=\(prepared) settled=\(measured) extraReads=\(reads) edits=\(edits.count)")
            try check("web \(scenario) never reads the editor after leaving or publishes a late rewrite",
                      all.contains("InitialEdit") && notices > 0 && prepared == 1 &&
                      lateFields == 0 && (scenario == "idle" || reads == 0) && !all.contains(forbidden))
            try check("web \(scenario) publishes only verified in-focus evidence",
                      edits.count == (allowed ? 1 : 0) && all.contains(changed) == allowed)
        }
    }
}
