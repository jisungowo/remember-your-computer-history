import AppKit
import Foundation
import RecorderCapture

/// Measures AXUIElement reads from a synthetic, in-process Accessibility server.
/// Tree construction, registration and disk writes are excluded. Only the
/// final window review measurement includes the session's end marker.
/// Spec: product.md 承诺和目标
@MainActor
func benchmark(_ app: FixtureApplication) throws {
    for leaves in [256, 1024, 4096, 8000] {
        let fixture = Fixture("Synthetic benchmark")
        let window = fixture.window
        for groupIndex in 0..<(leaves / 64) {
            let group = NSView(frame: NSRect(x: 0, y: groupIndex, width: 120, height: 30))
            group.setAccessibilityElement(true)
            group.setAccessibilityRole(.group)
            window.contentView?.addSubview(group)
            let children = (0..<64).map { index -> NSAccessibilityElement in
                let item = NSAccessibilityElement()
                item.setAccessibilityRole(.button)
                item.setAccessibilityParent(group)
                item.setAccessibilityWindow(window)
                item.setAccessibilityLabel("Synthetic control \(64 * groupIndex + index)")
                return item
            }
            group.setAccessibilityChildren(children)
        }
        app.fixtureWindow = window
        app.fixtureFocus = fixture.text
        app.setAccessibilityWindows([window])
        defer {
            app.fixtureWindow = nil
            app.fixtureFocus = nil
            app.setAccessibilityWindows(nil)
        }
        for content in [false, true] {
            var samples: [Double] = [], idle: [Double] = [], selection: [Double] = [], action: [Double] = []
            var evidence: [Double] = [], edits: [Double] = [], latency: [Double] = []
            var reviews: [Double] = []
            var rows = 0
            for i in 0...5 {
                try autoreleasepool {
                    let sink = Sink(), session = local(sink, content: content)
                    try session.start(at: epoch)
                    fixture.text.string = "benchmark text"
                    fixture.text.setSelectedRange(NSRange(location: 0, length: 0))
                    let started = ProcessInfo.processInfo.systemUptime
                    try session.captureOwnAX(window: window, at: epoch)
                    let elapsed = (ProcessInfo.processInfo.systemUptime - started) * 1000
                    guard let event = sink.last, event.mode == "fullTree", let tree = event.text else {
                        throw Failed(label: "benchmark missing full tree (\(session.status.reason?.rawValue ?? "suppressed"))")
                    }
                    rows = tree.split(separator: "\n").count
                    guard rows == leaves + leaves / 64 + 3,
                          tree.contains("Synthetic control") == content else {
                        throw Failed(label: "benchmark row count or content mismatch (\(rows))")
                    }
                    let reads = fixture.text.reads
                    let before = ProcessInfo.processInfo.systemUptime
                    for _ in 0..<20 { try session.captureOwnAX(window: window, at: epoch) }
                    let probe = (ProcessInfo.processInfo.systemUptime - before) * 1000 / 20
                    guard sink.events.count == 2, sink.suppressed.isEmpty, fixture.text.reads == reads else {
                        throw Failed(label: "idle probes should neither traverse content nor write to the sink")
                    }
                    fixture.text.string = "benchmark update"
                    fixture.text.setSelectedRange(NSRange(location: 10, length: 6))
                    let startedSelection = ProcessInfo.processInfo.systemUptime
                    try session.captureOwnAX(window: window, at: epoch)
                    let selected = (ProcessInfo.processInfo.systemUptime - startedSelection) * 1000
                    guard sink.last?.kind == "selection.changed", sink.last?.mode == nil else {
                        throw Failed(label: "benchmark missing selection")
                    }
                    let startedAction = ProcessInfo.processInfo.systemUptime
                    try session.captureOwnAX(window: window, action: .click(), at: epoch)
                    let clicked = (ProcessInfo.processInfo.systemUptime - startedAction) * 1000
                    guard sink.last?.mode == "fullTree", sink.last?.text?.contains("update") == content else {
                        throw Failed(label: "benchmark missing standalone first action")
                    }
                    if content {
                        // Clear the preceding selection before listening. Measure
                        // the real observer path with no poll or other action.
                        fixture.text.setSelectedRange(NSRange(location: 0, length: 0))
                        try session.captureOwnAX(window: window, at: epoch)
                        var elapsed: Double?, written: Double?, provisional: Double?
                        sink.onAppend = { kind in
                            if kind == "local.editor_value_changed" { written = ProcessInfo.processInfo.systemUptime }
                        }
                        try session.watchOwnAXChanges(window: window, valueSampled: { elapsed = $0 },
                                                      evidenceSampled: { provisional = $0 })
                        let length = fixture.text.string.utf16.count
                        for index in 0..<20 {
                            fixture.text.insertText("x", replacementRange: NSRange(location: length + index, length: 0))
                        }
                        let lastEdit = ProcessInfo.processInfo.systemUptime
                        while elapsed == nil && ProcessInfo.processInfo.systemUptime - lastEdit < 4 {
                            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                        }
                        guard let elapsed, let written, let provisional, sink.last?.kind == "local.editor_value_changed",
                              sink.last?.body["editor"]?["value"] == .string(fixture.text.string),
                              sink.suppressed.isEmpty else { throw Failed(label: "benchmark missing stable edit") }
                        if i > 0 {
                            evidence.append(provisional)
                            edits.append(elapsed)
                            latency.append((written - lastEdit) * 1000)
                        }
                    }
                    if i > 0 {
                        samples.append(elapsed)
                        idle.append(probe)
                        selection.append(selected)
                        action.append(clicked)
                    }
                    try session.stop(at: epoch)
                    if !content {
                        // Force the same final attempt synchronously to isolate
                        // its privacy scan from timer latency and tree capture.
                        let pending = Sink(), delayed = local(pending, content: false, actions: false)
                        delayed.ownWindowGeometry = ({ window.frame }, { [] })
                        try delayed.start(at: epoch, pollingInterval: nil)
                        fixture.text.setSelectedRange(NSRange(location: 0, length: 0))
                        try delayed.captureOwnAX(window: window, at: epoch)
                        guard pending.events.count == 1 else { throw Failed(label: "benchmark window did not wait") }
                        let begin = ProcessInfo.processInfo.systemUptime
                        try delayed.stop(at: epoch)
                        let cost = (ProcessInfo.processInfo.systemUptime - begin) * 1000
                        guard pending.events.map(\.kind) == ["session.started", "local.interface_snapshot", "session.ended"],
                              pending.events[1].mode == "fullTree", fixture.text.reads == reads else {
                            throw Failed(label: "delayed benchmark lost a frame or fetched a value")
                        }
                        if i > 0 { reviews.append(cost) }
                    }
                }
            }
            let sorted = samples.sorted()
            func ms(_ number: Double) -> String { String(format: "%.2f", number) }
            print("BENCH own-AX rows=\(rows) content=\(content) n=5 ms=[\(samples.map(ms).joined(separator: ","))] median=\(ms(sorted[2])) max=\(ms(sorted[4]))")
            print("BENCH idle rows=\(rows) content=\(content) n=5x20 mean_ms=[\(idle.map(ms).joined(separator: ","))] median=\(ms(idle.sorted()[2])) writes=0")
            print("BENCH changes rows=\(rows) content=\(content) n=5 median_ms selection=\(ms(selection.sorted()[2])) click=\(ms(action.sorted()[2]))")
            if content {
                print("BENCH editor rows=\(rows) n=5x20 quiet_ms=1000 sample_ms=[\(edits.map(ms).joined(separator: ","))] median=\(ms(edits.sorted()[2])) evidence_median_ms=\(ms(evidence.sorted()[2])) last_edit_to_sink_median_ms=\(ms(latency.sorted()[2]))")
            } else {
                print("BENCH final window review rows=\(rows) n=5 own-AX simulated_geometry=true stop_included=true median_ms=\(ms(reviews.sorted()[2]))")
            }
        }
    }
    try check("benchmark used only hidden, inactive own-PID fixtures", !app.isActive && app.keyWindow == nil)
}
