import AppKit
import RecorderCapture
import RecorderStore

private typealias Record = [String: Any]

/// Spec: capture.md 窗口里记多少
@MainActor
func axLimitChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        app.fixtureHit = item.button.cell
        defer { app.fixtureHit = nil }
        let large = String(repeating: "q", count: 4 * 1024 * 1024 + 1)
        for (own, size, content) in [(false, 24, true), (false, large.count, true),
                                     (false, large.count, false), (true, large.count, true)] {
            let label = "\(own ? "AXUIElement" : "AppKit") bytes=\(size) content=\(content)"
            item.text.string = String(large.prefix(size))
            let rows = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: content, recordActions: true)
                let session = CaptureSession(configuration: config, sink: store,
                    source: .inProcess(bundleIdentifier: bundle, permissionProvider: { specGranted }))
                try session.start(pollingInterval: nil)
                if own {
                    try session.captureOwnAX(window: item.window)
                    let tap = try session.watchOwnMouse(window: item.window)
                    for type in [CGEventType.leftMouseDown, .leftMouseUp] {
                        tap.event(type, try mouseValue(type))
                    }
                    // A pending AppKit layout of the 4 MiB text may run
                    // before either event reaches the hidden window.
                    try waitForFixture(session.mouseRegistration.summary, timeout:.seconds(10)) {
                        session.mouseRegistration.counts[.written] != nil
                    }
                    try check("in-memory mouse callback reaches the sink through a live AXButton hit",
                              session.mouseRegistration.counts[.written] == 1)
                } else {
                    try session.capture(window: item.window, target: item.button, action: .click())
                }
                try check("\(label) no suppression or session degradation",
                          session.status.state == .running && session.status.suppressedEventCount == 0)
                try session.stop()
                return Date()
            }.flatMap(\.events)
            guard rows.count == 4, let id = (rows[1]["window"] as? Record)?["windowID"] as? Int64,
                  id > 0 else { throw Failed(label: "\(label) missing event or window identity") }
            try check("\(label) strict readback preserves window, click and correct button",
                      rows.compactMap { $0["kind"] as? String } ==
                        ["session.started", "local.interface_snapshot", "mouse.click", "session.ended"] &&
                      ((rows[2]["mouse"] as? Record)?["target"] as? Record)?["role"] as? String == "AXButton" &&
                      id == (rows[2]["window"] as? Record)?["windowID"] as? Int64)
            try check("\(label) both frames retain complete AX in the requested content mode",
                      rows[1...2].allSatisfy { row in
                          guard let tree = (row["ax"] as? Record)?["text"] as? String else { return false }
                          return row["localAXOmission"] == nil && !tree.contains("localAXPartial") &&
                              tree.contains(String(large.prefix(size))) == content
                      })
        }
        let target = try storedEvents { store in
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
            let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
            try session.start(at: epoch, pollingInterval: nil)
            try session.capture(window: item.window, target: item.text, action: .submit, at: epoch)
            try session.stop(at: epoch)
            return epoch
        }.flatMap(\.events).first { $0["kind"] as? String == "keyboard.submit" }
        let value = ((target?["keyboard"] as? Record)?["target"] as? Record)?["value"] as? String
        try check("the tree budget does not truncate a large action target",
                  target?["ax"] != nil && target?["localAXOmission"] == nil && value?.utf8.elementsEqual(large.utf8) == true)
        item.text.string = "ready"
        try structuralLimits(item)
        try pendingEditAtLimit(item, large: large)
    }
}

/// Spec: capture.md 窗口里记多少, 没记到或只记到一部分, 不记什么
@MainActor
private func structuralLimits(_ item: Fixture) throws {
    let sink = Sink(), session = local(sink)
    let group = NSView()
    group.setAccessibilityElement(true)
    group.setAccessibilityRole(.group)
    let chain = (0..<70).map { _ in NSAccessibilityElement() }
    for node in chain { node.setAccessibilityRole(.group) }
    for (parent, child) in zip(chain, chain.dropFirst()) { parent.setAccessibilityChildren([child]) }
    group.setAccessibilityChildren([chain[0]])
    try session.start(at: epoch, pollingInterval: nil)
    try session.capture(window: item.window, at: epoch)
    item.window.contentView?.addSubview(group)
    let actions: [CaptureAction] = [.click(), .contextMenu(), .drag(origin: item.text), .shortcut(.tab), .submit]
    for action in actions {
        try session.capture(window: item.window, target: item.button, action: action, at: epoch)
    }
    let limited = sink.events.suffix(actions.count)
    try check("deep tree preserves all five AX-eligible action kinds and both drag endpoints",
              limited.map(\.kind) == ["mouse.click", "mouse.context_menu", "mouse.drag", "keyboard.shortcut", "keyboard.submit"] &&
              limited.first?.mode == "fullTree" && limited.dropFirst().allSatisfy { $0.text == "no_change" } &&
              limited.first { $0.kind == "mouse.drag" }?.body["mouse"]?["origin"]?["element"]?["value"] == .string("ready") &&
              limited.first { $0.kind == "mouse.drag" }?.body["mouse"]?["destination"]?["element"]?["role"] == .string("AXButton"))
    item.text.setSelectedRange(NSRange(location: 0, length: 2))
    try session.capture(window: item.window, target: item.text, at: epoch)
    try check("selection is still recorded without a tree omission marker",
              sink.last?.body["selection"]?["selectedText"] == .string("re") && sink.last?.body["localAXOmission"] == nil)
    group.setAccessibilityChildren([])
    try session.capture(window: item.window, target: item.button, action: .click(), at: epoch)
    try check("removing the deep branch updates the pre-existing diff base",
              sink.last?.text?.hasPrefix("Removed element IDs: ") == true && sink.last?.body["localAXOmission"] == nil)
    let wide = (0...8192).map { _ in NSAccessibilityElement() }
    for node in wide {
        node.setAccessibilityRole(.button)
        node.setAccessibilityWindow(item.window)
        node.setAccessibilityParent(group)
    }
    group.setAccessibilityChildren(wide)
    try session.capture(window: item.window, target: item.button, action: .click(), at: epoch)
    try check("more than 8192 nodes preserves the click and the added rows",
              sink.last?.kind == "mouse.click" && sink.last?.text?.contains("8193 ") == true)
    let remote = Sink(), ownAX = local(remote)
    try ownAX.start(at: epoch, pollingInterval: nil)
    let start = ProcessInfo.processInfo.systemUptime
    try ownAX.captureOwnAX(window: item.window, action: .click(), at: epoch)
    let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
    print("LARGE own-AX extra_children=8193 window_plus_click_ms=\(String(format: "%.2f", ms))")
    try check("own-PID AX verifies a wide tree and retains both window and action",
              remote.events.map(\.kind) == ["session.started", "local.interface_snapshot", "mouse.click"] &&
              remote.events.suffix(2).allSatisfy { $0.mode == "fullTree" && $0.text?.contains("8193 ") == true })
    let count = sink.events.count, reads = item.text.reads
    wide.last?.setAccessibilitySubrole(.secureTextField)
    try session.capture(window: item.window, target: item.text, action: .submit, at: epoch)
    try ownAX.captureOwnAX(window: item.window, action: .click(), at: epoch)
    try check("both sources reject a secure sibling beyond 8192 before reading values",
              sink.events.count == count && item.text.reads == reads && sink.suppressed.count == 1 &&
              remote.events.count == 3 && remote.suppressed.count == 1)
    try ownAX.stop(at: epoch)
    group.removeFromSuperview()
    try session.capture(window: item.window, target: item.button, action: .click(), at: epoch)
    try session.capture(window: item.window, target: item.button, action: .click(), at: epoch)
    try check("first usable tree is complete, then no_change with no extra window",
              sink.events.suffix(2).map(\.mode) == ["fullTree", "diffFromPrevious"] && sink.last?.text == "no_change" &&
              sink.events.filter { $0.kind == "local.interface_snapshot" }.count == 1)
    try session.stop(at: epoch)
}

/// Spec: capture.md 记录项
@MainActor
private func pendingEditAtLimit(_ item: Fixture, large: String) throws {
    item.text.setSelectedRange(NSRange(location: 0, length: 0))
    let sink = Sink(), session = local(sink, permissions: { specGranted })
    try session.start(pollingInterval: nil)
    try session.captureOwnAX(window: item.window)
    var prepared = false, settled = false
    try session.watchOwnAXChanges(window: item.window, valueSampled: { _ in settled = true },
                                  evidenceSampled: { _ in prepared = true })
    let tap = try session.watchOwnMouse(window: item.window)
    // Expose the large sibling through AX without laying out millions
    // of glyphs during the timer-driven click check.
    let extra = NSView(frame: item.text.frame)
    extra.setAccessibilityElement(true)
    extra.setAccessibilityRole(.textArea)
    extra.setAccessibilityValue(large)
    item.window.contentView?.addSubview(extra)
    defer { extra.removeFromSuperview() }
    item.text.insertText("updated", replacementRange: NSRange(location: 0, length: item.text.string.utf16.count))
    try waitForFixture("no evidence of the pending edit") { prepared }
    guard !settled else { throw Failed(label: "the click must overlap an edit") }
    for type in [CGEventType.leftMouseDown, .leftMouseUp] { tap.event(type, try mouseValue(type)) }
    // The one-second editor timer can fall due while the 4 MiB click
    // is being written. Let it run, and still require the exact order.
    try waitForFixture("editor not settled: \(session.mouseRegistration.summary)", timeout:.seconds(10)) { settled }
    guard session.mouseRegistration.counts[.written] == 1 else {
        throw Failed(label:"click not written before the edit: \(session.mouseRegistration.summary)")
    }
    try check("a large tree cannot consume a pending edit on a different control",
              sink.events.map(\.kind) == ["session.started", "local.interface_snapshot", "mouse.click", "local.editor_value_changed"] &&
              sink.events[2].text?.contains(large) == true &&
              sink.last?.body["editor"]?["value"] == .string("updated"))
    try session.stop()
}

/// Spec: capture.md 记录项, 不记什么
@MainActor
func inputFragmentChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let parts = ["汉", "😺", "👨‍👩‍👧‍👦", " ", "\t\n", "e\u{301}", "old fragment", "", "same", "same"]
        let rows = try storedEvents { store in
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
            let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
            try session.start(at: epoch, pollingInterval: nil)
            for (index, part) in parts.enumerated() {
                item.text.insertText(part, replacementRange: NSRange(location: 0, length: item.text.string.utf16.count))
                item.text.string = "later-\(index)"
                try session.capture(window: item.window, target: item.text, action: .textInput(part), at: epoch)
            }
            session.pause()
            try session.capture(window: item.window, target: item.text, action: .textInput("paused"), at: epoch)
            session.resume()
            item.window.title = "Private Browsing"
            try session.capture(window: item.window, target: item.text, action: .textInput("protected"), at: epoch)
            try check("paused callback ignored, private callback suppressed once", session.status.suppressedEventCount == 1)
            try session.stop(at: epoch)
            return epoch
        }.flatMap(\.events)
        let inputs = rows.filter { $0["kind"] as? String == "keyboard.text_input" }
        try check("only confirmed host callbacks survive, including repeated equal fragments",
                  inputs.count == parts.count && inputs.allSatisfy { $0["ax"] == nil && $0["localAXOmission"] == nil })
        for (index, part) in parts.enumerated() {
            let key = inputs[index]["keyboard"] as? Record
            try check("fragment \(index) exact bytes=\(part.utf8.count) and independent later target",
                      (key?["text"] as? String)?.utf8.elementsEqual(part.utf8) == true &&
                      (key?["target"] as? Record)?["value"] as? String == "later-\(index)")
        }
    }
}
