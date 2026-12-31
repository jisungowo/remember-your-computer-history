import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

private struct Readback {
    var rows: [NSDictionary] = []
    var suppressed = 0
    var text = ""
    var kinds: [String] { rows.compactMap { $0["kind"] as? String } }
}

/// Exercise the real sink and verify both files, even across a segment edge.
/// Helper
@MainActor
private func archive(appID: String = bundle, content: Bool = true, exclude: [String] = [],
                     _ body: (CaptureSession) throws -> Void) throws -> Readback {
    var template = Array("/tmp/test-C-scope.XXXXXX".utf8CString)
    guard mkdtemp(&template) != nil else { throw Failed(label: "create private scope store") }
    let root = URL(fileURLWithPath: String(cString: template), isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try SegmentStore(root: root)
    let config = CaptureConfiguration(bundleIdentifiers: [appID], recordContent: content, recordActions: true,
                                      excludedWindowTitlePatterns: exclude)
    let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: appID) {
        CapturePermissions(accessibilityTrusted: true, secureInput: false)
    })
    try session.start(pollingInterval: nil)
    try body(session)
    try session.stop()
    try store.close(at: Date())
    guard try SegmentVerifier.verify(root: root).ok else { throw Failed(label: "scope segment verification") }
    var result = Readback()
    let dirs = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
    for dir in dirs.sorted(by: { $0.path < $1.path }) {
        let data = try Data(contentsOf: dir.appendingPathComponent("events.jsonl"))
        let metadata = try Data(contentsOf: dir.appendingPathComponent("metadata.json"))
        result.text += String(decoding: data + metadata, as: UTF8.self)
        guard let fields = try JSONSerialization.jsonObject(with: metadata) as? NSDictionary,
              let count = fields["suppressedEventCount"] as? Int else { throw Failed(label: "scope suppression count") }
        result.suppressed += count
        for line in data.split(separator: 10) {
            guard let row = try JSONSerialization.jsonObject(with: Data(line)) as? NSDictionary else {
                throw Failed(label: "scope event readback")
            }
            result.rows.append(row)
        }
    }
    guard result.suppressed == session.status.suppressedEventCount, result.rows.count == session.status.eventCount
    else { throw Failed(label: "scope store and capture counts disagree") }
    return result
}

private final class TitleWindow: NSWindow {
    var noValue = false
    var noAttribute = false
    var titleProbe: (() -> String)?
    override func accessibilityTitle() -> String? { noValue ? nil : titleProbe?() ?? title }
    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        if noAttribute && selector == #selector(NSAccessibilityProtocol.accessibilityTitle) { return false }
        return super.isAccessibilitySelectorAllowed(selector)
    }
}

/// Spec: capture.md 不记什么
@MainActor
private func titleChecks(_ app: FixtureApplication) throws {
    let window = TitleWindow(contentRect: NSRect(x: 0, y: 0, width: 220, height: 160),
                             styleMask: .borderless, backing: .buffered, defer: false)
    let text = ProbeView(frame: NSRect(x: 0, y: 0, width: 120, height: 40))
    text.string = "scope-text-body"
    window.contentView?.addSubview(text)
    window.setAccessibilitySubrole(.standardWindow)
    app.fixtureWindow = window
    app.fixtureFocus = text
    app.setAccessibilityWindows([window])
    var raw: CFTypeRef?
    let server = AXUIElementCreateApplication(getpid())
    guard AXUIElementCopyAttributeValue(server, kAXFocusedWindowAttribute as CFString, &raw) == .success,
          let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw Failed(label: "own title window") }
    let handle = raw as! AXUIElement
    @MainActor func accepted(_ label: String, evidence: Bool) throws {
        let saved = try archive { try $0.captureOwnAX(window: window) }
        try check(label, evidence && saved.kinds == ["session.started", "local.interface_snapshot", "session.ended"] &&
                  saved.suppressed == 0 && saved.rows[1].value(forKeyPath: "window.windowID") is NSNumber &&
                  saved.rows[1].value(forKeyPath: "window.title") == nil &&
                  saved.rows[1].value(forKeyPath: "ax.mode") as? String == "fullTree" &&
                  (saved.rows[1].value(forKeyPath: "ax.text") as? String)?.contains(text.string) == true)
    }
    @MainActor func blocked(_ label: String, id: String = bundle, exclude: [String] = []) throws {
        let before = text.reads
        let saved = try archive(appID: id, exclude: exclude) { try $0.captureOwnAX(window: window) }
        try check(label, saved.kinds == ["session.started", "session.ended"] && saved.suppressed == 1 &&
                  text.reads == before && !saved.text.contains(text.string) &&
                  (window.title.isEmpty || !saved.text.contains(window.title)))
    }
    var value: CFTypeRef?, names: CFArray?
    window.title = ""
    let title = kAXTitleAttribute as CFString
    try accepted("empty AXTitle records a full tree without window.title",
                 evidence: AXUIElementCopyAttributeValue(handle, title, &value) == .success && value as? String == "")
    window.noValue = true
    try accepted("AXTitle with no value records a full tree without window.title",
                 evidence: AXUIElementCopyAttributeValue(handle, title, &value) == .noValue)
    window.noAttribute = true
    try accepted("AXTitle absent from AX attribute names records a full tree without window.title",
                 evidence: AXUIElementCopyAttributeNames(handle, &names) == .success &&
                    (names as? [String])?.contains(kAXTitleAttribute) == false)
    try blocked("empty-title exclusion applies even without an advertised title", exclude: ["^$"])
    window.noAttribute = false
    window.noValue = false
    window.title = "Private Browsing"
    try blocked("private title suppresses before values")
    window.title = "Blocked-42"
    try blocked("excluded title suppresses before values", exclude: ["^blocked-"])
    window.title = ""
    let secure = NSSecureTextField(frame: .zero)
    window.contentView?.addSubview(secure)
    try blocked("untitled window with a secure sibling suppresses before values")
    secure.removeFromSuperview()
    try blocked("synthetic browser identity without a title fails closed", id: "com.apple.Safari")
    var reads = 0
    window.titleProbe = {
        reads += 1
        return reads == 2 ? "Private Window" : ""
    }
    let unstable = try archive { try $0.captureOwnAX(window: window) }
    window.titleProbe = nil
    try check("private title exposed only by the AX tree cannot enter the archive",
              reads >= 2 && unstable.suppressed == 1 && !unstable.text.contains("Private Window") &&
              unstable.kinds == ["session.started", "session.ended"])
    let web = NSView()
    web.setAccessibilityElement(true)
    web.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXWebArea"))
    window.contentView?.addSubview(web)
    try blocked("untitled AXWebArea in an unknown host fails closed")
    try check("title fixture stayed hidden and inactive", !window.isVisible && !window.isKeyWindow && !app.isActive)
}

/// Spec: capture.md 记录项, 能找回源头的线索, 不记什么
@MainActor
private func dragChecks(_ app: FixtureApplication, source a: Fixture) throws {
    let b = Fixture("Drop scope", deferCreation: false)
    a.window.title = "Lift scope"
    a.button.title = "Lift button"
    b.button.title = "Drop button"
    b.text.string = "drop-tree-only"
    a.window.setAccessibilityDocument("https://example.invalid/lift?omit-this")
    b.window.setAccessibilityDocument("https://example.invalid/drop#omit-this")
    func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.04)) }
    @MainActor func focus(_ item: Fixture) {
        app.fixtureWindow = item.window
        app.fixtureFocus = item.text
    }
    focus(a)
    app.setAccessibilityWindows([a.window, b.window])
    defer {
        app.fixtureHit = nil
        app.setAccessibilityWindows([a.window])
        focus(a)
    }
    let point = CGPoint(x: 30, y: 0)
    @MainActor func drag(_ session: CaptureSession, downID: Int64 = 0, upID: Int64 = 0, pressCount: Int64 = 1,
                         beforeUp: () -> Void = {}) throws {
        let tap = try session.watchOwnMouse(window: a.window)
        app.fixtureHit = a.button.cell
        let down = try mouseValue(.leftMouseDown, count: pressCount)
        down.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: downID)
        tap.event(.leftMouseDown, down)
        tap.event(.leftMouseDragged, try mouseValue(.leftMouseDragged, at: point))
        drain()
        beforeUp()
        app.fixtureHit = b.button.cell
        let up = try mouseValue(.leftMouseUp, at: point)
        up.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: upID)
        tap.event(.leftMouseUp, up)
        drain()
    }
    let saved = try archive { session in
        try session.captureOwnAX(window: a.window)
        try drag(session)
        try check("two own-PID AX hits produce one drag append and no click",
                  session.mouseRegistration.counts[.drag] == 1 && session.mouseRegistration.counts[.written] == 1 &&
                  session.mouseRegistration.counts[.click] == nil && b.text.reads == 0)
        focus(b)
        try session.captureOwnAX(window: b.window)
        focus(a)
    }
    try check("SegmentVerifier and JSONL confirm A, drag, then B without a spurious window change",
              saved.suppressed == 0 && saved.kinds == ["session.started", "local.interface_snapshot", "mouse.drag",
                                                       "window.changed", "session.ended"])
    let first = saved.rows[1], row = saved.rows[2], last = saved.rows[3]
    let expectedApp: NSDictionary = ["bundleIdentifier": bundle, "processIdentifier": getpid(), "name": "Synthetic"]
    try check("both endpoint apps match the controlled process",
              row["app"] as? NSDictionary == expectedApp &&
              row.value(forKeyPath: "mouse.origin.app") as? NSDictionary == expectedApp &&
              row.value(forKeyPath: "mouse.destination.app") as? NSDictionary == expectedApp)
    let source = first["window"] as? NSDictionary, target = last["window"] as? NSDictionary
    try check("each endpoint window matches its independent focused observation",
              source?["title"] as? String == a.window.title && target?["title"] as? String == b.window.title &&
              source?["windowID"] is NSNumber && target?["windowID"] is NSNumber &&
              source?["windowID"] as? NSNumber != target?["windowID"] as? NSNumber &&
              row.value(forKeyPath: "mouse.origin.window") as? NSDictionary == source &&
              row.value(forKeyPath: "mouse.destination.window") as? NSDictionary == target)
    try check("each document URL is independently resolved",
              (source?["url"] as? String)?.hasPrefix("https://example.invalid/lift") == true &&
              (target?["url"] as? String)?.hasPrefix("https://example.invalid/drop") == true)
    try check("origin and destination keep their own AXButton titles and omit mouse.target",
              row.value(forKeyPath: "mouse.origin.element.role") as? String == "AXButton" &&
              row.value(forKeyPath: "mouse.destination.element.role") as? String == "AXButton" &&
              row.value(forKeyPath: "mouse.origin.element.title") as? String == a.button.title &&
              row.value(forKeyPath: "mouse.destination.element.title") as? String == b.button.title &&
              row.value(forKeyPath: "mouse.target") == nil)
    try check("cross-window drag omits the ordinary one-press count", row.value(forKeyPath: "mouse.clickCount") == nil)
    let tree = row.value(forKeyPath: "ax.text") as? String ?? ""
    try check("drag AX stays scoped to A while the next full tree belongs to B",
              row["window"] as? NSDictionary == source && !tree.contains(b.text.string) &&
              (tree == "no_change" || (row.value(forKeyPath: "ax.mode") as? String == "fullTree" && tree.contains(a.text.string))) &&
              last.value(forKeyPath: "ax.mode") as? String == "fullTree" &&
              (last.value(forKeyPath: "ax.text") as? String)?.contains(b.text.string) == true)

    let downID = Int64(max(0, a.window.windowNumber)), upID = Int64(max(0, b.window.windowNumber))
    let redacted = try archive(content: false) { session in
        b.window.title = a.window.title
        focus(b)
        try session.captureOwnAX(window: b.window)
        focus(a)
        try session.captureOwnAX(window: a.window)
        try drag(session, downID: downID, upID: upID, pressCount: 0)
    }
    guard redacted.kinds == ["session.started", "local.interface_snapshot", "window.changed", "mouse.drag", "session.ended"],
          let startID = redacted.rows[3].value(forKeyPath: "mouse.origin.window.windowID") as? Int64,
          let endID = redacted.rows[3].value(forKeyPath: "mouse.destination.window.windowID") as? Int64 else {
        throw Failed(label: "missing redacted drag")
    }
    try check("cross-window drag preserves an explicitly observed zero press count",
              redacted.rows[3].value(forKeyPath: "mouse.clickCount") as? Int == 0)
    try check("equal titles keep distinct window IDs with content off and no leaked labels",
              startID != endID && startID == redacted.rows[2].value(forKeyPath: "window.windowID") as? Int64 &&
              endID == redacted.rows[1].value(forKeyPath: "window.windowID") as? Int64 &&
              (downID == 0 || downID == startID) && (upID == 0 || upID == endID) &&
              ![a.window.title, a.button.title, b.button.title, a.text.string, b.text.string, "example.invalid"]
                .contains(where: redacted.text.contains))
    b.window.title = ""
    let unnamed = try archive { session in
        try session.captureOwnAX(window: a.window)
        try drag(session)
    }
    try check("untitled destination omits only its own title",
              unnamed.kinds.contains("mouse.drag") &&
              unnamed.rows[2].value(forKeyPath: "mouse.origin.window.title") as? String == a.window.title &&
              unnamed.rows[2].value(forKeyPath: "mouse.destination.window.title") == nil)

    let secure = NSSecureTextField(frame: .zero)
    @MainActor func rejected(_ label: String, down: Int64 = 0, up: Int64 = 0, late: Bool = false, left: Bool = false,
                             prepare: () -> Void) throws {
        a.window.title = "Lift scope"
        b.window.title = "Drop scope"
        let before = b.text.reads
        var sourceReads = 0
        let result = try archive(exclude: ["^Drop denied$"]) { session in
            try session.captureOwnAX(window: a.window)
            sourceReads = a.text.reads
            try drag(session, downID: down, upID: up, beforeUp: prepare)
        }
        try check(label, result.kinds == ["session.started", "local.interface_snapshot"] + (left ? ["local.front_ended"] : []) + ["session.ended"] &&
                  result.suppressed == 1 && b.text.reads == before && (a.text.reads > sourceReads) == late &&
                  !result.text.contains(b.button.title) && !result.text.contains(b.text.string))
        secure.removeFromSuperview()
        a.text.onRead = nil
        app.setAccessibilityWindows([a.window, b.window])
    }
    try rejected("private destination blocks the whole drag before values") { b.window.title = "Incognito" }
    try rejected("excluded destination blocks the whole drag before values") { b.window.title = "Drop denied" }
    try rejected("private origin at release blocks the whole drag before values", left: true) { a.window.title = "Private Browsing" }
    try rejected("secure destination sibling blocks both endpoints before values") { b.window.contentView?.addSubview(secure) }
    try rejected("secure origin sibling blocks both endpoints before values") { a.window.contentView?.addSubview(secure) }
    try rejected("a missing destination in AXWindows cannot reuse a previous owner") { app.setAccessibilityWindows([a.window]) }
    let group = NSView()
    group.setAccessibilityElement(true)
    group.setAccessibilityRole(.group)
    guard let cell = a.button.cell else { throw Failed(label: "missing origin cell") }
    group.setAccessibilityChildren([cell])
    try rejected("a child shared between the two window trees cannot bypass ownership") {
        b.window.contentView?.addSubview(group)
    }
    group.removeFromSuperview()
    try rejected("a conflicting down window rejects the drag", down: downID + 1) {}
    try rejected("a conflicting up window rejects the drag", up: upID + 1) {}
    try rejected("destination title change during the source read cancels publication", late: true) {
        a.text.onRead = { b.window.title = "Private Browsing" }
    }
    try rejected("moving the destination control to A before publication cancels the drag", late: true) {
        a.text.onRead = { a.window.contentView?.addSubview(b.button) }
    }
    b.window.contentView?.addSubview(b.button)

    b.window.title = "Drop scope"
    let privatePress = try archive { session in
        try session.captureOwnAX(window: a.window)
        a.window.title = "Private Browsing"
        try drag(session) { a.window.title = "Lift scope" }
    }
    try check("a private press stays suppressed after the title changes",
              privatePress.suppressed == 1 && privatePress.kinds == ["session.started", "local.interface_snapshot", "session.ended"])

    let foreign = try archive { session in
        try session.captureOwnAX(window: a.window)
        let tap = try session.watchOwnMouse(window: a.window)
        let other = Int64(getpid()) + 1 // inert field only, never a process lookup
        app.fixtureHit = a.button.cell
        tap.event(.leftMouseDown, try mouseValue(.leftMouseDown))
        tap.event(.leftMouseDragged, try mouseValue(.leftMouseDragged, at: point))
        drain()
        let mismatched = try mouseValue(.leftMouseUp, at: point)
        mismatched.setIntegerValueField(.mouseEventNumber, value: 97)
        let hits = app.hits
        tap.event(.leftMouseUp, mismatched)
        drain()
        try check("different down and up event numbers cannot form a drag",
                  app.hits == hits && session.mouseRegistration.counts[.invalid] == 1)
        for queued in [false, true] {
            app.fixtureHit = a.button.cell
            tap.event(.leftMouseDown, try mouseValue(.leftMouseDown))
            tap.event(.leftMouseDragged, try mouseValue(.leftMouseDragged, at: point))
            if !queued { drain() }
            let before = app.hits
            app.fixtureHit = b.button.cell
            tap.event(.leftMouseUp, try mouseValue(.leftMouseUp, pid: other, at: point))
            tap.event(.leftMouseUp, try mouseValue(.leftMouseUp, at: point))
            drain()
            try check(queued ? "foreign PID invalidates queued down and move before AX" :
                          "foreign PID cancels the press before any destination AX hit", app.hits == before)
        }
        try check("both foreign releases rejected before recognition",
                  session.mouseRegistration.counts[.pidRejected] == 2 && session.mouseRegistration.counts[.drag] == nil)
    }
    try check("no foreign endpoint data or partial drag in either segment file",
              foreign.kinds == ["session.started", "local.interface_snapshot", "session.ended"] && foreign.suppressed == 0 &&
              !foreign.text.contains(b.button.title) && !foreign.text.contains(b.text.string))
    try check("both drag windows remained hidden and inactive",
              !a.window.isVisible && !b.window.isVisible && !app.isActive && app.keyWindow == nil)
}

/// Helper
@MainActor
func selfScopeChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { source in
        try titleChecks(app)
        try dragChecks(app, source: source)
    }
}
