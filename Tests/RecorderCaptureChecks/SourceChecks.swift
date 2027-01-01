import AppKit
import ApplicationServices
import RecorderCapture
import struct os.OSAllocatedUnfairLock

/// No CGEvent creation, posting or native observer installation. Exercise
/// the real registration policy and session teardown using an inert installer.
/// Helper
@MainActor
func sourceChecks() throws {
    try registrationChecks()
    try resolutionChecks()
    try geometryChecks()
}

/// Spec: product.md 承诺和目标
/// Mechanism: the life of the mouse port.
@MainActor
private func registrationChecks() throws {
    var state = CapturePermissions(accessibilityTrusted: true, secureInput: false)
    let fixture = Fixture(), other = Fixture()
    let sink = Sink(), session = local(sink, permissions: { state })
    let registration = session.mouseRegistration
    let pid = getpid()
    let expected: CGEventMask = [
        CGEventType.leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged
    ].reduce(0) { $0 | CGEventMask(1) << $1.rawValue }
    var installs = 0
    let removed = OSAllocatedUnfairLock(initialState: 0)
    var removals: Int { removed.withLock { $0 } }
    var valid = true
    @discardableResult
    func update(target: pid_t = getpid(), selected: Bool = true, foreground: Bool = true,
                actions: Bool = true) -> Bool {
        registration.update(pid: target, selected: selected, frontmost: foreground, actions: actions,
                            permissions: state) { requested, options, mask in
            valid = valid && requested == pid && options == .listenOnly && mask == expected
            installs += 1
            return { removed.withLock { $0 += 1 } }
        }
    }
    try session.start(pollingInterval: nil)
    try session.capture(window: fixture.window)
    try check("foreground route requires a valid selected PID, foreground status and actions",
              !update(target: 0) && !update(selected: false) && !update(foreground: false) &&
              !update(actions: false) && installs == 0)
    for _ in 0..<10 { update() }
    let epoch = registration.generation
    print("TAP policy=listenOnly mouseMask=0x\(String(expected, radix: 16)) activeRegistrations=\(installs - removals) nativeInstalls=0")
    try check("one listen-only registration for the selected PID, exact nine mouse types",
              valid && installs == 1 && removals == 0 && registration.pid == pid)
    try check("only the registered target PID can pass",
              registration.accepts(targetPID: Int64(pid), generation: epoch) &&
              !registration.accepts(targetPID: 0, generation: epoch) &&
              !registration.accepts(targetPID: Int64(pid) + 1, generation: epoch))
    session.pause()
    try check("pause removes the registration once", registration.pid == nil && removals == 1)
    session.resume()
    update()
    try check("same PID after resume rejects callbacks queued by the old registration",
              !registration.accepts(targetPID: Int64(pid), generation: epoch) &&
              registration.accepts(targetPID: Int64(pid), generation: registration.generation))
    try session.capture(window: other.window)
    try check("window change invalidates queued work and the old registration", removals == 2 && registration.pid == nil)
    update()
    try session.capture(window: other.window, isFrontmost: false)
    try check("foreground exit removes the registration", removals == 3 && registration.pid == nil)
    try session.capture(window: other.window)
    update()
    state = CapturePermissions(accessibilityTrusted: false, secureInput: false)
    try session.capture(window: other.window)
    try check("revocation removes and prevents reinstall", removals == 4 && registration.pid == nil && !update())
    state = CapturePermissions(accessibilityTrusted: true, secureInput: false)
    try session.capture(window: other.window)
    update()
    state = CapturePermissions(accessibilityTrusted: true, secureInput: true)
    try session.capture(window: other.window)
    try check("secure input removes and prevents reinstall", removals == 5 && registration.pid == nil && !update())
    state = CapturePermissions(accessibilityTrusted: true, secureInput: nil)
    try check("unknown secure input also fails closed", !update())
    state = CapturePermissions(accessibilityTrusted: true, secureInput: false)
    try session.capture(window: other.window)
    let failed = registration.update(pid: pid, selected: true, frontmost: true, actions: true,
                                     permissions: state) { _, _, _ in nil }
    try check("failed installation leaves no active registration and permits a later retry",
              !failed && registration.pid == nil && update())
    try session.stop()
    try session.stop()
    try check("stop releases exactly once, no activity was manufactured",
              valid && installs == 6 && removals == installs && registration.pid == nil &&
              !sink.events.contains { $0.kind.hasPrefix("mouse.") } && sink.suppressed.isEmpty)
    var mask: CGEventMask = 0
    func inactive(_ selected: Bool, _ front: Bool) -> Bool {
        registration.update(pid: pid, selected: selected, frontmost: front, inactive: true, actions: true,
                            permissions: state) { requested, options, value in
            guard options == .listenOnly, requested == pid else { return nil }
            mask = value
            return {}
        }
    }
    try check("inactive and foreground registrations are mutually exclusive and selection is mandatory",
              !inactive(false, false) && !inactive(true, true) && mask == 0)
    let clicks: [CGEventType] = [.leftMouseDown, .leftMouseUp, .leftMouseDragged,
                                 .otherMouseDown, .otherMouseUp, .otherMouseDragged]
    try check("inactive PID has only the six passive mouse click and cancellation signals",
              inactive(true, false) && mask == clicks.reduce(0) { $0 | CGEventMask(1) << $1.rawValue })
    registration.stop()
}

/// Algebraic gesture outcomes only, with opaque labels in place of AX handles.
/// Spec: capture.md 记录项
private func resolutionChecks() throws {
    typealias Stroke = MouseStroke<String>
    let right = Stroke(button: .right, flags: [], element: "A", point: .zero, time: 1)
    let bounds = CGRect(x: 1, y: 1, width: 20, height: 20)
    var pressed: Stroke? = right
    let fallback = right.released(button: .right, over: "A", count: 1)
    let menu = right.menuOpened(bounds: bounds, at: 1.1)
    try check("AX-confirmed menu consumes the press before release",
              Stroke.consume(menu, from: &pressed)?.1 == .contextMenu("A") &&
              Stroke.consume(fallback, from: &pressed) == nil)
    pressed = right
    try check("right release without a popup consumes exactly one context action",
              Stroke.consume(fallback, from: &pressed)?.1 == .contextMenu("A") &&
              Stroke.consume(fallback, from: &pressed) == nil && Stroke.consume(menu, from: &pressed) == nil)
    var drag = right
    drag.dragged(to: CGPoint(x: 10, y: 10))
    pressed = drag
    let outcome = drag.released(button: .right, over: "B", count: 0)
    try check("drag needs both endpoints and excludes a menu or subsequent click",
              drag.menuOpened(bounds: bounds, at: 1.1) == nil &&
              drag.released(button: .right, over: nil, count: 1) == nil &&
              Stroke.consume(outcome, from: &pressed)?.1 == .drag("A", "B") &&
              Stroke.consume(fallback, from: &pressed) == nil)
}

/// Mechanism: matching a window with its number.
@MainActor
private func geometryChecks() throws {
    let pid = getpid()
    let a = CGRect(x: 140, y: 160, width: 380, height: 260)
    let b = a.offsetBy(dx: 34, dy: 0)
    func info(_ number: Int, _ bounds: CGRect, owner: pid_t = getpid()) -> NSDictionary {
        [kCGWindowNumber as String: number, kCGWindowOwnerPID as String: owner,
         kCGWindowBounds as String: bounds.dictionaryRepresentation]
    }
    let windows = [info(41, a), info(42, b), info(43, b, owner: pid + 1)] as NSArray
    var waits: [TimeInterval] = []
    func verify(_ frames: [CGRect?], lists: [NSArray], reserved: CGWindowID? = nil,
                eligible: () -> Bool = { true }) -> CGWindowID? {
        waits.removeAll()
        var index = 0
        return stableWindowNumber(pid: pid, current: eligible, bounds: {
            defer { index += 1 }
            return frames[min(index, frames.count - 1)]
        }, windows: { lists[min(waits.count, lists.count - 1)] },
        available: { $0 != reserved }, wait: { waits.append($0) })
    }
    try check("stable same-PID geometry 34 points apart resolves immediately",
              verify([a], lists: [windows]) == 41 && waits.isEmpty &&
              verify([b], lists: [windows]) == 42 && waits.isEmpty)
    try check("AX moving across the Quartz query is retried before assigning an ID",
              verify([a, b, b, b], lists: [windows]) == 42 && waits.count == 1)
    try check("temporarily missing Quartz candidate recovers without relaxing geometry",
              verify([b], lists: [[], windows]) == 42 && waits.count == 1)
    try check("stale frame matching an already assigned neighbour cannot steal its ID",
              verify([a, a, b, b], lists: [windows], reserved: 41) == 42 && waits.count == 1 &&
              verify([a], lists: [windows], reserved: 41) == nil)
    try check("ambiguity fails immediately even if a later list would contain only one match",
              verify([b], lists: [[info(42, b), info(44, b)], windows]) == nil && waits.isEmpty)
    try check("persistent mismatch retries at most twice with 48 ms total scheduled wait",
              verify([b.offsetBy(dx: 2, dy: 0)], lists: [windows]) == nil && waits == [0.016, 0.032])
    var eligible = true
    let lost = stableWindowNumber(pid: pid, current: { eligible }, bounds: { b }, windows: {
        eligible = false
        return windows
    }, available: { _ in true }, wait: { _ in })
    try check("a unique match cannot survive lost eligibility", lost == nil)

    // Verify the actual reporting positions without sleeping or using
    // the desktop. In particular distinguish a failed review after a
    // unique match from a mismatch that consumed the retry budget.
    @MainActor func trace(_ expected: [WindowCheck], frames: [CGRect?] = [a], list: NSArray? = nil,
                          noList: Bool = false, refuse: Bool = false, stopAt: Int? = nil,
                          owner: pid_t = getpid()) throws {
        var reviews = 0, reads = 0, evidence = [WindowCheck]()
        let result = stableWindowNumber(pid: owner, current: {
            reviews += 1
            return reviews != stopAt
        }, bounds: {
            defer { reads += 1 }
            return frames[reads % frames.count]
        }, windows: { noList ? nil : (list ?? windows) }, available: { _ in !refuse },
           report: { evidence.append($0) }, wait: { _ in })
        try check("verification labels \(expected.map(\.rawValue).joined(separator: " "))",
                  result == nil && expected == evidence)
    }
    try trace([.numberInvalidPID], owner: 0)
    try trace([.currentInitial], stopAt: 1)
    try trace([.numberAttempt, .boundsFirstNil, .currentBeforeWait], frames: [nil], stopAt: 2)
    try trace([.numberAttempt, .boundsSecondNil, .currentAfterWait], frames: [a, nil], stopAt: 3)
    try trace([.numberAttempt, .matchUnique, .currentAfterProbe], stopAt: 2)
    try trace([.numberAttempt, .boundsInvalid, .currentBeforeWait], frames: [.zero], stopAt: 2)
    try trace([.numberAttempt, .boundsUnstable, .currentBeforeWait], frames: [a, b], stopAt: 2)
    try trace([.numberAttempt, .windowsNil, .currentBeforeWait], noList: true, stopAt: 2)
    try trace([.numberAttempt, .matchAmbiguous], list: [info(41, a), info(42, a)])
    try trace([.numberAttempt, .matchUnique, .matchRefused, .currentAfterWait], refuse: true, stopAt: 3)
    try trace([.numberAttempt, .matchMissing, .numberAttempt, .matchMissing,
               .numberAttempt, .matchMissing, .numberExhausted], list: [])
}
