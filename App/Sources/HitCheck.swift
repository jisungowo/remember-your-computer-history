import AppKit
import ApplicationServices
import RecorderCapture

/// Whether asking what lies under a point finds the control drawn there.
/// Prints roles and counts only, never a name, value or position.
///
///     open -n -g -W --stdout REPORT "Mac History.app" --args --check-hits BUNDLE_ID
/// Mechanism: a look at real windows, run by hand.
@MainActor
func hitCheck(_ bundle: String) {
    guard AXIsProcessTrusted() else { print("no accessibility permission"); return }
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { print("not running"); return }
    func value(_ element: AXUIElement, _ name: String) -> AnyObject? {
        AXUIElementSetMessagingTimeout(element, 0.5)
        var raw: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success ? raw : nil
    }
    func element(_ value: AnyObject?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    func frame(_ element: AXUIElement) -> CGRect? {
        guard let place = value(element, kAXPositionAttribute), let extent = value(element, kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(place as! AXValue, .cgPoint, &point), AXValueGetValue(extent as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }
    let root = AXUIElementCreateApplication(app.processIdentifier), everywhere = AXUIElementCreateSystemWide()
    guard let window = element(value(root, kAXFocusedWindowAttribute)) ?? (value(root, kAXWindowsAttribute) as? [AXUIElement])?.first,
          let bounds = frame(window) else { print("no window"); return }
    let controls: Set = ["AXButton", "AXLink", "AXRadioButton", "AXCheckBox", "AXPopUpButton", "AXCell", "AXHeading", "AXMenuItem"]
    var queue = [window], seen = 0, found: [(AXUIElement, String, CGPoint)] = []
    let end = Date().addingTimeInterval(20)
    while !queue.isEmpty, seen < 6000, found.count < 60, Date() < end {
        let node = queue.removeFirst()
        seen += 1
        if let role = value(node, kAXRoleAttribute) as? String, controls.contains(role), let box = frame(node),
           box.width > 8, box.height > 8, bounds.contains(CGPoint(x: box.midX, y: box.midY)) {
            found.append((node, role, CGPoint(x: box.midX, y: box.midY)))
        }
        queue += value(node, kAXChildrenAttribute) as? [AXUIElement] ?? []
    }
    print("elements", seen, "controls", found.count, "front", app.isActive)
    func hit(_ from: AXUIElement, _ point: CGPoint) -> AXUIElement? {
        var raw: AXUIElement?
        return AXUIElementCopyElementAtPosition(from, Float(point.x), Float(point.y), &raw) == .success ? raw : nil
    }
    func verdict(_ hit: AXUIElement?, _ wanted: AXUIElement) -> String {
        guard var node = hit else { return "nothing" }
        var owner: pid_t = 0
        guard AXUIElementGetPid(node, &owner) == .success, owner == app.processIdentifier else { return "another application" }
        if node == wanted { return "exact" }
        for depth in 1...6 {
            guard let parent = element(value(node, kAXParentAttribute)) else { break }
            if parent == wanted { return "inside, \(depth) up" }
            node = parent
        }
        return "elsewhere " + (value(hit!, kAXRoleAttribute) as? String ?? "-")
    }
    var results: [String: [String: Int]] = [:]
    var paths: [String: Int] = [:]
    var longest = Duration.zero, total = Duration.zero
    let scope = CaptureConfiguration(bundleIdentifiers: [], recordContent: true, everyApplication: true, compactTrees: true,
                                     labelsPasswordFields: true, skipsUnreadableParts: true, settlesBursts: true)
    for (control, role, point) in found.shuffled() {
        results["1 first", default: [:]][verdict(hit(root, point), control), default: 0] += 1
        results["2 at once again", default: [:]][verdict(hit(root, point), control), default: 0] += 1
        usleep(40_000)
        results["3 after 40 ms", default: [:]][verdict(hit(root, point), control), default: 0] += 1
        results["4 system wide", default: [:]][verdict(hit(everywhere, point), control), default: 0] += 1
        // A third point of view, as a press is recorded. Elsewhere first, so
        // that the answer above is not simply repeated.
        _ = hit(root, CGPoint(x: bounds.midX, y: bounds.minY + 4))
        usleep(150_000)
        let began = ContinuousClock.now
        let pin = pressCheck(pid: app.processIdentifier, bundle: bundle, point: point, configuration: scope)
        let spent = ContinuousClock.now - began
        longest = max(longest, spent)
        total += spent
        if let pin, pin.element != control, pin.role != role {
            func chain(_ start: AXUIElement) -> String {
                var names: [String] = [], node = start
                for _ in 0..<9 {
                    let box = frame(node)
                    names.append((value(node, kAXRoleAttribute) as? String ?? "-") + (box.map { $0.contains(point) ? "" : "(beside)" } ?? "(no frame)") +
                        "\((value(node, kAXChildrenAttribute) as? [AXUIElement])?.count ?? 0)")
                    guard let parent = element(value(node, kAXParentAttribute)) else { break }
                    node = parent
                }
                return names.joined(separator: " < ")
            }
            paths[chain(pin.element) + "\n        wanted " + chain(control), default: 0] += 1
        }
        let kind = pin.map { $0.element == control ? "exact" : "\(role) read as \($0.role)" } ?? "nothing"
        results["5 as recorded", default: [:]][kind + (pin?.named == true ? " named" : ""), default: 0] += 1
    }
    print("recorded reading, mean", total / max(found.count, 1), "longest", longest)
    for (name, counts) in results.sorted(by: { $0.key < $1.key }) {
        print(name)
        for (what, count) in counts.sorted(by: { $0.value > $1.value }) { print("  ", count, what) }
    }
    for (path, count) in paths.sorted(by: { $0.value > $1.value }).prefix(6) { print("  ", count, "read", path) }
}

/// Whether one click carries the same time stamp on its way to every
/// application and at the application itself. Prints counts only.
///
///     open -n -g -W --stdout REPORT "Mac History.app" --args --check-taps SECONDS
/// Mechanism: a look at real windows, run by hand.
@MainActor
func tapCheck(_ seconds: Double) {
    final class Log {
        var all: [UInt64: (pointer: Int64, handler: Int64, target: Int64)] = [:]
        var own: [(stamp: UInt64, pid: pid_t)] = []
        // The window that handles the press, by its own application, and the
        // front window of the process the session names at that point.
        var handlers: [UInt64: Int64] = [:]
        var owners: [UInt64: pid_t] = [:]
        var guesses: [UInt64: Int64] = [:]
        // Further opinions on who receives it: the first ordinary window at
        // the point, the element there, and the application in front.
        var others: [UInt64: (window: pid_t, element: pid_t, front: pid_t)] = [:]
        /// Helper
        static func windows(_ options: CGWindowListOption, _ id: CGWindowID = kCGNullWindowID) -> [[String: Any]] {
            CGWindowListCopyWindowInfo(options, id) as? [[String: Any]] ?? []
        }
    }
    let log = Log()
    let mask: CGEventMask = [CGEventType.leftMouseDown, .rightMouseDown].reduce(0) { $0 | (CGEventMask(1) << $1.rawValue) }
    let session = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask,
                                    callback: { _, _, event, context in
        let log = Unmanaged<Log>.fromOpaque(context!).takeUnretainedValue()
        let target = event.getIntegerValueField(.eventTargetUnixProcessID)
        log.all[event.timestamp] = (event.getIntegerValueField(.mouseEventWindowUnderMousePointer),
                                    event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent), target)
        log.guesses[event.timestamp] = Log.windows([.optionOnScreenOnly]).first {
            guard $0[kCGWindowOwnerPID as String] as? Int64 == target, let box = $0[kCGWindowBounds as String] as? NSDictionary else { return false }
            return CGRect(dictionaryRepresentation: box)?.contains(event.location) == true
        }?[kCGWindowNumber as String] as? Int64
        let top = Log.windows([.optionOnScreenOnly]).first {
            guard $0[kCGWindowLayer as String] as? Int == 0, let box = $0[kCGWindowBounds as String] as? NSDictionary else { return false }
            return CGRect(dictionaryRepresentation: box)?.contains(event.location) == true
        }?[kCGWindowOwnerPID as String] as? pid_t
        var found: AXUIElement?, holder: pid_t = 0
        let root = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(root, 0.2)
        if AXUIElementCopyElementAtPosition(root, Float(event.location.x), Float(event.location.y), &found) == .success, let found {
            AXUIElementGetPid(found, &holder)
        }
        log.others[event.timestamp] = (top ?? 0, holder, NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0)
        return Unmanaged.passUnretained(event)
    }, userInfo: Unmanaged.passUnretained(log).toOpaque())
    guard let session else { print("no session port"); return }
    var ports = [session]
    for app in NSWorkspace.shared.runningApplications where app.processIdentifier > 0 {
        if let port = CGEvent.tapCreateForPid(pid: app.processIdentifier, place: .tailAppendEventTap, options: .listenOnly,
                                              eventsOfInterest: mask, callback: { _, _, event, context in
            let log = Unmanaged<Log>.fromOpaque(context!).takeUnretainedValue()
            log.own.append((event.timestamp, pid_t(event.getIntegerValueField(.eventTargetUnixProcessID))))
            let window = event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent)
            if window > 0, let id = CGWindowID(exactly: window) {
                log.handlers[event.timestamp] = window
                log.owners[event.timestamp] = Log.windows([.optionIncludingWindow], id).first?[kCGWindowOwnerPID as String] as? pid_t
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(log).toOpaque()) { ports.append(port) }
    }
    for port in ports { CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes) }
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    let stamps = Set(log.own.map(\.stamp))
    print("presses in the session", log.all.count, "at applications", stamps.count, "copies", log.own.count)
    print("same stamp", stamps.intersection(log.all.keys).count, "only session", log.all.keys.filter { !stamps.contains($0) }.count,
          "only application", stamps.subtracting(log.all.keys).count)
    print("pointer window missing", log.all.values.filter { $0.pointer == 0 }.count, "handler missing", log.all.values.filter { $0.handler == 0 }.count,
          "target known in session", log.all.values.filter { $0.target > 0 }.count)
    var targets: [String: Int] = [:]
    for (stamp, press) in log.all {
        let name = NSRunningApplication(processIdentifier: pid_t(press.target))?.bundleIdentifier ?? "no bundle"
        let owner = log.owners[stamp].map { $0 == pid_t(press.target) ? "owns the handling window" : "another process handles it" } ?? "handler unknown"
        let window = log.handlers[stamp].map { $0 == log.guesses[stamp] ? "window found" : "window differs" } ?? "window unknown"
        func who(_ pid: pid_t?) -> String { pid.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier } ?? "?" }
        let more = ", element \(log.others[stamp]?.element == log.owners[stamp] ? "agrees" : who(log.others[stamp]?.element))" +
            (log.owners[stamp] == pid_t(press.target) ? "" : " [handler \(who(log.owners[stamp]))]")
        targets["\(name): \(owner), \(window)" + more, default: 0] += 1
    }
    for (what, count) in targets.sorted(by: { $0.value > $1.value }) { print("  ", count, what) }
}
