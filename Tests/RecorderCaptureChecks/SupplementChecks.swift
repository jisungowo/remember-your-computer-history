import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

// Multiple independent sessions use one hidden fixture. Faults are confined
// to each session's own AX responses. The production timer and both reviews
// run normally. No focus changes outside the fixture or system input.
@MainActor
private final class LoadTrial {
    let name: String
    let wave: Int
    let sink = Sink()
    var session: CaptureSession!
    var phase = 0
    var readBody = false
    var reviewing = false
    var bridgeReads = 0
    var fired = false
    var active: Bool { phase >= wave }

    init(_ name: String, wave: Int, renderer: Set<AXUIElement>) {
        self.name = name
        self.wave = wave
        let sites: Set<String>? = renderer.isEmpty ? nil : ["books.invalid"]
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                          excludedWindowTitlePatterns: ["^Blocked"], allowedWebsiteHosts: sites)
        session = CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: bundle) {
            [unowned self] in
            let veto = active && (name == "secure" || name == "secureDuring" && readBody)
            return CapturePermissions(accessibilityTrusted: !(active && name == "revoked"), secureInput: veto)
        })
        session.ownRenderer = { [unowned self] node in
            guard renderer.contains(node) else { return nil }
            bridgeReads += 1
            return (pid_t.max, !(active && name == "detached" && readBody))
        }
        session.ownAXBatch = { [unowned self] keys, values in
            var fields = values
            func put(_ key: String, _ object: AnyObject) {
                if let i = keys.firstIndex(of: key) { fields[i] = object }
            }
            if active && keys.contains(kAXHelpAttribute) { readBody = true }
            if active && readBody && keys.contains(kAXFocusedWindowAttribute) { reviewing = true }
            if active && readBody && name == "pauseDuring" && !fired {
                fired = true
                session.pause()
                session.resume()
            }
            if name == "document" || name == "documentLate" || name == "secondaryDocument" {
                if keys == [kAXURLAttribute, kAXDocumentAttribute] {
                    let changed = active && (name != "documentLate" || reviewing)
                    put(kAXURLAttribute, URL(string: changed ? "file:///new" : "file:///prior")! as NSURL)
                    if name == "secondaryDocument" {
                        put(kAXDocumentAttribute, fields[0])
                        put(kAXURLAttribute, URL(string: "file:///constant")! as NSURL)
                    }
                }
            }
            if active {
                switch name {
                case "focus": put(kAXFocusedUIElementAttribute, NSNull())
                case "focusDuring" where readBody: put(kAXFocusedUIElementAttribute, NSNull())
                case "window": put(kAXFocusedWindowAttribute, NSNull())
                case "private": put(kAXTitleAttribute, "Private Browsing" as NSString)
                case "excluded": put(kAXTitleAttribute, "Blocked title" as NSString)
                case "query": put(kAXURLAttribute, URL(string: "https://books.invalid/desk?id=other#west")! as NSURL)
                case "fragment": put(kAXURLAttribute, URL(string: "https://books.invalid/desk?id=river#east")! as NSURL)
                case "site": put(kAXURLAttribute, URL(string: "https://blocked.invalid/")! as NSURL)
                case "siteLate" where reviewing: put(kAXURLAttribute, URL(string: "https://blocked.invalid/")! as NSURL)
                case "privateLate" where reviewing:
                    if keys.contains(kAXURLAttribute) { put(kAXDescriptionAttribute, "Private Browsing" as NSString) }
                case "secureSibling" where readBody:
                    if keys.contains(kAXChildrenAttribute), values.first as? String == kAXTextAreaRole {
                        put(kAXSubroleAttribute, kAXSecureTextFieldSubrole as NSString)
                    }
                default: break
                }
            }
            return fields
        }
    }

    func advance(_ wave: Int) throws {
        phase = wave
        guard active else { return }
        switch name {
        case "pause": session.pause(); session.resume()
        case "stop": try session.stop()
        case "restart": try session.stop(); try session.start(pollingInterval: nil)
        default: break
        }
    }
}

/// Helper
@MainActor
private func startLoad(_ session: CaptureSession, _ window: NSWindow) throws {
    try session.start(pollingInterval: nil)
    try session.captureOwnAX(window: window)
    let mouse = try session.watchOwnMouse(window: window)
    for type in [CGEventType.leftMouseDown, .leftMouseUp] { mouse.event(type, try mouseValue(type)) }
}

/// Spec: capture.md 记哪些窗口, 排除
@MainActor
func supplementScopeChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    var failures = [String]()
    func result(_ name: String, _ ok: Bool, _ details: String) {
        print("SCOPE \(name) \(details) \(ok ? "PASS" : "FAIL")")
        if !ok { failures.append(name) }
    }
    try withHiddenWindow(app) { item in
        let w = item.window
        app.fixtureFocus = item.button.cell
        app.fixtureHit = item.button.cell
        defer { app.fixtureHit = nil }
        func drain(_ n: Double) { RunLoop.main.run(until: Date().addingTimeInterval(n)) }
        for web in [false, true] {
            let page = web ? Page(w) : nil
            defer { page?.host.removeFromSuperview() }
            let renderer = try page?.renderer() ?? []
            let path = web ? "renderer" : "native"
            let conditions = ["allowed", "focus", "focusDuring", "window", "pause", "pauseDuring",
                              "private", "excluded", "secure", "secureDuring", "revoked", "secureSibling",
                              "stop", "restart"] + (web ? ["query", "fragment", "site", "siteLate", "privateLate", "detached"]
                                                       : ["document", "documentLate", "secondaryDocument"])
            let cases = [1,2].flatMap { wave in conditions.map { LoadTrial($0, wave: wave, renderer: renderer) } }
            item.text.string = "BeforeClick"
            for trial in cases {
                try startLoad(trial.session, w)
            }
            drain(0.25)
            guard cases.allSatisfy({ $0.sink.last?.kind == "mouse.click" &&
                $0.sink.last?.text?.contains("BeforeClick") == true && (!web || $0.bridgeReads > 0) })
            else { throw Failed(label: "all \(path) production click observations must exist before gating") }
            for wave in 1...2 {
                item.text.string = "LoadBatch\(wave)"
                page?.lines[4].setAccessibilityValue("WebBatch\(wave)")
                for trial in cases { try trial.advance(wave) }
                drain(2.15)
            }
            for t in cases {
                try t.session.stop()
                let events = t.sink.events
                let after = events.dropFirst(3).filter { $0.kind == "local.interface_snapshot" }
                let allowed = t.name == "allowed" ? 2 : t.wave - 1
                let marker = try t.sink.contains("LoadBatch\(t.wave)")
                let noLeak = t.name == "allowed" || !marker
                let exercise = (!["siteLate","privateLate","documentLate"].contains(t.name) || t.reviewing) &&
                    (!["pauseDuring","secureDuring","secureSibling","detached"].contains(t.name) || t.readBody)
                let exact = after.enumerated().allSatisfy { i, row in
                    row.mode != nil && row.text?.contains("LoadBatch\(i+1)") == true &&
                        (!web || row.text?.contains("WebBatch\(i+1)") == true) &&
                        row.body["window"] == events[2].body["window"] && row.body["app"] == events[2].body["app"]
                }
                result("\(path).\(t.name).\(t.wave)", noLeak && exact && exercise && after.count == allowed,
                       "expected=\(allowed) observed=\(after.count) marker=\(marker) reached=\(exercise)")
            }
        }
        for mode in ["inactive", "lostWindow", "newDocument"] {
            let page = Page(w)
            let renderer = try page.renderer()
            let t = LoadTrial("allowed", wave: 1, renderer: renderer)
            try startLoad(t.session, w)
            drain(0.12)
            try check("\(mode) began with a verified renderer click", t.sink.last?.kind == "mouse.click" && t.bridgeReads > 0)
            item.text.string = "NeverAttach"
            var replacement: Page?
            if mode == "inactive" { try t.session.capture(window: w, isFrontmost: false) }
            if mode == "lostWindow" { app.fixtureWindow = nil }
            if mode == "newDocument" {
                page.host.removeFromSuperview()
                replacement = Page(w)
                replacement?.lines.first?.setAccessibilityValue("ReplacementBody")
            }
            drain(2.25)
            app.fixtureWindow = w
            try t.session.stop()
            let leaked = try t.sink.contains("NeverAttach")
            result("renderer.\(mode)", t.sink.events.count == 4 && !leaked,
                   "events=\(t.sink.events.count)")
            replacement?.host.removeFromSuperview()
            page.host.removeFromSuperview()
            item.text.string = "Reset"
        }
    }
    try check("supplements do not escape their verified scope: \(failures)", failures.isEmpty)
}

/// Mechanism: Help that repeats the description.
@MainActor
func equalHelpChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let button = item.button
        button.setAccessibilityIdentifier("same.note")
        let description = "Caf\u{e9}"
        button.setAccessibilityLabel(description)
        app.fixtureFocus = button.cell
        var failures = [String]()
        for ax in [false, true] {
            let rows = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
                let s = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
                try s.start(at: epoch, pollingInterval: nil)
                for help in ["First hint", description, nil, "Cafe\u{301}", "Final hint", "Final hint"] {
                    button.setAccessibilityHelp(help)
                    if ax { try s.captureOwnAX(window: item.window, action: .click(), at: epoch) }
                    else { try s.capture(window: item.window, target: button, action: .click(), at: epoch) }
                }
                try s.stop(at: epoch)
                return epoch
            }.flatMap(\.events).filter { $0["kind"] as? String == "mouse.click" }
            let text = rows.compactMap { ($0["ax"] as? [String:String])?["text"] }
            let shape = text.map { $0 == "no_change" ? "same" : $0.contains("Help: ") ? "help" : "description" }
            print("HELP-EQUAL ax=\(ax) frames=\(shape)")
            if shape != ["help","description","same","help","help","same"] {
                failures.append(ax ? "system" : "local")
                continue
            }
            try checkReplay("equal Help removal is no_change and byte-distinct Help survives", data: rows, script: #"""
            import json,sys
            sys.path.insert(0,sys.argv[1])
            from ax_decode import Replay
            replay=Replay()
            for i,row in enumerate(json.load(sys.stdin)):
                frame=replay.feed((row['app']['processIdentifier'],row['window']['windowID']),row['ax'])
                hit,=[v.body for v in frame.values() if 'same.note' in v.body]
                assert hit.count('Caf\u00e9')==1
                help=['First hint',None,None,'Cafe\u0301','Final hint','Final hint'][i]
                assert ('Help: ' in hit)==(help is not None)
                if help: assert 'Help: '+help in hit
                target=row['mouse']['target']
                assert target['description']=='Caf\u00e9' and 'help' not in target
            """#)
        }
        try check("only exact description duplicates are suppressed on both paths, failures=\(failures)", failures.isEmpty)
    }
}

/// Move only the store's clock to the next bucket between the real
/// release and the first timer. The subsequent action is sampled at the
/// new time by CaptureSession itself. No system clock changes.
private final class RotatingSink: EventSink {
    let store: SegmentStore
    var rotated: Date?
    init(_ store: SegmentStore) { self.store = store }
    func append(kind: String, at time: Date, body: [String: JSONValue]) throws -> Int64 {
        let stamp = rotated.map { max(time, $0) } ?? time
        return try store.append(kind: kind, at: stamp, body: body)
    }
    func recordSuppressed(at time: Date) throws {
        try store.recordSuppressed(at: rotated.map { max(time, $0) } ?? time)
    }
}

/// Mechanism: a second look that falls into another file.
@MainActor
func supplementRotationChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let w = item.window, page = Page(item.window), ids = try page.renderer()
        app.fixtureFocus = item.button.cell
        app.fixtureHit = item.button.cell
        defer { app.fixtureHit = nil }
        let segments = try storedEvents { store in
            let sink = RotatingSink(store)
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                              allowedWebsiteHosts: ["books.invalid"])
            let session = CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: bundle) {
                CapturePermissions(accessibilityTrusted: true, secureInput: false)
            })
            session.ownRenderer = { ids.contains($0) ? (pid_t.max, true) : nil }
            try startLoad(session, w)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            try check("initial state and click have been stored", session.status.eventCount == 3)
            let next = Date(timeIntervalSince1970: Double(try SegmentStore.segmentTime(for: Date()).start + 600))
            sink.rotated = next
            session.clock = { max(Date(), next) }
            page.lines[0].setAccessibilityValue("NewBucket")
            page.lines[0].setAccessibilityHelp("NewHint")
            RunLoop.main.run(until: Date().addingTimeInterval(2.2))
            try session.captureOwnAX(window: w, action: .click(), at: next.addingTimeInterval(5))
            try session.stop(at: next.addingTimeInterval(6))
            return next.addingTimeInterval(6)
        }
        try check("strict readback keeps the supplement in a different segment", segments.count == 2)
        try checkReplay("rotation preserves independently replayable supplement and next action with actual Help",
                        data: segments.map(\.events), script: #"""
        import json,sys
        sys.path.insert(0,sys.argv[1])
        from ax_decode import Replay
        early, late=json.load(sys.stdin)
        assert [r['kind'] for r in early]==['session.started','local.interface_snapshot','mouse.click']
        assert [r['kind'] for r in late]==['local.interface_snapshot','mouse.click','session.ended']
        assert 'NewBucket' not in json.dumps(early)
        for row in late[:2]:
            assert row['window']==early[2]['window'] and row['app']==early[2]['app']
            assert row['ax']['mode']=='fullTree'
            frame=Replay().feed((row['app']['processIdentifier'],row['window']['windowID']),row['ax'])
            assert sum('NewBucket' in v.body and 'NewHint' in v.body for v in frame.values())==1
        """#)
    }
}
