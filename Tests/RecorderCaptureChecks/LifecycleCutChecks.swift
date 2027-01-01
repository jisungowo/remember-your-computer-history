import AppKit
import Carbon.HIToolbox
import RecorderCapture
import RecorderStore

private typealias Record = [String: Any]

// The cut runs on the main thread. For a sink cut a write may already
// have committed. No subsequent write from that operation is legitimate.
private final class CutStore: EventSink {
    let store: SegmentStore
    var callback: ((String) -> Void)?
    init(_ store: SegmentStore) { self.store = store }
    func append(kind: String, at time: Date, body: [String: JSONValue]) throws -> Int64 {
        callback?("enter-" + kind)
        let id = try store.append(kind: kind, at: time, body: body)
        callback?("exit-" + kind)
        return id
    }
    func recordSuppressed(at time: Date) throws {
        callback?("enter-suppressed")
        try store.recordSuppressed(at: time)
        callback?("exit-suppressed")
    }
}

/// Spec: product.md 承诺和目标
@MainActor
func lifecycleCuts(_ app: FixtureApplication, path: String) throws {
    if path == "flight" { return try inFlightChecks(app) }
    let paths = ["passive", "click", "chord", "action", "command", "editor", "handoff", "sink", "observer", "provider"]
    guard paths.contains(path) else { throw Failed(label: "unknown cut path") }
    try withHiddenWindow(app) { item in
        let window = item.window
        let page = NSTextField(labelWithString: "")
        page.frame = NSRect(x: 5, y: 152, width: 340, height: 30)
        window.contentView?.addSubview(page)
        let grant = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
        let rect = CGRect(x: 8, y: 12, width: 400, height: 210)
        let entry: NSDictionary = [kCGWindowOwnerPID as String: getpid(), kCGWindowNumber as String: 70,
                                   kCGWindowBounds as String: rect.dictionaryRepresentation]
        let point = CGPoint(x: rect.midX, y: rect.minY + 6)
        func drain(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        var failures = [String](), archives = [[[Record]]]()
        var control = [String]()
        let reviews = ["InFlightOnly", "LaterReviewOnly", "FinalReviewOnly"]
        var boundaries = [Int]()
        @MainActor func run(_ mode: String, _ index: Int, followup: Bool = false) throws {
            item.text.string = "InitialEditor"
            item.text.setSelectedRange(NSRange(location: 0, length: 0))
            page.stringValue = "InitialPage"
            app.fixtureWindow = window
            app.fixtureFocus = path == "editor" ? item.text : item.button.cell
            app.fixtureHit = item.button.cell
            app.fixtureAXActive = false
            var names = [String](), cut = false, armed = false, error = false
            var extraReads = 0, later = false, validState = true
            var postControl = false, requests = 0, received = 0
            let marker = "GeneratedOnlyAfterControl"
            let old = reviews[0]
            var committed = 0
            let fresh = "FreshAfterBoundary"
            let rows = try storedEvents { store in
                let sink = CutStore(store)
                var hook: ((String) -> Void)?
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true,
                                                   recordActions: true, recordKeyboard: true)
                let session = CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: bundle) {
                    if path == "provider" { hook?("permission") }
                    return grant
                })
                defer { hook = nil; sink.callback = nil; session.ownAXBatch = nil }
                hook = { label in
                    guard armed, !cut else { return }
                    names.append(label)
                    guard index == names.count else { return }
                    cut = true
                    if followup && (committed != 2 || !label.contains("AXHelp")) { error = true }
                    do {
                        if mode == "normal" {
                            // Positive control changes the field at the same batch.
                        } else if mode == "pause" || mode == "resume" {
                            session.pause()
                            if mode == "resume" { session.resume() }
                        } else {
                            try session.stop()
                            if mode == "restart" { try session.start(pollingInterval: nil) }
                        }
                    } catch _ { error = true }
                    postControl = true
                    if path == "editor" { item.text.string = marker }
                    else { page.stringValue = marker }
                }
                session.ownAXBatch = { keys, values in
                    if postControl {
                        requests += 1
                        if values.contains(where: { ($0 as? String) == marker }) { received += 1 }
                    }
                    if later { extraReads += 1 }
                    if !["provider","sink","observer"].contains(path) {
                        hook?("AX-" + keys.joined(separator: "/"))
                    }
                    return values
                }
                if path == "sink" { sink.callback = { hook?($0) } }
                if path == "handoff" { session.ownWindowGeometry = ({ rect }, { [entry] }) }
                try session.start(pollingInterval: nil)
                if path != "sink" {
                    try session.captureOwnAX(window: window)
                }
                if path == "click" {
                    // The early snapshot and each review are independent
                    // writes. Change the page only after the previous write.
                    sink.callback = { label in
                        guard armed, !cut, label == "exit-local.interface_snapshot" else { return }
                        if mode == "control" { boundaries.append(names.count) }
                        committed += 1
                        if committed < reviews.count { page.stringValue = reviews[committed] }
                    }
                }
                switch path {
                case "passive":
                    page.stringValue = old
                    drain(0.79)
                    armed = true
                    try session.captureOwnAX(window: window)
                case "action", "sink", "provider":
                    page.stringValue = old
                    armed = true
                    try session.captureOwnAX(window: window, action: .click())
                case "observer":
                    armed = true
                    try session.watchOwnAXChanges(window: window, registration: { name, _ in hook?(name) })
                case "click", "chord", "command":
                    if path == "click" {
                        let mouse = try session.watchOwnMouse(window: window)
                        for type in [CGEventType.leftMouseDown,.leftMouseUp] { mouse.event(type, try mouseValue(type)) }
                    } else {
                        if path == "command" { page.stringValue = old; armed = true }
                        try session.ownKeyboard()(.keyDown, commandValue(kVK_ANSI_K, [.maskCommand, .maskShift]))
                    }
                    drain(0.07)
                    if path != "command" {
                        guard session.status.eventCount == 3 else { throw Failed(label: "missing initial action") }
                        page.stringValue = old
                        armed = true
                        // Allow the full late review even if an earlier
                        // read was cut. No stale timer may read after it.
                        drain(path == "click" ? (followup ? 4.4 : 2.2) : 0.22)
                    }
                case "editor":
                    try session.watchOwnAXChanges(window: window)
                    armed = true
                    item.text.insertText(old, replacementRange: NSRange(location: 0, length: item.text.string.utf16.count))
                    let deadline = Date().addingTimeInterval(1.25)
                    while (!cut || mode == "normal") && session.status.eventCount < 3 && Date() < deadline { drain(0.02) }
                case "handoff":
                    app.fixtureWindow = nil
                    app.fixtureFocus = nil
                    try session.capture(window: window, isFrontmost: false)
                    let mouse = try session.watchOwnMouse(window: window)
                    app.fixtureAXActive = true
                    page.stringValue = old
                    for type in [CGEventType.leftMouseDown,.leftMouseUp] {
                        if type == .leftMouseUp { app.fixtureWindow = window; app.fixtureFocus = window; armed = true }
                        let ev = try mouseValue(type, at: point)
                        ev.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: 70)
                        ev.setIntegerValueField(.mouseEventNumber, value: type == .leftMouseDown ? 81 : 82)
                        mouse.event(type, ev)
                        drain(0.04)
                    }
                    app.fixtureAXActive = false
                default: break
                }
                armed = false
                postControl = false
                if mode == "pause" || mode == "stop" {
                    let state: CaptureState = mode == "pause" ? .paused : .stopped
                    validState = session.status.state == state
                    later = true
                    for n in 1...2 {
                        page.stringValue = "ForbiddenOnly\(n)"
                        if path == "passive" && index == control.count { drain(0.85) }
                        try session.captureOwnAX(window: window)
                    }
                    later = false
                    validState = validState && session.status.state == state
                    if mode == "pause" { session.resume() }
                }
                if mode != "control" && mode != "stop" && mode != "normal" {
                    page.stringValue = fresh
                    if path == "editor" { item.text.string = fresh }
                    try session.captureOwnAX(window: window, action: .click())
                }
                try session.stop()
                return Date()
            }
            let events = rows.flatMap(\.events)
            let body = String(decoding: try JSONSerialization.data(withJSONObject: events), as: UTF8.self)
            let kinds = events.compactMap { $0["kind"] as? String }
            let afterEnd = zip(kinds,kinds.dropFirst()).contains { $0 == "session.ended" && $1 != "session.started" }
            if mode == "control" {
                control = names
                guard !names.isEmpty, path == "observer" || body.contains("InFlightOnly") else {
                    throw Failed(label: "control \(path) did not reach real write \(names.count) \(kinds)")
                }
                if path == "click" {
                    guard boundaries.count == reviews.count, reviews.allSatisfy(body.contains) else {
                        throw Failed(label:"click control missed an early, late or final snapshot: \(boundaries)")
                    }
                    print("TRACE click review boundaries \(boundaries)")
                }
                print("TRACE \(path) callouts=\(names.count)")
                return
            }
            let leak = body.contains("ForbiddenOnly")
            let written = body.contains(marker)
            let stale: Bool
            if path == "click" {
                // Only observations already committed before the cut
                // can appear, once each, in the original order.
                let seen = try events.flatMap { event -> [String] in
                    let text = String(decoding: try JSONSerialization.data(withJSONObject:event), as:UTF8.self)
                    let values = reviews.filter(text.contains)
                    guard !values.isEmpty else { return [] }
                    return event["kind"] as? String == "local.interface_snapshot" ? values : ["unexpected"]
                }
                stale = seen != Array(reviews.prefix(committed))
            } else {
                stale = path != "sink" && body.contains(old)
            }
            let normal = mode == "normal"
            let ok = cut && !error && validState && extraReads == 0 && !leak && !afterEnd &&
                (normal ? (received > 0 && written) : (!stale && requests == 0 && received == 0 && !written)) &&
                (normal || mode == "stop" || body.contains(fresh)) && kinds.last == "session.ended"
            print("READBACK \(path) \(mode) \(index) issued=\(requests) received=\(received) written=\(written) boundary=afterReply")
            print("CUT \(path) \(mode) \(index) \(control[index-1]) reached=\(cut) stateOK=\(validState) laterReads=\(extraReads) leak=\(leak) postEnd=\(afterEnd) stale=\(stale) ok=\(ok)")
            if !ok { failures.append("\(mode)-\(index)") }
            if !normal { archives.append(rows.map(\.events)) }
        }
        defer { app.fixtureHit = nil; app.fixtureAXActive = false }
        try run("control", 0, followup: path == "click")
        let content = control.firstIndex { $0.contains("AXHelp") || (path == "editor" && $0.contains("/AXValue/")) }
        if let content {
            try run("normal", path == "editor" ? content : content + 1)
        }
        // Exercise both full paths, then cut the repeated final review
        // at its content read without repeating the whole matrix.
        let exhaustive = path == "click" ? boundaries[1] : control.count
        let modes = ["pause", "stop", "resume", "restart"]
        for (offset, boundary) in boundaries.dropLast().enumerated() {
            guard let later = control.indices.first(where: { $0 >= boundary && control[$0].contains("AXHelp") }) else {
                throw Failed(label:"missing content read after click review")
            }
            let last = offset == 1
            try run("normal", later + 1, followup:last)
            if last {
                for mode in modes { try run(mode, later + 1, followup:true) }
            }
        }
        for mode in modes {
            for i in 1...exhaustive where mode == "pause" || mode == "stop" || i == exhaustive || path == "action" {
                try run(mode, i)
            }
        }
        print("SUMMARY \(path) cases=\(archives.count) failed=\(failures.count) cuts=\(failures)")
        try checkReplay("strict archives and independent replay across \(path) lifecycle cuts", data: archives, script: #"""
        import sys,json
        sys.path.insert(0,sys.argv[1])
        from ax_decode import Replay
        bad=0
        for segments in json.load(sys.stdin):
            open_session=False
            for segment in segments:
                replay=Replay()
                for row in segment:
                    kind=row['kind']
                    if kind=='session.started':
                        assert not open_session
                        open_session=True
                        replay.reset()
                    if not open_session or 'ForbiddenOnly' in json.dumps(row) or 'GeneratedOnlyAfterControl' in json.dumps(row):bad+=1
                    if kind=='session.ended':
                        open_session=False
                        replay.reset()
                    if 'ax' in row:
                        nodes=replay.feed((row['app']['processIdentifier'],row['window']['windowID']),row['ax'])
                        if any('ForbiddenOnly' in n.body or 'GeneratedOnlyAfterControl' in n.body for n in nodes.values()):bad+=1
            if open_session:bad+=1
        print("REPLAY violations",bad)
        assert bad==0
        """#)
        try check("\(path) every pause and stop stayed closed", failures.isEmpty)
    }
}

/// The getter itself is already on the stack. Count that reply separately
/// from calls to the next sibling and from values admitted into a frame.
/// Spec: product.md 承诺和目标
@MainActor
private func inFlightChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let next = ProbeView(frame: NSRect(x: 0, y: 155, width: 200, height: 25))
        item.window.contentView?.addSubview(next)
        app.fixtureFocus = item.button.cell
        let marker = "GeneratedDuringGetter"
        for system in [true, false] {
            for mode in ["normal", "pause", "stop", "resume", "restart"] {
                var replies = 0, issued = 0, received = 0, armed = false
                let segments = try storedEvents { store in
                    let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
                    let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
                    try session.start(at: epoch, pollingInterval: nil)
                    item.text.string = "BeforeRead"
                    next.string = "BeforeSibling"
                    item.text.onRead = {
                        guard !armed else { return }
                        if mode == "pause" || mode == "resume" { session.pause() }
                        if mode == "stop" || mode == "restart" { try? session.stop(at: epoch) }
                        if mode == "resume" { session.resume() }
                        if mode == "restart" { try? session.start(at: epoch, pollingInterval: nil) }
                        armed = true
                        item.text.string = marker
                        next.string = "ForbiddenSibling"
                        replies += 1
                    }
                    next.onRead = { if armed { issued += 1 } }
                    session.ownAXBatch = { _, values in
                        if values.contains(where: { ($0 as? String) == "ForbiddenSibling" }) { received += 1 }
                        return values
                    }
                    defer { item.text.onRead = nil; next.onRead = nil }
                    if system { try session.captureOwnAX(window: item.window, action: .click(), at: epoch) }
                    else { try session.capture(window: item.window, target: item.button, action: .click(), at: epoch) }
                    try session.stop(at: epoch)
                    return epoch
                }
                let rows = segments.flatMap(\.events)
                let text = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
                let written = text.contains(marker) || text.contains("ForbiddenSibling")
                let frames = rows.compactMap { $0["ax"] as? [String: String] }
                print("FLIGHT system=\(system) mode=\(mode) inFlight=\(replies) nextReads=\(issued) nextMarkers=\(received) written=\(written)")
                try check("an in-flight getter cannot authorize another read or publication", replies == 1 &&
                          (mode == "normal" ? issued > 0 && written && !frames.isEmpty :
                            issued == 0 && received == 0 && !written && frames.isEmpty))
            }
        }
    }
}
