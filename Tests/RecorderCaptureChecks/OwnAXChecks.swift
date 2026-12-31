import AppKit
import ApplicationServices
import Foundation
import RecorderCapture
import RecorderStore

/// Spec: capture.md 记录项, 窗口里记多少
/// Mechanism: what an idle probe may read.
@MainActor
func ownAXChecks(_ app: FixtureApplication) throws -> [Event] {
    let fixture = Fixture("AX local window")
    let window = fixture.window, editor = fixture.text
    app.fixtureWindow = window
    app.fixtureFocus = editor
    app.setAccessibilityWindows([window])
    defer {
        app.fixtureWindow = nil
        app.fixtureFocus = nil
        app.setAccessibilityWindows(nil)
    }
    let state = CapturePermissions.current()
    try check("real non-prompting AX and secure-input queries available on main",
              state.secureInput != nil)
    guard state.secureInput == false else { throw Failed(label: "secure input active, self AX suppressed") }
    // Check the production permission gate without arming a timer or selecting,
    // enumerating or reading any other application.
    let markers = Sink()
    let system = CaptureSession(configuration: .init(bundleIdentifiers: []), sink: markers)
    try system.start(at: epoch, pollingInterval: nil)
    try check("system gate reports actual trust and a known secure-input state",
              system.status.permissions == state &&
              system.status.state == (state.accessibilityTrusted ? .running : .degraded) &&
              system.status.reason == (state.accessibilityTrusted ? nil : .accessibilityDenied))
    try system.poll(at: epoch)
    try system.stop(at: epoch)
    try check("empty system selection produces only session markers",
              markers.events.map(\.kind) == ["session.started", "session.ended"] && markers.suppressed.isEmpty)
    let sink = Sink(), session = local(sink)
    try session.start(at: epoch)
    try session.captureOwnAX(window: window, at: epoch)
    guard let label = NSAccessibility.Role.window.description(with: .standardWindow) else {
        throw Failed(label: "standard window role missing")
    }
    try check("AXUIElementCreateApplication(getpid()) reads hidden window and real controls",
              sink.last?.mode == "fullTree" && sink.last?.text?.hasPrefix("0 " + label + " AX local window") == true &&
              sink.last?.text?.contains("sample-v1") == true && sink.last?.text?.contains("Test button") == true &&
              sink.last?.body["app"]?["processIdentifier"] == .int(Int64(getpid())))
    editor.string = "AX update"
    let reads = editor.reads
    for _ in 0..<10 { try session.captureOwnAX(window: window, at: epoch) }
    try check("own AX idle probes neither read AXValue nor publish edits",
              sink.events.count == 2 && editor.reads == reads)
    editor.setSelectedRange(NSRange(location: 3, length: 6))
    try session.captureOwnAX(window: window, at: epoch)
    let selected = sink.last?.body["selection"]
    try check("system AX selection has raw target role, CFRange and no tree",
              sink.last?.kind == "selection.changed" && sink.last?.mode == nil &&
              selected?["target"]?["role"] == .string("AXTextArea") &&
              selected?["selectedText"] == .string("update") &&
              selected?["selectedRange"] == .object(["location": .int(3), "length": .int(6)]))
    try session.captureOwnAX(window: window, action: .click(), at: epoch)
    try check("system AX click includes pending changes since the last actual AX write",
              sink.last?.mode == "fullTree" && sink.last?.text?.contains("AX update") == true)
    try session.captureOwnAX(window: window, action: .click(), at: epoch)
    try check("system AX stable identity produces no_change", sink.last?.text == "no_change")
    let count = sink.events.count
    let password = NSSecureTextField(frame: NSRect(x: 0, y: 150, width: 210, height: 30))
    password.stringValue = "SYNTHETIC-AX-SECRET"
    window.contentView?.addSubview(password)
    try session.captureOwnAX(window: window, action: .click(), at: epoch)
    let leaked = try sink.contains("SYNTHETIC-AX-SECRET")
    try check("system AX secure sibling suppresses without event content",
              sink.events.count == count && sink.suppressed.count == 1 && !leaked)
    password.removeFromSuperview()
    try session.captureOwnAX(window: window, action: .click(), at: epoch)
    try check("system AX rebuilds after suppression", sink.last?.mode == "fullTree" &&
              sink.events.count == count + 1)
    window.title = "Private browsing"
    try session.captureOwnAX(window: window, action: .click(), at: epoch)
    try check("system AX suppresses private titles", sink.events.count == count + 2 && sink.last?.kind == "local.front_ended" && sink.suppressed.count == 2)
    window.title = "AX local window"
    let other = Fixture("AX local window")
    app.fixtureWindow = other.window
    app.fixtureFocus = other.text
    app.setAccessibilityWindows([window, other.window])
    try session.captureOwnAX(window: other.window, at: epoch)
    try check("own AX identical-title window switch publishes a new full tree",
              sink.last?.kind == "window.changed" && sink.last?.mode == "fullTree" &&
              sink.last?.body["window"]?["windowID"] != sink.events[1].body["window"]?["windowID"])
    app.fixtureWindow = window
    app.fixtureFocus = editor
    app.setAccessibilityWindows([window])
    try session.stop(at: epoch)
    let metadata = Sink(), noContent = local(metadata, content: false)
    try noContent.start(at: epoch)
    try noContent.captureOwnAX(window: window, at: epoch)
    let marker = try metadata.contains("AX update")
    let title = try metadata.contains("AX local window")
    try check("system AX metadata mode keeps raw JSON roles but no content",
              !marker && !title && metadata.last?.body["selection"]?["selectedText"] == nil &&
              metadata.last?.body["selection"]?["target"]?["role"] == .string("AXTextArea"))
    try noContent.stop(at: epoch)
    try check("self AX never activated or ordered the window",
              !app.isActive && !window.isVisible && !window.isKeyWindow)
    return try sink.events + metadata.events + ownAXMouseChecks(app, from: fixture, other: other)
}

/// AX handles and menu geometry come from the real in-process server. Only
/// the mouse trajectory and notification delivery are simulated.
/// Spec: capture.md 记录项
@MainActor
private func ownAXMouseChecks(_ app: FixtureApplication, from fixture: Fixture, other: Fixture) throws -> [Event] {
    let window = fixture.window
    let server = AXUIElementCreateApplication(getpid())
    func focus(_ view: AnyObject) throws -> AXUIElement {
        app.fixtureFocus = view
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(server, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            throw Failed(label: "missing own-PID AX endpoint")
        }
        return (value as! AXUIElement)
    }
    app.setAccessibilityWindows([window, other.window])
    app.fixtureWindow = other.window
    let foreign = try focus(other.text)
    app.fixtureWindow = window
    guard let cell = fixture.button.cell else { throw Failed(label: "missing fixture button cell") }
    let start = try focus(fixture.text), end = try focus(cell)
    let menuView = NSAccessibilityElement()
    menuView.setAccessibilityElement(true)
    menuView.setAccessibilityRole(.menu)
    menuView.setAccessibilityParent(window)
    menuView.setAccessibilityFrame(NSRect(x: 80, y: 80, width: 140, height: 100))
    menuView.setAccessibilityWindow(window)
    let menu = try focus(menuView)
    var raw: CFTypeRef?, point = CGPoint.zero
    let error = AXUIElementCopyAttributeValue(menu, kAXPositionAttribute as CFString, &raw)
    guard error == .success,
          let raw, CFGetTypeID(raw) == AXValueGetTypeID(),
          AXValueGetValue(raw as! AXValue, .cgPoint, &point) else {
        throw Failed(label: "synthetic menu lacks AX geometry (AXError \(error.rawValue))")
    }
    app.fixtureFocus = fixture.text
    let sink = Sink(), session = local(sink)
    try session.start(at: epoch)
    try session.captureOwnAX(window: window, at: epoch)
    var drag = MouseStroke(button: .left, flags: [], element: start, point: point, time: 0)
    drag.dragged(to: CGPoint(x: point.x + 20, y: point.y))
    try session.captureOwnAX(window: window, stroke: drag, releasedOver: end, at: epoch)
    let mouse = sink.last?.body["mouse"]
    try check("own AX drag resolves two real scoped handles through the production event builder",
              sink.last?.kind == "mouse.drag" && mouse?["target"] == nil &&
              mouse?["origin"]?["element"]?["role"] == .string("AXTextArea") &&
              mouse?["destination"]?["element"]?["role"] == .string("AXButton"))
    let count = sink.events.count
    try session.captureOwnAX(window: window, stroke: drag, releasedOver: foreign, at: epoch)
    try check("real AX endpoint with the same PID but another window is suppressed",
              sink.events.count == count && sink.suppressed.count == 1)
    let right = MouseStroke(button: .right, flags: [], element: end, point: point,
                            time: ProcessInfo.processInfo.systemUptime)
    try session.captureOwnAX(window: window, stroke: right, openedMenu: start, at: epoch)
    try check("an AXTextArea notification cannot prove a context menu", sink.events.count == count)
    menuView.setAccessibilityWindow(nil)
    app.fixtureFocus = menuView
    try session.captureOwnAX(window: window, stroke: right, openedMenu: menu, at: epoch)
    try check("real AXMenu role and geometry confirm a synthetic context click on the original button",
              sink.last?.kind == "mouse.context_menu" &&
              sink.last?.body["mouse"]?["target"]?["role"] == .string("AXButton"))
    try session.stop(at: epoch)
    return sink.events
}
