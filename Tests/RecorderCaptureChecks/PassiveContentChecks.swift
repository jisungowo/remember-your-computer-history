import AppKit
import RecorderCapture
import RecorderStore

/// Spec: capture.md 记哪些窗口
/// Spec: concepts.md 记录
/// Mechanism: how often a changing page is written.
@MainActor
func passiveContentChecks(_ app: FixtureApplication) throws {
    // A page that keeps changing, such as a streaming reply, is written
    // every five seconds in the daily scope, and once more when it stops.
    try withHiddenWindow(app) { item in
        let page = NSTextField(labelWithString: "Stream")
        page.frame = NSRect(x: 10, y: 145, width: 320, height: 35)
        item.window.contentView?.addSubview(page)
        defer { page.removeFromSuperview() }
        app.fixtureFocus = item.button.cell
        let sink = Sink()
        let session = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: true, recordActions: false,
                                                          settlesBursts: true),
                                     sink: sink, source: .inProcess(bundleIdentifier: bundle))
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: item.window)
        let first = sink.events.count
        let begin = Date()
        while Date().timeIntervalSince(begin) < 6.5 {
            page.stringValue += " on"
            RunLoop.main.run(until: Date().addingTimeInterval(0.8))
            try session.captureOwnAX(window: item.window)
        }
        let streamed = sink.events.dropFirst(first).filter { $0.kind == "local.interface_snapshot" }.count
        RunLoop.main.run(until: Date().addingTimeInterval(5.1))
        try session.captureOwnAX(window: item.window)
        let rows = sink.events.dropFirst(first).filter { $0.kind == "local.interface_snapshot" }
        try session.stop()
        try check("daily: a page changing for 6.5 s is written twice, then its last state once",
                  streamed == 2 && rows.count == 3 && rows.last?.text?.contains(page.stringValue) == true)
    }
    try withHiddenWindow(app) { item in
        let page = NSTextField(labelWithString: "蓝色书签")
        page.frame = NSRect(x: 10, y: 145, width: 320, height: 35)
        item.window.contentView?.addSubview(page)
        app.fixtureFocus = item.button.cell
        let window = item.window
        let grant = CapturePermissions(accessibilityTrusted: true, secureInput: false)
        var permissions = grant
        func drain() { RunLoop.main.run(until: Date().addingTimeInterval(1.03)) }
        @MainActor func start(_ sink: EventSink, content: Bool = true, selected: Bool = true,
                              sites: [String: Set<String>] = [:]) throws -> CaptureSession {
            let session = CaptureSession(configuration: .init(bundleIdentifiers: selected ? [bundle] : [],
                recordContent: content, recordActions: false, excludedWindowTitlePatterns: ["Excluded"],
                websiteHostsByBundle: sites), sink: sink,
                source: .inProcess(bundleIdentifier: bundle, permissionProvider: { permissions }))
            try session.start(at: epoch, pollingInterval: nil)
            try session.captureOwnAX(window: window, at: epoch)
            return session
        }
        var scans = 0, elapsed = [Double](), cpuMS = 0.0
        let segments = try storedEvents { store in
            let session = try start(store)
            session.ownAXBatch = { names, slots in
                if names.contains(kAXHelpAttribute), slots.first as? String == kAXWindowRole { scans += 1 }
                return slots
            }
            @MainActor func poll(_ offset: Double) throws {
                let t = ProcessInfo.processInfo.systemUptime
                let cpu = clock()
                try session.captureOwnAX(window: window, at: epoch.addingTimeInterval(offset))
                cpuMS += Double(clock() - cpu) * 1000 / Double(CLOCKS_PER_SEC)
                elapsed.append(1000 * (ProcessInfo.processInfo.systemUptime - t))
            }
            page.stringValue = "橙色风车"
            drain()
            try poll(1)
            drain()
            try poll(2)
            print("POLL_DIAG second page events=\(session.status.eventCount) fullReads=\(scans)")
            try check("same-window page two persists once with no action", session.status.eventCount == 3)
            let before = scans
            for n in 0..<80 {
                page.stringValue = "Burst\(n)"
                try poll(2)
            }
            try check("tight burst is bounded", scans - before <= 1 && session.status.eventCount <= 4)
            drain()
            try poll(600)
            session.pause()
            page.stringValue = "OnlyDuringPause"
            drain()
            try poll(601)
            page.stringValue = "CurrentAfterResume"
            session.resume()
            drain()
            try poll(602)
            try check("first verified post-pause screen is kept once", session.status.eventCount == 5)
            page.stringValue = "ChangedAfterResume"
            drain()
            try poll(603)
            try session.stop(at: epoch.addingTimeInterval(604))
            return epoch.addingTimeInterval(604)
        }
        let rows = segments.flatMap(\.events)
        let frames = rows.compactMap { $0["ax"] as? [String: String] }
        let bodies = frames.compactMap { $0["text"] }
        print("POLL_DIAG burst=80 totalPolls=\(elapsed.count) extraFullReads=\(scans) frames=\(frames.count) cpuMS=\(cpuMS) totalMS=\(elapsed.reduce(0,+)) maxMS=\(elapsed.max() ?? 0)")
        try check("no fake switches or actions and no paused body",
                  segments.count == 2 && frames.first?["mode"] == "fullTree" &&
                  rows.dropFirst().dropLast().allSatisfy { $0["kind"] as? String == "local.interface_snapshot" } &&
                  bodies.filter { $0.contains("橙色风车") }.count == 1 &&
                  !bodies.contains { $0.contains("OnlyDuringPause") } &&
                  bodies.filter { $0.contains("CurrentAfterResume") }.count == 1 &&
                  bodies.last?.contains("ChangedAfterResume") == true)
        try checkReplay("page two and burst end each replay from their own segment", data: segments.map(\.events), script: #"""
        import sys,json
        sys.path.insert(0,sys.argv[1])
        from ax_decode import Replay
        for segment, phrase in zip(json.load(sys.stdin),['橙色风车','Burst79']):
            rendered=[]
            replay=Replay()
            for row in segment:
                if 'ax' in row:
                    tree=replay.feed((1,),row['ax'])
                    rendered.append('\n'.join(n.body for n in tree.values()))
            assert any(phrase in text for text in rendered)
        """#)
        for mode in ["private","excluded","secure","late","off","unselected","site","lost focus"] {
            permissions = grant
            window.title = "Synthetic notes"
            page.stringValue = "Page one"
            app.fixtureFocus = item.button.cell
            let sink = Sink()
            let session = try start(sink, content: mode != "off", selected: mode != "unselected",
                                    sites: mode == "site" ? [bundle: ["allowed.test"]] : [:])
            page.stringValue = "ForbiddenPage"
            var reached = false
            switch mode {
            case "private": window.title = "Private Browsing"
            case "excluded": window.title = "Excluded"
            case "secure": permissions = .init(accessibilityTrusted: true, secureInput: true)
            case "late", "lost focus":
                session.ownAXBatch = { keys, values in
                    if keys.contains(kAXHelpAttribute) {
                        reached = true
                        if mode == "late" { permissions = .init(accessibilityTrusted: true, secureInput: true) }
                        else { app.fixtureFocus = item.text }
                    }
                    return values
                }
            default: break
            }
            drain()
            try session.captureOwnAX(window: window, at: epoch.addingTimeInterval(1))
            try session.stop(at: epoch.addingTimeInterval(2))
            let leak = try sink.contains("ForbiddenPage")
            try check("passive scope \(mode) rejects the new body",
                      !leak && (!(mode == "late" || mode == "lost focus") || reached))
        }
    }
}

/// Spec: capture.md 记哪些窗口
@MainActor
func passiveActionsChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { item in
        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: 12, y: 148, width: 300, height: 28)
        item.window.contentView?.addSubview(label)
        app.fixtureFocus = item.button.cell
        app.fixtureHit = item.button.cell
        defer { app.fixtureHit = nil }
        func drain(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        var failures = [String]()
        for mode in ["off","on","keyboard","before","after"] {
            let sink = Sink()
            let session = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: true,
                recordActions: mode != "off", recordKeyboard: mode == "keyboard"), sink: sink,
                source: .inProcess(bundleIdentifier: bundle, permissionProvider: {
                    CapturePermissions(accessibilityTrusted: true, secureInput: CapturePermissions.current().secureInput,
                                       inputMonitoring: true)
                }))
            label.stringValue = "FirstPage"
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: item.window)
            @MainActor func click() throws {
                let tap = try session.watchOwnMouse(window: item.window)
                for type in [CGEventType.leftMouseDown, .leftMouseUp] { tap.event(type, try mouseValue(type)) }
                drain(0.08)
            }
            drain(0.85)
            if mode == "before" { try click() }
            label.stringValue = "SecondPage"
            try session.captureOwnAX(window: item.window)
            let atPoll = sink.events.filter { $0.kind == "local.interface_snapshot" && $0.text?.contains("SecondPage") == true }.count
            if mode == "after" { try click() }
            if mode == "before" || mode == "after" { drain(2.15) }
            try session.captureOwnAX(window: item.window)
            try session.stop()
            let supplements = sink.events.filter { $0.kind == "local.interface_snapshot" && $0.text?.contains("SecondPage") == true }
            let clicks = sink.events.filter { $0.kind == "mouse.click" }
            print("POLL_DIAG mode=\(mode) atPoll=\(atPoll) supplements=\(supplements.count) clicks=\(clicks.count)")
            let expected = mode == "before" ? "FirstPage" : mode == "after" ? "SecondPage" : nil
            if atPoll != 1 || supplements.count != 1 ||
                clicks.count != (expected == nil ? 0 : 1) ||
                expected.map({ clicks.first?.text?.contains($0) != true }) == true ||
                sink.events.contains(where: { $0.kind == "window.changed" }) {
                failures.append(mode)
            }
        }
        try check("same body coverage independent of action options and nearby click, failures \(failures)", failures.isEmpty)
    }
}
