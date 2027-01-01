import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

/// Spec: capture.md 记哪些窗口
func checkNoPosting() throws {
    // Several independent fixtures check this contract. They all run
    // against the same source tree within one test process.
    struct Scan { static let result = Result { try scanForInputDispatch() } }
    try Scan.result.get()
}

/// Helper
private func swiftSources(_ folder: URL) throws -> [URL] {
    try FileManager.default.subpathsOfDirectory(atPath:folder.path)
        .filter { $0.hasSuffix(".swift") }.sorted().map { folder.appendingPathComponent($0) }
}

/// Spec: capture.md 记哪些窗口
private func scanForInputDispatch() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let forbidden = #"(?:\b(?:CGEvent(?:Tap)?Post\w*|CGPost\w*Event|CGWarpMouseCursorPosition|CGDisplayMoveCursorToPoint|AXUIElementPerformAction|AXUIElementSetAttributeValue)|\.\s*(?:post(?:ToPid|ToPSN|Event)?|tapPostEvent|performClick))\s*\("#
    // AppKit publishes a fixture's accessibility notification to its
    // AXObserver. Only that exact API prefix is distinct from input dispatch.
    func dispatch(_ code: String, fixture: Bool) -> Bool {
        let source = fixture ? code.replacingOccurrences(of: #"\bNSAccessibility\.post\(\s*element\s*:"#,
                                                         with: "", options: .regularExpression) : code
        return source.range(of: forbidden, options: .regularExpression) != nil
    }
    let notice = "NSAccessibility.post" + "(element: item, notification: .titleChanged)"
    let controls = ["CGEvent" + "Post(", ".post" + "ToPid(", ".post" + "ToPSN(", ".tap" + "PostEvent(",
                    ".post" + "(tap:", ".post" + "Event(", "event.post" + "(element:", "CGEventTap" + "PostEvent("]
    try check("source scan detects C and Swift posting spellings in inert strings",
              !dispatch(notice, fixture: true) && dispatch(notice, fixture: false) &&
              controls.allSatisfy { dispatch(notice + $0, fixture: true) && dispatch($0, fixture: false) })
    var scanned = Set<String>()
    for dir in ["Sources/RecorderCapture", "App/Sources", "Tests/RecorderCaptureChecks"] {
        for file in try swiftSources(root.appendingPathComponent(dir)) {
            let code = try String(contentsOf: file, encoding: .utf8)
            guard !dispatch(code, fixture: dir.hasPrefix("Tests")) else {
                throw Failed(label: "input dispatch found in \(file.lastPathComponent)")
            }
            scanned.insert(file.lastPathComponent)
        }
    }
    try check("capture, app and check sources neither post input nor act on or change a control",
              scanned.isSuperset(of: ["MouseObserver.swift", "Live.swift", "MouseChecks.swift", "DesktopWindow.swift"]))
}

/// What the product may use at all. Another framework, another way out or
/// anything that sees the screen or hears has to be entered here first.
/// Spec: capture.md 承诺和目标
/// Spec: privacy.md 承诺和目标
func checkNothingLeaves() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    func names(_ code: String, _ pattern: String) -> Set<String> {
        let found = try? NSRegularExpression(pattern: pattern).matches(in: code, range: NSRange(code.startIndex..., in: code))
        return Set((found ?? []).compactMap { Range($0.range, in: code).map { String(code[$0]) } })
    }
    // Pictures of the screen, sound, and reports about use or crashes.
    let never = #"\b(?:CG(?:WindowList|Display)CreateImage\w*|CGDisplayStream\w*|CG(?:Request|Preflight)ScreenCaptureAccess|SC(?:Stream|Screenshot|Shareable|ContentSharing)\w*|screencapture|AV(?:Capture|Audio|Asset)\w*|Audio(?:Queue|Unit|Device|Hardware|Component|Object)\w*|SFSpeech\w*|MX(?:Metric|Crash|Diagnostic)\w*|NSSetUncaughtExceptionHandler|PLCrash\w*|Sentry\w*|Crashlytics\w*|Firebase\w*|Mixpanel\w*|PostHog\w*|TelemetryDeck\w*)"#
    // To another computer, by itself or through another program.
    let network = #"\b(?:URLSession\w*|URLRequest|NSURLConnection|NW(?:Connection|Listener|Browser)|CFSocket\w*|CF(?:Read|Write)?Stream\w*|CFHTTP\w*|WKWebView|getaddrinfo|gethostbyname|AF_INET6?|curl|wget)\b"#
    let program = #"\bProcess\(\)|\bposix_spawn\w*|\bexec[lv]\w*\("#
    let samples = ["CGWindowListCreate" + "Image(", "SCScreenshot" + "Manager", "/usr/sbin/screen" + "capture", "AVAudio" + "Engine()", "AudioHardware" + "CreateProcessTap", "MXMetric" + "Manager", "Sentry" + "SDK.start"]
    try check("source scan detects screen, sound and reporting calls in inert strings",
              samples.allSatisfy { !names($0, never).isEmpty } && !names("URL" + "Session.shared", network).isEmpty && !names("Pro" + "cess()", program).isEmpty && names("CGWindowListCopyWindowInfo NSImage", never).isEmpty)

    // Pin submodules and individual imports too. A lock for cancellation
    // is no reason to admit the rest of the logging framework.
    let frameworks: Set = ["AppKit", "ApplicationServices", "CFNetwork", "Carbon.HIToolbox",
                           "Carbon.HIToolbox.IsSecureEventInputEnabled", "Combine", "CoreGraphics",
                           "CryptoKit", "Darwin", "Foundation", "IOKit.hid", "NaturalLanguage",
                           "Observation", "os.OSAllocatedUnfairLock", "Security", "ServiceManagement",
                           "SwiftUI", "UniformTypeIdentifiers", "RecorderCapture", "RecorderStore"]
    func imports(_ text: String) -> Set<String> {
        let pattern = #"(?m)(?:^|;)[ \t]*(?:(?:@\w+(?:\([^\r\n)]*\))?|public|internal|private|fileprivate|package)\s+)*import\s+(?:(?:func|struct|class|enum|protocol|var|let|typealias)\s+)?\w+(?:\.\w+)*"#
        return Set(names(text, pattern).compactMap { $0.split(whereSeparator:\.isWhitespace).last.map(String.init) })
    }
    let sample = imports("""
    import struct  os.OSAllocatedUnfairLock
    @preconcurrency    import   Foundation; import os
    package import struct os.Logger
    @_spi(Testing) public import AppKit
    """)
    try check("qualified imports allow the lock alone, including attributes and access modifiers",
              sample.intersection(frameworks) == ["os.OSAllocatedUnfairLock", "Foundation", "AppKit"] &&
              sample.subtracting(frameworks) == ["os", "os.Logger"])

    // The AI that the user chose, by its address or as a program on this Mac.
    // Installing signs and starts the app, the keeper speaks with launchd.
    let ways: [String: Set<String>] = ["network": ["ModelService.swift"], "program": ["Install.swift", "Resident.swift", "Writing.swift"]]
    var found = ["network": Set<String>(), "program": []], scanned = 0
    for folder in ["Sources", "App/Sources"] {
        for file in try swiftSources(root.appendingPathComponent(folder)) {
            let code = try String(contentsOf: file, encoding: .utf8), name = file.lastPathComponent
            let bad = names(code, never), used = imports(code)
            guard bad.isEmpty, frameworks.isSuperset(of: used) else { throw Failed(label: "\(name) uses \(bad.union(used).subtracting(frameworks).sorted())") }
            scanned += 1
            // The checks talk to themselves and start copies of the app.
            if name.hasSuffix("Check.swift") || name == "StandIn.swift" { continue }
            if !names(code, network).isEmpty { found["network"]?.insert(name) }
            if !names(code, program).isEmpty { found["program"]?.insert(name) }
        }
    }
    try check("no picture of the screen, no sound and no report of use or crashes, in \(scanned) files", scanned > 80)
    try check("the ways out are the ones that are listed: \(found.mapValues { $0.sorted() })", found == ways)
    let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: root.appendingPathComponent("App/Info.plist")), format: nil) as? [String: Any] ?? [:]
    let asks = info.keys.filter { key in ["Microphone", "Camera", "Speech", "ScreenCapture", "AudioCapture"].contains { key.hasPrefix("NS" + $0) } }
    let package = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
    try check("the app asks for neither microphone, camera nor screen, and brings no foreign code", !info.isEmpty && asks.isEmpty && !package.contains(".package("))
}

/// These values stay in memory and go directly to the recorder callback.
/// Helper
func mouseValue(_ type: CGEventType, pid: Int64 = Int64(getpid()), count: Int64 = 1,
                at point: CGPoint = .zero) throws -> CGEvent {
    let right = type == .rightMouseDown || type == .rightMouseUp
    let raw = type == .tapDisabledByTimeout || type == .tapDisabledByUserInput ? .leftMouseDown : type
    guard let value = CGEvent(mouseEventSource: nil, mouseType: raw, mouseCursorPosition: point,
                              mouseButton: right ? .right : .left) else { throw Failed(label: "missing in-memory value") }
    value.timestamp = UInt64(ProcessInfo.processInfo.systemUptime * 1e9)
    value.flags = []
    value.setIntegerValueField(.eventTargetUnixProcessID, value: pid)
    value.setIntegerValueField(.mouseEventClickState, value: count)
    value.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: 0)
    value.setIntegerValueField(.mouseEventNumber, value: 7)
    return value
}

/// Spec: capture.md 记录项, 记哪些窗口
/// Mechanism: the counters and the life of the mouse port.
@MainActor
func selfMouseChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { fixture in
        let other = Fixture()
        let window = fixture.window
        app.setAccessibilityWindows([window, other.window])
        defer { app.fixtureHit = nil }
        let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false)
        let off = local(Sink(), actions: false, permissions: { granted })
        try off.start(pollingInterval: nil)
        try off.captureOwnAX(window: window)
        do {
            _ = try off.watchOwnMouse(window: window)
            throw Failed(label: "actions-off accepted a mouse observer")
        } catch CaptureError.wrongSource {}
        try off.stop()
        try check("actions off rejects the callback path and records no diagnostics", off.mouseRegistration.counts.isEmpty)
        var state = granted
        let sink = Sink(), session = local(sink, content: false, permissions: { state })
        try session.start(pollingInterval: nil)
        defer { sink.fail = false; try? session.stop() }
        let registration = session.mouseRegistration
        var expected: [MouseCount: Int] = [:]
        @MainActor func expect(_ label: String, _ keys: [MouseCount], _ ok: Bool = true, received: Int = 0) throws {
            for key in keys { expected[key, default: 0] += 1 }
            if received > 0 {
                expected[.queued, default: 0] += received
                expected[.received, default: 0] += received
            }
            if registration.counts != expected { print(registration.summary) }
            try check(label, ok && registration.counts == expected)
        }
        try session.captureOwnAX(window: window)
        var tap = try session.watchOwnMouse(window: window)
        try expect("inert registration with no callbacks is distinguishable", [.installed])

        // No native tap or input delivery. The same enqueue function handles
        // these memory-only values, including its real main-queue dispatch.
        @MainActor func send(_ type: CGEventType, pid: Int64 = Int64(getpid()), count: Int64 = 1, at point: CGPoint = .zero) throws {
            tap.event(type, try mouseValue(type, pid: pid, count: count, at: point))
        }
        func drain(_ seconds: TimeInterval = 0.04) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        @MainActor func click() throws { try send(.leftMouseDown); try send(.leftMouseUp); drain() }
        app.fixtureHit = fixture.button.cell
        try click()
        try expect("callback to own-PID AXButton hit to successful sink append", [.down, .up, .click, .written],
                   sink.last?.kind == "mouse.click" && sink.last?.body["mouse"]?["target"]?["role"] == .string("AXButton"),
                   received: 2)
        try check("terminal summary contains only fixed counter names and integers",
                  registration.summary == "MOUSE " + MouseCount.allCases.map { "\($0.rawValue)=\(expected[$0, default: 0])" }.joined(separator: " "))
        print(registration.summary)
        try send(.leftMouseDown, pid: 0)
        try send(.leftMouseUp, pid: Int64(getpid()) + 1)
        drain()
        try expect("zero and foreign target PIDs fail before hit testing", [.down, .up, .pidRejected, .pidRejected])
        app.fixtureHit = other.button.cell
        try send(.leftMouseDown)
        drain()
        try expect("real same-PID hit on another window fails on down", [.down, .downMiss], received: 1)
        for (hit, reason) in [(other.button.cell as AnyObject?, MouseCount.upMiss), (fixture.text, .differentTarget)] {
            app.fixtureHit = fixture.button.cell
            try send(.leftMouseDown)
            drain()
            app.fixtureHit = hit
            try send(.leftMouseUp, count: 0)
            drain()
            try expect("a release without a click count and \(reason.rawValue) writes nothing: real release rejects \(reason.rawValue)", [.down, .up, reason], received: 2)
        }
        app.fixtureHit = fixture.button.cell
        try send(.leftMouseDown)
        try send(.leftMouseUp, count: 0)
        drain()
        try expect("zero click count cannot manufacture a click", [.down, .up, .invalid], sink.events.count == 3, received: 2)
        try send(.leftMouseDown)
        try send(.leftMouseDown)
        try send(.leftMouseDragged, at: CGPoint(x: 20, y: 0))
        try send(.leftMouseUp)
        drain()
        try expect("replacement press resets once and a one-press drag omits clickCount",
                   [.down, .down, .reset, .moved, .up, .drag, .written],
                   sink.last?.kind == "mouse.drag" && sink.last?.body["mouse"]?["clickCount"] == nil, received: 4)

        let menu = NSAccessibilityElement()
        menu.setAccessibilityElement(true)
        menu.setAccessibilityRole(.menu)
        menu.setAccessibilityWindow(window)
        menu.setAccessibilityParent(window)
        menu.setAccessibilityFrame(NSRect(x: 80, y: 80, width: 140, height: 100))
        app.fixtureHit = menu
        var handle: AXUIElement?, raw: CFTypeRef?, point = CGPoint.zero
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(getpid()), 0, 0, &handle) == .success,
              let handle, AXUIElementCopyAttributeValue(handle, kAXPositionAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cgPoint, &point) else { throw Failed(label: "missing own AX menu") }
        app.fixtureHit = fixture.button.cell
        try send(.rightMouseDown, at: point)
        try send(.rightMouseUp, at: point)
        drain()
        try check("right click is a context action before any AX menu callback or 300 ms timer",
                  sink.last?.kind == "mouse.context_menu" && sink.last?.body["mouse"]?["button"] == .string("right") &&
                  sink.last?.body["mouse"]?["target"]?["role"] == .string("AXButton") && sink.events.count == 5)
        tap.menu(handle)
        drain(0.35)
        try expect("later menu callback cannot duplicate a completed right click", [.down, .up, .menu, .written],
                   sink.last?.kind == "mouse.context_menu" && sink.events.count == 5, received: 2)

        try send(.leftMouseDown)
        session.pause()
        session.resume()
        tap = try session.watchOwnMouse(window: window)
        drain()
        try expect("pause invalidates a queued callback even after re-install", [.down, .queued, .removed, .installed, .stale])
        try send(.leftMouseDown)
        app.fixtureWindow = other.window
        drain()
        try expect("losing the hidden foreground scope after queueing rejects before AX hit",
                   [.down, .queued, .scopeRejected, .removed])
        app.fixtureWindow = window
        tap = try session.watchOwnMouse(window: window)
        state = CapturePermissions(accessibilityTrusted: true, secureInput: true)
        try send(.leftMouseDown)
        try expect("secure input tears down the tap before queueing", [.installed, .down, .scopeRejected, .removed])
        state = granted
        for type in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            tap = try session.watchOwnMouse(window: window)
            try send(type)
            try expect("tap disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input") removes registration",
                       [.installed, .disabled, .removed])
        }
        let installed = registration.update(pid: getpid(), selected: true, frontmost: true, actions: true,
                                            permissions: granted) { _, _, _ in nil }
        try expect("installation failure does not count as a registration", [.installFailed], !installed)
        tap = try session.watchOwnMouse(window: window)
        let secure = NSSecureTextField(frame: .zero)
        window.contentView?.addSubview(secure)
        try click()
        try expect("secure sibling cancels a recognized click during tree review",
                   [.installed, .down, .up, .click, .removed, .cancelled],
                   sink.events.count == 5 && sink.suppressed.count == 1, received: 2)
        secure.removeFromSuperview()
        try session.captureOwnAX(window: window)
        tap = try session.watchOwnMouse(window: window)
        session.ownAXBatch = { names, values in
            names.contains(kAXChildrenAttribute) ? [] : values
        }
        try click()
        try expect("incomplete structural privacy check cancels a recognized click",
                   [.installed, .down, .up, .click, .removed, .readFailed],
                   session.status.reason == .accessibilityUnavailable && sink.events.count == 5 && sink.suppressed.count == 2, received: 2)
        session.ownAXBatch = nil
        try session.captureOwnAX(window: window)
        tap = try session.watchOwnMouse(window: window)
        sink.fail = true
        try click()
        try expect("sink failure stays distinct from cancellation and success",
                   [.installed, .down, .up, .click, .removed, .writeFailed], session.status.reason == .sinkFailure, received: 2)
        sink.fail = false
        try session.stop()
        try check("all counters exercised and only three accepted mouse actions",
                  expected.count == MouseCount.allCases.count && registration.counts == expected &&
                  sink.events.map(\.kind) == ["session.started", "local.interface_snapshot", "mouse.click", "mouse.drag",
                                             "mouse.context_menu", "session.ended"] && !other.window.isVisible)
        print(registration.summary)
        try session.start(pollingInterval: nil)
        try check("a new session starts with no mouse counts", registration.counts.isEmpty)
        try session.captureOwnAX(window: window)
        tap = try session.watchOwnMouse(window: window)
        try send(.leftMouseDown)
        try session.stop()
        try session.start(pollingInterval: nil)
        drain()
        try check("queued work from a stopped session cannot change the new counters", registration.counts.isEmpty)
        try session.stop()

        let drops = Sink(), dropping = local(drops, permissions: { granted })
        try dropping.start(pollingInterval: nil)
        try dropping.captureOwnAX(window: window)
        tap = try dropping.watchOwnMouse(window: window)
        @MainActor func drag(_ press: Int64) throws {
            try send(.leftMouseDown, count: press)
            try send(.leftMouseDragged, at: CGPoint(x: 20, y: 0))
            try send(.leftMouseUp, count: 0)
        }
        let title = fixture.button.title
        try drag(1)
        DispatchQueue.main.async { fixture.button.title = "Drop completed" }
        drain(0.08)
        try check("same-window drop keeps its original hits and takes the host's updated tree",
                  drops.last?.kind == "mouse.drag" && drops.last?.body["mouse"]?["clickCount"] == nil &&
                  drops.last?.body["mouse"]?["destination"]?["element"]?["title"] == .string("Drop completed") &&
                  drops.last?.text?.contains("Drop completed") == true)
        fixture.button.title = title
        for press: Int64 in [0, 2] {
            try drag(press)
            drain(0.08)
            try check("drag preserves a measured press count of \(press) independently of the release",
                      drops.last?.kind == "mouse.drag" && drops.last?.body["mouse"]?["clickCount"] == .int(press))
        }
        let before = drops.events.count
        try drag(1)
        DispatchQueue.main.async { dropping.pause() }
        drain(0.08)
        try check("pause retires a drop queued for its updated frame",
                  drops.events.count == before && dropping.mouseRegistration.counts[.stale] == 1)
        try dropping.stop()

        var template = Array("/tmp/test-C-mouse.XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw Failed(label: "create private mouse store") }
        let root = URL(fileURLWithPath: String(cString: template), isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try SegmentStore(root: root)
        let saved = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordActions: true), sink: store,
                                   source: .inProcess(bundleIdentifier: bundle, permissionProvider: { granted }))
        try saved.start(pollingInterval: nil)
        try saved.captureOwnAX(window: window)
        tap = try saved.watchOwnMouse(window: window)
        try click()
        try saved.stop()
        try store.close(at: Date())
        let verified = try SegmentVerifier.verify(root: root)
        let dirs = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        var rows = [[String: Any]]()
        for dir in dirs.sorted(by: { $0.path < $1.path }) {
            let data = try Data(contentsOf: dir.appendingPathComponent("events.jsonl"))
            for line in data.split(separator: 10) {
                let row = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
                rows.append(row ?? [:])
            }
            let metadata = try Data(contentsOf: dir.appendingPathComponent("metadata.json"))
            let text = String(decoding: data + metadata, as: UTF8.self)
            let forbidden = MouseCount.allCases.map(\.rawValue) + ["MOUSE", "mouseCounts", fixture.text.string, fixture.button.title]
            guard !forbidden.contains(where: { text.contains("\"\($0)\"") }) else {
                throw Failed(label: "unexpected diagnostics or content in store")
            }
        }
        try check("SegmentVerifier and JSONL confirm one AXButton click with no counters in events or metadata",
                  verified.ok && saved.mouseRegistration.counts[.written] == 1 &&
                  rows.compactMap { $0["kind"] as? String } == ["session.started", "local.interface_snapshot", "mouse.click", "session.ended"] &&
                  ((rows[2]["mouse"] as? [String: Any])?["target"] as? [String: String]) == ["role": "AXButton"])
    }
}

/// Spec: capture.md 记录项
@MainActor
func controlClickChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { fixture in
        let window = fixture.window
        app.fixtureHit = fixture.button.cell
        app.fixtureFocus = fixture.button.cell
        defer { app.fixtureHit = nil }
        let rows = try storedEvents { store in
            var secure = false
            let session = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: true,
                                                              recordActions: true, excludedWindowTitlePatterns: ["^Restricted"]),
                                         sink: store, source: .inProcess(bundleIdentifier: bundle) {
                CapturePermissions(accessibilityTrusted: true, secureInput: secure)
            })
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            var tap = try session.watchOwnMouse(window: window)
            @MainActor func send(_ kind: CGEventType, _ flags: CGEventFlags = .maskControl, pointer: Int64 = 0) throws {
                let value = try mouseValue(kind)
                value.flags = flags
                value.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: pointer)
                tap.event(kind, value)
            }
            func drain(_ t: TimeInterval = 0.06) { RunLoop.main.run(until: Date().addingTimeInterval(t)) }
            try send(.leftMouseDown)
            try send(.leftMouseUp)
            drain(0.36)
            print("CONTROL single " + session.mouseRegistration.summary)
            try send(.leftMouseDown)
            try send(.leftMouseUp, [])
            try send(.leftMouseDown, [])
            try send(.leftMouseUp, [])
            drain()
            print("CONTROL adjacent " + session.mouseRegistration.summary)
            app.fixtureFocus = fixture.text
            app.fixtureHit = fixture.text
            fixture.text.string = "ABCD"
            fixture.text.setSelectedRange(NSRange(location: 1, length: 2))
            try send(.leftMouseDown)
            try send(.leftMouseUp)
            drain(0.36)
            let before = session.status.eventCount
            try send(.leftMouseDown, pointer: 8)
            try send(.leftMouseUp, pointer: 9)
            drain()
            try check("invalid control pair is dropped", session.status.eventCount == before)
            try send(.leftMouseDown)
            drain()
            secure = true
            try send(.leftMouseUp)
            drain()
            try check("secure release is never accepted", session.status.eventCount == before)
            secure = false
            try session.captureOwnAX(window: window)
            tap = try session.watchOwnMouse(window: window)
            let old = window.title
            window.title = "Restricted"
            try send(.leftMouseDown)
            try send(.leftMouseUp)
            drain(0.35)
            window.title = old
            try session.stop()
            return Date()
        }.flatMap(\.events)
        let events = rows.filter { $0["mouse"] != nil }
        let kinds = events.compactMap { $0["kind"] as? String }
        print("CONTROL rows=\(kinds)")
        try check("a completed Control-left is a context action even without popup confirmation",
                  kinds.first == "mouse.context_menu")
        try check("a subsequent ordinary click cannot consume the preceding Control-left",
                  kinds == ["mouse.context_menu", "mouse.context_menu", "mouse.click", "mouse.context_menu"])
        let controls = events.filter { $0["kind"] as? String == "mouse.context_menu" }
        try check("control pairs preserve left button, modifier and actual target",
                  controls.allSatisfy { row in
                      let event = row["mouse"] as? [String: Any]
                      return event?["button"] as? String == "left" && event?["modifiers"] as? [String] == ["control"] &&
                          event?["clickCount"] == nil
                  } && (controls[0] as NSDictionary).value(forKeyPath: "mouse.target.role") as? String == "AXButton")
        try check("the control-clicked text still has its paired range and selection",
                  (controls[2]["localSelection"] as? [String: Any])?["selectedText"] as? String == "BC")

        // A popup can take the release before its AX notice arrives.
        let menu = NSAccessibilityElement()
        menu.setAccessibilityRole(.menu)
        menu.setAccessibilityWindow(window)
        menu.setAccessibilityParent(window)
        menu.setAccessibilityFrame(NSRect(x: 80, y: 80, width: 140, height: 100))
        app.fixtureHit = menu
        var handle: AXUIElement?, raw: CFTypeRef?, point = CGPoint.zero
        guard AXUIElementCopyElementAtPosition(AXUIElementCreateApplication(getpid()), 0, 0, &handle) == .success,
              let handle, AXUIElementCopyAttributeValue(handle, kAXPositionAttribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cgPoint, &point) else { throw Failed(label: "missing menu bounds") }
        app.fixtureHit = fixture.button.cell
        app.fixtureFocus = fixture.button.cell
        for timing in ["before", "after", "matched"] {
            let sink = Sink(), s = local(sink, permissions: { CapturePermissions(accessibilityTrusted: true, secureInput: false) })
            try s.start(pollingInterval: nil)
            try s.captureOwnAX(window: window)
            let tap = try s.watchOwnMouse(window: window)
            let down = try mouseValue(.leftMouseDown, at: point)
            down.flags = .maskControl
            app.fixtureHit = fixture.button.cell
            tap.event(.leftMouseDown, down)
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
            if timing == "before" { tap.menu(handle) }
            if timing == "after" { app.fixtureHit = menu }
            tap.event(.leftMouseUp, try mouseValue(.leftMouseUp, at: point))
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
            if timing != "before" { tap.menu(handle) }
            try s.stop()
            try check("one Control-left action when menu callback is \(timing)",
                      sink.events.filter { $0.kind == "mouse.context_menu" }.count == 1 &&
                      !sink.events.contains { $0.kind == "mouse.click" })
        }
    }
}
