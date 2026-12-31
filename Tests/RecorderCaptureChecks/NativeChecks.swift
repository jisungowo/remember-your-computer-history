import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

/// Real own-process AX and Quartz checks. No workspace enumeration or activation.
/// Mechanism: the hidden window that every check uses.
@MainActor
func withHiddenWindow(_ app: FixtureApplication, _ body: (Fixture) throws -> Void) throws {
    let state = CapturePermissions.current()
    print("SELF AXIsProcessTrusted=\(state.accessibilityTrusted)")
    guard state.secureInput == false else { throw Failed(label: "secure input active or unknown") }
    let fixture = Fixture("Hidden self check", deferCreation: false)
    let window = fixture.window
    app.fixtureWindow = window
    app.fixtureFocus = fixture.text
    app.setAccessibilityWindows([window])
    defer {
        app.setAccessibilityWindows(nil)
        app.fixtureWindow = nil
        app.fixtureFocus = nil
    }
    func hidden() -> Bool {
        !app.isActive && app.keyWindow == nil && !window.isKeyWindow && !window.isVisible
    }
    try check("self check starts hidden and inactive", hidden())
    do {
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        guard hidden() else { throw Failed(label: "hidden fixture became active") }
        try body(fixture)
    } catch {
        try check("self check remains hidden and inactive", hidden())
        throw error
    }
    try check("self check remains hidden and inactive", hidden())
}

/// Spec: capture.md 记录项
/// Spec: product.md 承诺和目标
@MainActor
func selfObserverCheck(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let sink = Sink(), session = local(sink)
        try session.start(pollingInterval: nil)
        defer { try? session.stop() }
        try session.captureOwnAX(window: fixture.window)
        try check("one manual own-AX baseline, polling disabled",
                  sink.events.map(\.kind) == ["session.started", "local.interface_snapshot"])
        let editor = try ownElement(kAXFocusedUIElementAttribute)
        var batches: [String] = []
        var registrations = Set<String>()
        try session.watchOwnAXChanges(window: fixture.window, registration: { name, result in
            print("OBSERVER \(name) AXError=\(result.rawValue)")
            if result == .success { registrations.insert(name) }
        }, sampled: { name in
            print("OBSERVER sampling after \(name)")
            batches.append(name)
        })
        try check("registered focus, selection and menu notifications on this PID",
                  registrations.isSuperset(of: ["AXObserverCreate", kAXFocusedWindowChangedNotification,
                                                kAXFocusedUIElementChangedNotification,
                                                kAXSelectedTextChangedNotification, kAXMenuOpenedNotification]))
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        let before = sink.events.count, previous = batches.count
        let range = NSRange(location: 1, length: 4)
        fixture.text.setSelectedRange(range)
        RunLoop.main.run(until: Date().addingTimeInterval(2))

        // Verify the change independently. This read never invokes the session.
        var raw: CFTypeRef?, observed = CFRange()
        let result = AXUIElementCopyAttributeValue(editor, kAXSelectedTextRangeAttribute as CFString, &raw)
        guard result == .success, let raw, CFGetTypeID(raw) == AXValueGetTypeID(),
              AXValueGetValue(raw as! AXValue, .cfRange, &observed) else {
            throw Failed(label: "read AXSelectedTextRange (AXError \(result.rawValue))")
        }
        try check("NSTextView.setSelectedRange reached the real own-PID AX server",
                  observed.location == range.location && observed.length == range.length)
        let events = Array(sink.events.dropFirst(before))
        print("OBSERVER wait=2s selectionBatches=\(batches.count - previous) events=\(events.count) suppressed=\(sink.suppressed.count)")
        try check("AXObserver delivery through production debounce triggered an exact selection sample",
                  batches.dropFirst(previous).contains(kAXSelectedTextChangedNotification) &&
                  sink.suppressed.isEmpty && events.map(\.kind) == ["selection.changed"] &&
                  events[0].body["selection"]?["selectedRange"] == .object(["location": .int(1), "length": .int(4)]))
        session.pause()
        let paused = batches.count
        fixture.text.setSelectedRange(NSRange(location: 0, length: 2))
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))
        try check("a real selection change after pause produced no sample or write",
                  batches.count == paused && sink.events.count == before + 1)
    }
}

/// Helper
@MainActor
func ownElement(_ attribute: String) throws -> AXUIElement {
    let server = AXUIElementCreateApplication(getpid())
    var value: CFTypeRef?
    let error = AXUIElementCopyAttributeValue(server, attribute as CFString, &value)
    var pid: pid_t = 0
    guard error == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID(),
          AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid == getpid() else {
        throw Failed(label: "own \(attribute) unavailable (AXError \(error.rawValue))")
    }
    return (value as! AXUIElement)
}

/// Helper
@MainActor
func ownWindowBounds() throws -> CGRect {
    let element = try ownElement(kAXFocusedWindowAttribute)
    func read(_ attribute: String, type: AXValueType, into buffer: UnsafeMutableRawPointer) throws {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard result == .success, let value, CFGetTypeID(value) == AXValueGetTypeID(),
              AXValueGetValue(value as! AXValue, type, buffer) else {
            throw Failed(label: "own \(attribute) unavailable (AXError \(result.rawValue))")
        }
    }
    var origin = CGPoint.zero, size = CGSize.zero
    try read(kAXPositionAttribute, type: .cgPoint, into: &origin)
    try read(kAXSizeAttribute, type: .cgSize, into: &size)
    guard origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
          size.width > 0, size.height > 0 else { throw Failed(label: "invalid own AX window bounds") }
    return CGRect(origin: origin, size: size)
}

/// Queried numbers must come from this host's own hidden windows.
/// Helper
func ownWindowDescriptions(_ ids: [CGWindowID]) -> NSArray? {
    guard !ids.isEmpty, !ids.contains(kCGNullWindowID) else { return nil }
    var slots = ids.map { UnsafeRawPointer(bitPattern: UInt($0)) }
    let array = slots.withUnsafeMutableBufferPointer {
        CFArrayCreate(nil, $0.baseAddress, $0.count, nil)
    }
    guard let array, let info = CGWindowListCreateDescriptionFromArray(array) else { return nil }
    return info as NSArray
}

/// Checks the production matcher against one known hidden window in this
/// process. It does not test discovery of third-party foreground windows.
/// Mechanism: matching a window with its number.
@MainActor
func selfWindowCheck(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window
        window.setFrameOrigin(NSPoint(x: 120, y: 160))
        window.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let number = window.windowNumber
        print("WINDOW NSWindow.windowNumber=\(number) defer=false")
        guard let id = CGWindowID(exactly: number), id != kCGNullWindowID else {
            throw Failed(label: "no nonzero own window number, Quartz description query not attempted")
        }

        // Wait for two equal AX frames across run-loop turns. AppKit's frame
        // and the Quartz description are never substituted for AX geometry.
        var bounds = try ownWindowBounds()
        let deadline = ContinuousClock.now + .seconds(2)
        while true {
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            guard !app.isActive, app.keyWindow == nil, !window.isVisible, !window.isKeyWindow,
                  window.windowNumber == number, app.fixtureWindow === window else {
                throw Failed(label: "own hidden window changed while waiting for layout")
            }
            let next = try ownWindowBounds()
            if next == bounds { break }
            guard ContinuousClock.now < deadline else { throw Failed(label: "AX window layout did not settle") }
            bounds = next
        }
        print("WINDOW own AXPosition and AXSize stable")

        // Quartz expects unboxed CGWindowID values in pointer-sized slots.
        // The CFArray has no object callbacks, so it never retains or
        // dereferences the ID. Only this process's known number is supplied.
        var slot = UnsafeRawPointer(bitPattern: UInt(id))
        guard let ids = CFArrayCreate(nil, &slot, 1, nil),
              let info = CGWindowListCreateDescriptionFromArray(ids) else {
            throw Failed(label: "CGWindowListCreateDescriptionFromArray returned nil for the own window")
        }
        let windows = info as NSArray
        print("WINDOW CGWindowListCreateDescriptionFromArray count=\(windows.count)")
        guard windows.count == 1, let entry = windows.firstObject as? NSDictionary,
              entry[kCGWindowOwnerPID as String] as? pid_t == getpid(),
              entry[kCGWindowNumber as String] as? CGWindowID == id else {
            throw Failed(label: "Quartz did not return exactly the requested own-PID window")
        }
        try check("WindowServer returned the own-PID off-screen window",
                  entry[kCGWindowIsOnscreen as String] as? Bool != true)
        let match = matchingWindowNumber(pid: getpid(), bounds: bounds, windows: windows)
        print("WINDOW real AXPosition + AXSize match=\(match.map(String.init) ?? "nil")")
        try check("production matcher uniquely identifies the known own-PID window from live AX and Quartz",
                  match == id && window.windowNumber == number)
    }
}

/// Compare the immediate and settled geometry of two known, hidden windows.
/// This does not exercise discovery of any other application's windows.
/// Mechanism: matching a window with its number.
@MainActor
func selfGeometryCheck(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { a in
        let b = Fixture(a.window.title, deferCreation: false)
        let pair = [a, b]
        app.setAccessibilityWindows(pair.map(\.window))
        defer {
            app.fixtureWindow = a.window
            app.fixtureFocus = a.text
            app.setAccessibilityWindows([a.window])
        }
        for (i, item) in pair.enumerated() {
            item.window.setFrameOrigin(CGPoint(x: 120 + 34 * i, y: 160))
            item.window.contentView?.layoutSubtreeIfNeeded()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        let ids = pair.compactMap { CGWindowID(exactly: $0.window.windowNumber) }
        guard Set(ids).count == 2, !ids.contains(kCGNullWindowID) else {
            throw Failed(label: "no two distinct nonzero own window numbers, Quartz queries not attempted")
        }
        var early = 0, retries = 0, resolved = 0, settled = 0
        var reserved: [CGWindowID: Int] = [:]
        for (step, index) in [0, 1, 0].enumerated() {
            let fixture = pair[index]
            app.fixtureWindow = fixture.window
            app.fixtureFocus = fixture.text
            for (i, item) in pair.enumerated() {
                item.window.setFrameOrigin(CGPoint(x: 120 + 34 * i, y: 170 + 10 * step))
            }
            // Compare against the old single-read policy using only these IDs.
            if let rect = try? ownWindowBounds(), let info = ownWindowDescriptions(ids),
               matchingWindowNumber(pid: getpid(), bounds: rect, windows: info) == ids[index] { early += 1 }
            @MainActor func resolve() -> CGWindowID? {
                stableWindowNumber(pid: getpid(), current: {
                    !app.isActive && app.keyWindow == nil && app.fixtureWindow === fixture.window &&
                        pair.allSatisfy { !$0.window.isVisible && !$0.window.isKeyWindow }
                }, bounds: { try? ownWindowBounds() }, windows: { ownWindowDescriptions(ids) }, available: {
                    reserved[$0] == nil || reserved[$0] == index
                }, wait: { delay in
                    retries += 1
                    Thread.sleep(forTimeInterval: delay)
                })
            }
            if let number = resolve() {
                guard number == ids[index] else { throw Failed(label: "geometry matched a different own window") }
                reserved[number] = index
                resolved += 1
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            if resolve() == ids[index] { settled += 1 }
        }
        print("GEOMETRY own A-B-A single=\(early)/3 verified=\(resolved)/3 settled=\(settled)/3 retries=\(retries)")
        try check("two known same-title hidden windows resolve uniquely once settled",
                  settled == 3 && !b.window.isVisible && !b.window.isKeyWindow)
    }
}
