import AppKit
import ApplicationServices
import Foundation
import RecorderCapture
import RecorderStore
import struct os.OSAllocatedUnfairLock

private let bundle = "org.example.test.e2e"
private let first = "2026-01-01T00-00-00Z"
private let second = "2026-01-01T00-10-00Z"
/// Helper
private func at(_ seconds: Double) -> Date { Date(timeIntervalSince1970: 1_767_225_600 + seconds) }

/// Reports what was put in once the edit has really happened. A delegate may
/// have changed the text again by then.
private final class SampleEditor: NSTextView {
    var didCommit: ((String) -> Void)?
    private var revision = 0

    override func didChangeText() {
        revision &+= 1
        super.didChangeText()
    }

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        let before = revision, report = didCommit
        super.insertText(insertString, replacementRange: replacementRange)
        guard let report, didCommit != nil, revision != before, !hasMarkedText(),
              let fragment = (insertString as? String) ?? (insertString as? NSAttributedString)?.string else { return }
        report(fragment)
    }
}

@MainActor
private final class Fixture: NSObject, NSTextViewDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 240),
                          styleMask: [.titled], backing: .buffered, defer: false)
    let input = SampleEditor(frame: NSRect(x: 10, y: 120, width: 390, height: 80))
    let button = NSButton(frame: NSRect(x: 10, y: 72, width: 140, height: 32))
    let destination = NSButton(frame: NSRect(x: 170, y: 72, width: 140, height: 32))
    let secure = NSSecureTextField(frame: NSRect(x: 10, y: 20, width: 300, height: 26))
    private var deliver: ((NSView, CaptureAction) -> Void)?

    override init() {
        super.init()
        window.isReleasedWhenClosed = false
        window.title = "TEST_WINDOW"
        window.setAccessibilitySubrole(.standardWindow)
        input.isContinuousSpellCheckingEnabled = false
        input.isGrammarCheckingEnabled = false
        input.isAutomaticSpellingCorrectionEnabled = false
        input.string = "Alpha Beta"
        input.delegate = self
        input.didCommit = { [weak self] fragment in
            guard let self else { return }
            self.deliver?(self.input, .textInput(fragment))
        }
        button.title = "TEST_SOURCE"
        destination.title = "TEST_DESTINATION"
        button.target = self
        button.action = #selector(clicked(_:))
        for view in [input, button, destination] as [NSView] {
            window.contentView?.addSubview(view)
        }
    }

    @objc private func clicked(_ sender: NSButton) { deliver?(sender, .click()) }

    func textDidChange(_ notification: Notification) {
        if input.string == "X" { input.string = "TEST_REWRITTEN" }
    }

    func textView(_ textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard command == #selector(NSResponder.insertNewline(_:)) else { return false }
        deliver?(textView, .shortcut(.returnKey))
        if !textView.string.isEmpty {
            deliver?(textView, .submit)
            textView.string = ""
        }
        return true
    }

    func perform(into session: CaptureSession, at time: Date, _ action: () -> Void) throws {
        var delivered = false
        var failure: Error?
        deliver = { [window] sender, action in
            delivered = true
            do { try session.capture(window: window, target: sender, action: action, at: time) }
            catch { failure = error }
        }
        defer { deliver = nil }
        action()
        if let failure { throw failure }
        guard delivered else { throw Failure(description: "AppKit did not deliver its action") }
    }
}

/// Spec: capture.md 记录项
/// Spec: concepts.md 记录
@MainActor
private func exercise(_ ui: Fixture, root: URL) throws {
    let store = try SegmentStore(root: root)
    let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
    let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
    try session.start(at: at(590))
    try session.capture(window: ui.window, target: ui.input, at: at(591))
    ui.input.setSelectedRange(NSRange(location: 6, length: 4))
    try session.capture(window: ui.window, target: ui.input, at: at(592))

    session.pause()
    let before = try Readback(root, first)
    ui.input.string = "TEST_PAUSED"
    try session.capture(window: ui.window, target: ui.input, at: at(593))
    try ui.perform(into: session, at: at(594)) { ui.button.performClick(nil) }
    let paused = try Readback(root, first)
    try check(session.status.state == .paused && before.eventBytes == paused.eventBytes &&
              before.metadataBytes == paused.metadataBytes, "pause leaves events and metadata unchanged")

    ui.input.string = "TEST_EDIT"
    session.resume()
    try ui.perform(into: session, at: at(595)) { ui.button.performClick(nil) }
    let resumed = try Readback(root, first)
    try check(resumed.events.count == before.events.count + 1 && resumed.events.last?.ax?.mode == "fullTree",
              "resume starts with a fresh accessibility tree")

    ui.secure.stringValue = "TEST_SECRET"
    ui.window.contentView?.addSubview(ui.secure)
    ui.input.string = "TEST_SIBLING"
    try session.capture(window: ui.window, target: ui.secure, action: .submit, at: at(596))
    try ui.perform(into: session, at: at(597)) { ui.button.performClick(nil) }
    ui.secure.removeFromSuperview()
    let suppressed = try Readback(root, first)
    try check(suppressed.eventBytes == resumed.eventBytes && suppressed.metadata.suppressedEventCount == 2 &&
              session.status.suppressedEventCount == 2, "secure target and sibling are counted without writing events")

    let count = session.status.eventCount
    ui.input.string = ""
    try ui.perform(into: session, at: at(597.25)) {
        ui.input.insertText("X", replacementRange: NSRange(location: 0, length: 0))
    }
    try check(session.status.eventCount == count + 1 && ui.input.string == "TEST_REWRITTEN",
              "the sample editor reports one committed character even after a delegate rewrite")
    ui.input.string = "TEST_"
    try ui.perform(into: session, at: at(597.5)) {
        ui.input.insertText("FINAL", replacementRange: NSRange(location: 5, length: 0))
    }
    try check(!ui.input.hasMarkedText() && ui.input.selectedRange().location == 10, "AppKit commits a batch insert")
    try ui.perform(into: session, at: at(598)) {
        ui.input.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    }
    try check(ui.input.string.isEmpty, "AppKit return callback commits and clears the synthetic editor")
    try ui.perform(into: session, at: at(599.9)) { ui.button.performClick(nil) }
    try session.capture(window: ui.window, target: ui.button, action: .contextMenu(), at: at(600))
    try session.capture(window: ui.window, target: ui.destination, action: .drag(origin: ui.button), at: at(601))
    try session.capture(window: ui.window, target: ui.button,
                        action: .click(clickCount: 2, modifiers: [.shift]), at: at(601.25))
    try session.capture(window: ui.window, isFrontmost: false, at: at(601.4))
    try session.capture(window: ui.window, target: ui.destination, at: at(601.5))
    try session.stop(at: at(602))
    try store.close(at: at(602))
    try check(try SegmentVerifier.verify(root: root).ok, "closed store passes SegmentVerifier")
}

/// Mechanism: a store that is opened again.
@MainActor
private func reopen(_ ui: Fixture, root: URL) throws {
    let prior = try Readback(root, second)
    let store = try SegmentStore(root: root)
    let session = CaptureSession(configuration: CaptureConfiguration(bundleIdentifiers: [bundle]),
                                 sink: store, source: .inProcess(bundleIdentifier: bundle))
    try session.start(at: at(603))
    ui.input.string = "TEST_CONTENT_OFF"
    try session.capture(window: ui.window, target: ui.input, at: at(604))
    try ui.perform(into: session, at: at(605)) { ui.button.performClick(nil) }
    try session.stop(at: at(606))
    try store.close(at: at(606))
    let latest = try Readback(root, second)
    let suffix = latest.events.dropFirst(prior.events.count)
    let window = suffix.first { $0.kind == "local.interface_snapshot" }?.window
    try check(latest.eventBytes.starts(with: prior.eventBytes) &&
              suffix.map(\.kind) == ["session.started", "local.interface_snapshot", "session.ended"] &&
              window != nil && window?.title?.isEmpty != false && window?.url == nil,
              "reopen preserves existing bytes and defaults to content and actions off")
}

/// Spec: capture.md 窗口里记多少
private func checkTree(_ event: Event) throws {
    guard let text = event.ax?.text,
          let window = NSAccessibility.Role.window.description(with: .standardWindow),
          let button = NSAccessibility.Role.button.description(with: nil) else {
        throw Failure(description: "missing tree or localized role descriptions")
    }
    let rawRole = text.range(of: #"(?m)^\t*[0-9]+ AX[A-Za-z]+(?: |$)"#, options: .regularExpression)
    try check(event.ax?.mode == "fullTree" && text.hasPrefix("0 \(window) ") &&
              text.contains(" \(button) ") && rawRole == nil,
              "tree uses localized window and button roles with space-delimited fields")
}

/// Spec: capture.md 记录项
private func inspect(_ root: URL) throws {
    try check(try SegmentVerifier.verify(root: root).ok, "reopened archive passes SegmentVerifier")
    let a = try Readback(root, first), b = try Readback(root, second)
    let rows = a.events + b.events
    try checkShapes(a, b)
    try check(a.metadata.eventCount == a.events.count && b.metadata.eventCount == b.events.count &&
              a.metadata.suppressedEventCount == 2 && b.metadata.suppressedEventCount == 0 &&
              a.metadata.endedAt == "2026-01-01T00:10:00Z" && a.metadata.endedAt == b.metadata.startedAt &&
              b.metadata.endedAt == "2026-01-01T00:10:06Z", "segment counts, UTC boundary and stop time")
    try check(a.events.last?.timestamp == "2026-01-01T00:09:59Z" && a.events.last?.mouse?.clickCount == nil &&
              b.events.first?.timestamp == "2026-01-01T00:10:00Z" && b.events.first?.ax?.mode == "fullTree",
              "09:59.9 click and 10:00 context menu land in separate, self-contained segments")
    try check(rows.map(\.kind) == ["session.started", "local.interface_snapshot", "selection.changed", "mouse.click",
                                  "keyboard.text_input", "keyboard.text_input", "keyboard.shortcut", "keyboard.submit",
                                  "mouse.click", "mouse.context_menu",
                                  "mouse.drag", "mouse.click", "window.changed", "session.ended",
                                  "session.started", "local.interface_snapshot", "session.ended"] &&
              zip(rows, rows.dropFirst()).allSatisfy { $0.id < $1.id }, "event kinds, line order and increasing IDs across restart")
    let selection = rows[2].selection
    try checkTree(rows[1])
    try check(selection?.selectedText != nil && selection?.target.role == "AXTextArea" &&
              selection?.selectedRange?.location == 6 && selection?.selectedRange?.length == 4,
              "selection has a target, text field and range, without ax")
    try check(rows[4].keyboard?.text == "X" && rows[4].keyboard?.target?.value == "TEST_REWRITTEN" &&
              rows[5].keyboard?.text == "FINAL" && rows[5].keyboard?.target?.value == "TEST_FINAL",
              "both input fragments and independent current target values survive readback")
    try check(rows[6].timestamp == rows[7].timestamp && rows[6].keyboard?.keyEquivalent == "return" &&
              rows[7].keyboard?.keyEquivalent == "return" && rows[6].keyboard?.target?.value == "TEST_FINAL" &&
              rows[7].keyboard?.target?.value == "TEST_FINAL" && rows[8].ax?.mode == "diffFromPrevious",
              "same-second return shortcut and submit have targets, followed by a diff")
    try check(rows[9].mouse?.button == "right" && rows[10].mouse?.clickCount == 0 &&
              rows[10].mouse?.origin?.element?.role == "AXButton" &&
              rows[10].mouse?.destination?.element?.role == "AXButton",
              "context menu button and drag endpoints with raw AX roles, zero clickCount and no target")
    try check(rows[8].mouse?.clickCount == nil && rows[11].mouse?.clickCount == 2 &&
              rows[11].mouse?.modifiers == ["shift"], "single click omits clickCount, double click keeps count and modifiers")
}

// The synthetic host exposes one hidden window through its own accessibility
// getters. No application activation, system focus change, or external PID.
private final class HiddenApplication: NSApplication {
    // Store just the identity needed for a synchronous AX response.
    // A request to our own PID need not arrive on the main thread.
    private struct Targets {
        weak var input: AnyObject?
        weak var endpoint: AnyObject?
    }
    nonisolated private let targets = OSAllocatedUnfairLock(uncheckedState: Targets())
    weak var fixture: Fixture? {
        didSet {
            let input = fixture?.input
            targets.withLockUnchecked { $0.input = input }
        }
    }
    override func accessibilityFocusedWindow() -> Any? { fixture?.window }
    override var accessibilityFocusedUIElement: Any? {
        targets.withLockUnchecked { $0.endpoint ?? $0.input }
    }

    // Change only what this hidden host's AX getter returns, never system focus.
    func element(for view: NSView) throws -> AXUIElement {
        // AppKit exposes the NSButtonCell as the button in its accessibility tree.
        let endpoint: AnyObject = (view as? NSControl)?.cell ?? view
        targets.withLockUnchecked { $0.endpoint = endpoint }
        defer { targets.withLockUnchecked { $0.endpoint = nil } }
        let own = AXUIElementCreateApplication(getpid())
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(own, kAXFocusedUIElementAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else {
            throw Failure(description: "missing host AX element")
        }
        return (ref as! AXUIElement)
    }
}

/// Spec: capture.md 记录项
@MainActor
private func exerciseOwnAX(_ app: HiddenApplication, ui: Fixture, root: URL) throws {
    let permissions = CapturePermissions.current()
    try check(permissions.secureInput != nil, "live system secure-input query is available on the main thread")
    guard permissions.secureInput == false else {
        throw Failure(description: "secure input is active; rerun after it ends without changing protection settings")
    }
    app.fixture = ui
    app.setAccessibilityWindows([ui.window])
    defer {
        app.fixture = nil
        app.setAccessibilityWindows(nil)
    }
    let store = try SegmentStore(root: root)
    let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
    let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
    try session.start(at: at(590))
    try session.captureOwnAX(window: ui.window, at: at(591))
    ui.input.string = "AX edit"
    ui.input.setSelectedRange(NSRange(location: 3, length: 4))
    try session.captureOwnAX(window: ui.window, at: at(592))
    let button = try app.element(for: ui.button)
    let click = MouseStroke(button: .left, flags: [], element: button, point: .zero, time: 0)
    try session.captureOwnAX(window: ui.window, stroke: click, releasedOver: button, at: at(592.25))
    var drag = MouseStroke(button: .left, flags: [], element: try app.element(for: ui.input), point: .zero, time: 0)
    drag.dragged(to: CGPoint(x: 20, y: 20))
    try session.captureOwnAX(window: ui.window, stroke: drag, releasedOver: button, at: at(592.5))
    ui.secure.stringValue = "TEST_AX_SECRET"
    ui.window.contentView?.addSubview(ui.secure)
    try session.captureOwnAX(window: ui.window, action: .click(), at: at(593))
    ui.secure.removeFromSuperview()
    try session.stop(at: at(594))
    try store.close(at: at(594))
    let data = try Readback(root, first)
    try checkShapes(data)
    let trust = permissions.accessibilityTrusted ? "with AX trust" : "without AX trust"
    try check(try SegmentVerifier.verify(root: root).ok &&
              data.events.map(\.kind) == ["session.started", "local.interface_snapshot", "selection.changed",
                                         "mouse.click", "mouse.drag", "session.ended"],
              "system AX reads only the hidden host through RecorderCapture and RecorderStore (\(trust))")
    try check(data.events[1...4].allSatisfy {
        $0.app?.bundleIdentifier == bundle && $0.app?.processIdentifier == getpid() &&
            $0.window?.windowID == data.events[1].window?.windowID
    }, "system AX events belong to the same hidden window in the current process")
    try checkTree(data.events[1])
    let selection = data.events[2].selection
    try check(selection?.target.role == "AXTextArea" && selection?.selectedText != nil &&
              selection?.selectedRange?.location == 3 && selection?.selectedRange?.length == 4,
              "system AX selection has raw role, text field and range, without ax")
    let target = data.events[3].mouse?.target?.role
    let origin = data.events[4].mouse?.origin?.element?.role
    let destination = data.events[4].mouse?.destination?.element?.role
    try check(target == "AXButton" && data.events[3].mouse?.clickCount == nil,
              "synthetic click retains its real system AX target without clickCount")
    try check(origin == "AXTextArea" && destination == "AXButton",
              "synthetic drag retains both system AX endpoints after readback")
    try check(data.metadata.suppressedEventCount == 1,
              "system AX suppresses a secure sibling")
}

/// Spec: capture.md 没记到或只记到一部分
@MainActor
private func permissions(_ ui: Fixture, root: URL) throws {
    let allowed = CapturePermissions(accessibilityTrusted: true, secureInput: false)
    let untrusted = CapturePermissions(accessibilityTrusted: false, secureInput: false)
    var current = untrusted
    let source = CaptureSource.inProcess(bundleIdentifier: bundle, permissionProvider: { current })
    let store = try SegmentStore(root: root)
    let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
    let session = CaptureSession(configuration: config, sink: store, source: source)
    try session.start(at: at(0))
    try session.capture(window: ui.window, target: ui.input, at: at(0.1))
    try session.capture(window: ui.window, target: ui.input, at: at(0.2))
    try session.capture(window: ui.window, isFrontmost: false, at: at(0.3))
    let edges = try Readback(root, first)
    try check(session.status.state == .degraded && session.status.reason == .accessibilityDenied &&
              edges.events.map(\.kind) == ["session.started", "app.activated", "app.deactivated"] &&
              edges.events.dropFirst().allSatisfy {
                  $0.app?.processIdentifier == getpid() && $0.app?.bundleIdentifier == bundle
              }, "injected untrusted start records only selected app transitions, without duplicate polls")
    current = allowed
    ui.input.string = "TEST_BEFORE"
    try session.capture(window: ui.window, target: ui.input, at: at(1))
    let before = try Readback(root, first)
    try check(session.status.state == .running && before.events.last?.ax?.mode == "fullTree",
              "injected grant upgrades to a window tree without restarting")
    current = untrusted
    ui.input.string = "TEST_DENIED"
    try ui.perform(into: session, at: at(2)) { ui.button.performClick(nil) }
    let denied = try Readback(root, first)
    try check(session.status.state == .degraded && session.status.reason == .accessibilityDenied &&
              denied.eventBytes == before.eventBytes && denied.metadata.suppressedEventCount == 1,
              "injected permission loss degrades and suppresses the attempted sample")
    current = CapturePermissions(accessibilityTrusted: true, secureInput: nil)
    try ui.perform(into: session, at: at(2.25)) { ui.button.performClick(nil) }
    let unknown = session.status
    current = CapturePermissions(accessibilityTrusted: true, secureInput: true)
    try ui.perform(into: session, at: at(2.5)) { ui.button.performClick(nil) }
    let secure = try Readback(root, first)
    try check(unknown.reason == .secureInputUnknown && session.status.reason == .secureInputActive &&
              session.status.state == .degraded && secure.eventBytes == before.eventBytes &&
              secure.metadata.suppressedEventCount == 3, "unknown and active secure-input states block content")
    current = allowed
    ui.input.string = "TEST_RESTORED"
    try ui.perform(into: session, at: at(3)) { ui.button.performClick(nil) }
    try check(session.status.state == .running, "injected permission restoration resumes capture")
    try session.stop(at: at(4))
    try store.close(at: at(4))
    let restored = try Readback(root, first)
    try checkShapes(restored)
    let frame = restored.events.first { $0.timestamp == "2026-01-01T00:00:03Z" }
    try check(try SegmentVerifier.verify(root: root).ok && frame?.ax?.mode == "fullTree",
              "first sample after permission restoration carries a new tree")
}

/// Which pages the rules of websites let through, down to what is on disk.
/// Spec: capture.md 排除
@MainActor
private func sites(_ root: URL, _ ui: Fixture) throws {
    let host = NSView(frame: .zero)
    ui.window.contentView?.addSubview(host)
    defer { host.removeFromSuperview() }
    host.setAccessibilityElement(true)
    host.setAccessibilityRole(.group)
    let page = NSAccessibilityElement()
    page.setAccessibilityRole(.init(rawValue: "AXWebArea"))
    page.setAccessibilityWindow(ui.window)
    page.setAccessibilityParent(host)
    host.setAccessibilityChildren([page])

    func record(_ name: String, _ config: CaptureConfiguration, _ urls: [String?], represented: [Int: String] = [:]) throws -> Readback {
        let directory = root.appendingPathComponent(name), store = try SegmentStore(root: directory)
        let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
        try session.start(at: at(0), pollingInterval: nil)
        for (i, url) in urls.enumerated() {
            host.setAccessibilityChildren(i < 8 ? [page] : [])
            page.setAccessibilityURL(url.flatMap { URL(string: "https://\($0)/") })
            ui.window.representedURL = represented[i].flatMap { URL(string: "https://\($0)/") }
            ui.input.string = "URLScope[\(i)]"
            try session.capture(window: ui.window, target: ui.input, action: .click(), at: at(Double(i)))
        }
        ui.window.representedURL = nil
        try session.stop(at: at(12))
        try store.close(at: at(12))
        try check(try SegmentVerifier.verify(root: directory, requireAXBases: true).ok, "\(name) closed store passes SegmentVerifier")
        return try Readback(directory, first)
    }
    func clicks(_ rows: Readback) -> [String] { rows.events.filter { $0.kind == "mouse.click" }.compactMap { $0.window?.url } }

    let exact = try record("exact", .init(bundleIdentifiers: [bundle], recordContent: true, recordActions: true, websiteHostsByBundle: [bundle: ["BOOKS.invalid", "media.invalid"]]),
                           ["books.invalid", "other.invalid", "sub.books.invalid", "media.invalid"])
    let text = String(decoding: exact.eventBytes, as: UTF8.self)
    try check(clicks(exact) == ["https://books.invalid/", "https://media.invalid/"] && text.contains("URLScope[0]") && text.contains("URLScope[3]") &&
              !text.contains("URLScope[1]") && !text.contains("URLScope[2]") && !text.contains("other.invalid"),
              "exact hosts write only allowed pages, excluding subdomains and mixed native text")
    let domain = try record("domain", .init(bundleIdentifiers: [bundle], recordContent: true, recordActions: true, websiteDomainsByBundle: [bundle: ["books.invalid"]]),
                            ["books.invalid", "x.y.books.invalid", "notbooks.invalid", "books.invalid.other"])
    try check(clicks(domain) == ["https://books.invalid/", "https://x.y.books.invalid/"], "a domain includes descendants only at DNS label boundaries")

    let deny = try WebsitePolicy(defaultBehavior: .deny, allowedDomains: ["BOOKS.invalid", "deny.books.invalid"], excludedDomains: ["deny.books.invalid"])
    let allow = try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["deny.books.invalid"])
    func policy(_ name: String, _ rules: WebsitePolicy, hosts: [String: Set<String>] = [:], expected: [Int], content: Bool = true) throws {
        let urls = ["books.invalid", "x.books.invalid", "deny.books.invalid", "y.DENY.books.invalid.", "notbooks.invalid", "books.invalid.fake",
                    "user:secret@books.invalid", nil, nil, nil, nil]
        let rows = try record(name, .init(bundleIdentifiers: [bundle], recordContent: content, recordActions: true, websiteHostsByBundle: hosts, websitePolicy: rules),
                              urls, represented: [9: "deny.books.invalid", 10: "books.invalid"])
        let bytes = String(decoding: rows.eventBytes, as: UTF8.self), actions = rows.events.filter { $0.kind == "mouse.click" }
        let markers = urls.indices.filter { bytes.contains("URLScope[\($0)]") }
        try check(actions.count == expected.count && markers == (content ? expected : []) &&
                  !bytes.contains("secret") && !bytes.contains("deny.books.invalid") && (content || !bytes.contains(".invalid")),
                  "\(name) actual markers \(markers) clicks \(actions.count), exclusions and URL-less fallback")
    }
    try policy("default-deny", deny, expected: [0, 1, 6, 7, 8, 10])
    try policy("default-allow", allow, expected: [0, 1, 4, 5, 6, 7, 8, 10])
    try policy("strict-intersection", deny, hosts: [bundle: ["books.invalid", "media.invalid"]], expected: [0])
    try policy("metadata", deny, expected: [0, 1, 6, 7, 8, 10], content: false)
}

/// Mechanism: the hidden process stays in the background.
@MainActor
private func run() throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    let systemAX = arguments == ["--system-ax"]
    let soak = arguments == ["--soak"] || arguments == ["--soak-long"]
    guard arguments.isEmpty || systemAX || soak else {
        throw Failure(description: "usage: recorder-e2e [--system-ax | --soak | --soak-long]")
    }
    var template = Array("/tmp/test-e2e.XXXXXX".utf8CString)
    guard mkdtemp(&template) != nil else { throw Failure(description: "create temporary directory") }
    let root = URL(fileURLWithPath: String(cString: template), isDirectory: true)
    do {
        guard let app = HiddenApplication.shared as? HiddenApplication else {
            throw Failure(description: "initialize hidden test application")
        }
        _ = app.setActivationPolicy(.prohibited)
        if systemAX || soak {
            guard !app.isActive, app.keyWindow == nil, app.activationPolicy() != .regular else {
                throw Failure(description: "system AX fixture must remain inactive")
            }
            app.finishLaunching()
        }
        let ui = Fixture()
        try check(!ui.window.isVisible && !ui.window.isKeyWindow && !app.isActive && app.keyWindow == nil,
                  "in-process AppKit fixture starts hidden")
        let segments = root.appendingPathComponent("segments")
        if soak {
            app.fixture = ui
            app.setAccessibilityWindows([ui.window])
            defer {
                app.fixture = nil
                app.setAccessibilityWindows(nil)
            }
            try checkSoak(window: ui.window, root: root, long: arguments == ["--soak-long"])
        } else if systemAX {
            try exerciseOwnAX(app, ui: ui, root: segments)
        } else {
            try exercise(ui, root: segments)
            try reopen(ui, root: segments)
            try inspect(segments)
            try permissions(ui, root: root.appendingPathComponent("permissions"))
            try sites(root.appendingPathComponent("sites"), ui)
            try checkRestarts(window: ui.window, root: root.appendingPathComponent("restarts"))
        }
        try check(!ui.window.isVisible && !ui.window.isKeyWindow && !app.isActive && app.keyWindow == nil,
                  "fixture remains hidden and inactive")
    } catch {
        try FileManager.default.removeItem(at: root)
        throw error
    }
    try FileManager.default.removeItem(at: root)
}

do {
    try MainActor.assumeIsolated { try run() }
    print("PASS recorder-e2e")
} catch {
    print("FAIL " + ((error as? Failure)?.description ?? String(describing: type(of: error))))
    exit(1)
}
