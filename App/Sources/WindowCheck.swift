import AppKit
import ApplicationServices
import RecorderCapture

/// Why a window cannot be read. Prints roles, error codes and counts only,
/// never a title, value or other recorded text.
///
///     open -n -g -W --stdout REPORT "Mac History.app" --args --check-window BUNDLE_ID
/// Mechanism: a look at real windows, run by hand.
@MainActor
func windowCheck(_ bundle: String) {
    guard AXIsProcessTrusted() else { print("no accessibility permission"); return }
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first else { print("not running"); return }
    func pid(_ element: AXUIElement) -> pid_t {
        var value: pid_t = 0
        return AXUIElementGetPid(element, &value) == .success ? value : -1
    }
    func owner(_ element: AXUIElement) -> String {
        let id = pid(element)
        return id == app.processIdentifier ? "own" : NSRunningApplication(processIdentifier: id)?.bundleIdentifier ?? "pid without app"
    }
    var errors: [String: Int] = [:], facts: [String: Int] = [:]
    func read(_ element: AXUIElement, _ names: [String], at role: String? = nil) -> [String: AnyObject] {
        AXUIElementSetMessagingTimeout(element, 0.5)
        var raw: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &raw)
        guard status == .success, let values = raw as? [AnyObject] else {
            errors["\(role ?? "?") whole read \(status.rawValue)", default: 0] += 1
            return [:]
        }
        var result: [String: AnyObject] = [:]
        for (name, value) in zip(names, values) where !(value is NSNull) {
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError {
                var code: Int32 = 0
                AXValueGetValue(value as! AXValue, .axError, &code)
                if code != AXError.noValue.rawValue, code != AXError.attributeUnsupported.rawValue {
                    errors["\(role ?? "?") \(name) \(code)", default: 0] += 1
                }
                continue
            }
            result[name] = value
        }
        return result
    }
    func element(_ value: AnyObject?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }
    let root = AXUIElementCreateApplication(app.processIdentifier)
    let front = read(root, [kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute, kAXFrontmostAttribute, kAXWindowsAttribute], at: "application")
    let windows = front[kAXWindowsAttribute] as? [AXUIElement] ?? []
    print("windows", windows.count, "focused window", element(front[kAXFocusedWindowAttribute]) != nil)
    guard let window = element(front[kAXFocusedWindowAttribute]) ?? windows.first else { return }
    if let focus = element(front[kAXFocusedUIElementAttribute]) {
        let info = read(focus, [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute], at: "focus")
        let home = element(info[kAXWindowAttribute])
        print("focus", info[kAXRoleAttribute] as? String ?? "-", "process", owner(focus),
              "window", home == nil ? "none" : home == window ? "same" : "other " + (read(home!, [kAXRoleAttribute])[kAXRoleAttribute] as? String ?? "-"))
    }
    let scope = CaptureConfiguration(bundleIdentifiers: [], recordContent: true, everyApplication: true,
                                     compactTrees: true, labelsPasswordFields: true, skipsUnreadableParts: true)
    print("reading", readingCheck(pid: app.processIdentifier, bundle: bundle, configuration: scope))
    var queue = [(window, "")], seen = 0
    let end = Date().addingTimeInterval(20)
    while !queue.isEmpty, seen < 4000, Date() < end {
        let (node, parent) = queue.removeFirst()
        seen += 1
        let info = read(node, [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute, kAXChildrenAttribute], at: "child of " + parent)
        let role = info[kAXRoleAttribute] as? String ?? "no role"
        let home = element(info[kAXWindowAttribute])
        facts["process " + owner(node), default: 0] += 1
        if owner(node) != "own" { facts["foreign \(owner(node)) \(role) under \(parent)", default: 0] += 1 }
        if node != window, home != window {
            let other = home.map { read($0, [kAXRoleAttribute])[kAXRoleAttribute] as? String ?? "-" }
            facts["window " + (other.map { "other " + $0 } ?? "none") + " at \(role) under \(parent)", default: 0] += 1
        }
        if role == "no role" { facts["no role under " + parent, default: 0] += 1 }
        if role == kAXWindowRole, node != window { facts["nested window", default: 0] += 1 }
        _ = read(node, [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXIdentifierAttribute,
                        kAXPlaceholderValueAttribute, kAXHelpAttribute, kAXEnabledAttribute], at: role)
        for child in info[kAXChildrenAttribute] as? [AXUIElement] ?? [] { queue.append((child, role)) }
    }
    print("elements", seen)
    for (name, count) in facts.sorted(by: { $0.value > $1.value }).prefix(40) { print(" ", count, name) }
    print("errors")
    for (name, count) in errors.sorted(by: { $0.value > $1.value }).prefix(40) { print(" ", count, name) }
}
