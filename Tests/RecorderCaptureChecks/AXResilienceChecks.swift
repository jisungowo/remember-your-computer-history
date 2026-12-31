import AppKit
import RecorderCapture
import RecorderStore

/// Synthetic, inactive AppKit content only. Exercise the actual slot encoder
/// and reader, including the first incremental frame following a full fallback.
/// Spec: capture.md 窗口里记多少, 没记到或只记到一部分
/// Mechanism: the slots of a tree and how optional Help gives way under the budget.
@MainActor
func axResilienceChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let group = NSView(frame: item.text.frame)
        group.setAccessibilityElement(true)
        group.setAccessibilityRole(.group)
        item.window.contentView?.addSubview(group)
        func label(_ name: String) -> NSAccessibilityElement {
            let node = NSAccessibilityElement()
            node.setAccessibilityRole(.staticText)
            node.setAccessibilityValue(name)
            node.setAccessibilityWindow(item.window)
            node.setAccessibilityParent(group)
            return node
        }
        let name = "Synthetic AX Menu"
        let original = app.accessibilityMenuBar()
        let bar = NSAccessibilityElement()
        bar.setAccessibilityRole(.menuBar)
        bar.setAccessibilityParent(app)
        let entry = NSAccessibilityElement()
        entry.setAccessibilityRole(.menuBarItem)
        entry.setAccessibilityTitle(name)
        entry.setAccessibilityParent(bar)
        bar.setAccessibilityChildren([entry])
        app.setAccessibilityMenuBar(bar)
        defer { app.setAccessibilityMenuBar(original) }

        let sink = Sink()
        let session = CaptureSession(configuration: CaptureConfiguration(bundleIdentifiers: [bundle],
            recordContent: true, recordActions: true), sink: sink,
            source: .inProcess(bundleIdentifier: bundle, name: name))
        try session.start(at: epoch, pollingInterval: nil)
        @MainActor func click() throws -> Event {
            let count = sink.events.count
            try session.capture(window: item.window, target: item.button, action: .click(), at: epoch)
            guard sink.events.count > count, let event = sink.last, event.kind == "mouse.click" else {
                throw Failed(label: "missing synthetic click")
            }
            return event
        }

        var labels = (0..<512).map { label("Row-\($0)") }
        group.setAccessibilityChildren(labels)
        let originalFrame = try click()
        try check("optional menu is included under budget",
            originalFrame.mode == "fullTree" && originalFrame.text?.hasSuffix(" " + name) == true)
        labels.insert(label("Inserted-first"), at: 0)
        group.setAccessibilityChildren(labels)
        let shifted = try click()
        try check("a wholesale slot shift becomes one independent frame",
            shifted.mode == "fullTree" && shifted.text?.contains("Inserted-first") == true)
        labels[77].setAccessibilityValue("Edited-one")
        let edited = try click()
        let unchanged = try click()
        try check("sparse edits and no_change still use the shifted frame",
            edited.mode == "diffFromPrevious" && edited.text?.contains("Edited-one") == true &&
            unchanged.mode == "diffFromPrevious" && unchanged.text == "no_change")
        try checkReplay("replay preserves shifted and edited labels", data: [originalFrame, shifted, edited, unchanged].map(\.json), script: #"""
        import sys,json
        sys.path.insert(0,sys.argv[1])
        from ax_decode import Replay
        r=Replay()
        trees=[r.feed((1,), e['ax']) for e in json.load(sys.stdin)]
        def values(tree):
            return [tree[i].body for i in sorted(tree)]
        prev,added,edit,final=map(values, trees)
        assert len(added)==len(prev)+1 and edit==final
        assert sum(a!=b for a,b in zip(added,edit))==1
        assert any('Edited-one' in row for row in edit)
        assert any('Inserted-first' in row for row in edit)
        """#)

        // One enormous optional field must not hide a verified later sibling.
        labels[1].setAccessibilityHelp(String(repeating: "h", count: 16 * 1024 * 1024))
        labels[2].setAccessibilityHelp("Small help survives")
        labels[3].setAccessibilityValue("After-oversize")
        let reduced = try click()
        try check("skip only the oversized Help, retain smaller Help and later window values",
            reduced.body["localAXNodes"]?["helpOmitted"] != nil && reduced.body["localAXOmission"] == nil &&
            reduced.text?.contains("Small help survives") == true && reduced.text?.contains("After-oversize") == true)
        // This Help fits when its row is visited. The remaining labels later
        // push the complete frame over budget, so it must yield its space.
        labels[1].setAccessibilityHelp(String(repeating: "z", count: 16 * 1024 * 1024 - 8192))
        labels[512].setAccessibilityValue("Last-verified-label")
        let late = try click()
        try check("later mandatory values take priority over an earlier optional Help",
            late.body["localAXNodes"]?["helpOmitted"] != nil && late.body["localAXOmission"] == nil &&
            late.text?.contains("Last-verified-label") == true && late.text?.contains("zzzzzz") == false)
        labels[1].setAccessibilityHelp("Help restored")
        let restored = try click()
        try check("optional field returns without a stale omission",
            restored.body["localAXNodes"]?["helpOmitted"] == nil && restored.text?.contains("Help restored") == true)

        // This fixture has four other window slots. With one slot left the
        // two-row menu must be omitted as a pair, preserving the last leaf.
        let nodes = (0..<99_995).map { _ -> NSAccessibilityElement in
            let node = NSAccessibilityElement()
            node.setAccessibilityRole(.group)
            return node
        }
        nodes.last?.setAccessibilityLabel("Final-window-leaf")
        group.setAccessibilityChildren(nodes)
        let nearLimit = try click()
        try check("no room for the menu pair still leaves the whole window",
            nearLimit.body["localAXOmission"] == nil && nearLimit.text?.contains("Final-window-leaf") == true &&
            nearLimit.text?.contains(name) == false)
        let reads = item.text.reads
        nodes.last?.setAccessibilitySubrole(.secureTextField)
        let count = sink.events.count
        try session.capture(window: item.window, target: item.button, action: .click(), at: epoch)
        try check("an excluded last node vetoes the whole sample before reading values",
            sink.events.count == count && item.text.reads == reads && session.status.suppressedEventCount == 1)
        try session.stop(at: epoch)
    }
}
