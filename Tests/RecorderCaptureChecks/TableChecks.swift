import AppKit
import ApplicationServices
import Carbon.HIToolbox
import RecorderCapture
import RecorderStore

private final class TableSource: NSObject, NSTableViewDataSource {
    func numberOfRows(in tableView: NSTableView) -> Int { 8 }
    func tableView(_ tableView: NSTableView, objectValueFor tableColumn: NSTableColumn?, row: Int) -> Any? {
        "identical cell"
    }
}

private final class LabeledRows: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { 12 }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        NSTextField(labelWithString: "Row-\(row)")
    }
}

/// Spec: capture.md 记录项, 不记什么
/// Mechanism: the positions of selected rows.
@MainActor
func tableChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let model = TableSource()
        let table = NSTableView(frame: NSRect(x: 0, y: 0, width: 300, height: 180))
        table.addTableColumn(NSTableColumn(identifier: .init("Column")))
        table.allowsMultipleSelection = true
        table.dataSource = model
        defer { withExtendedLifetime(model) {} }
        fixture.window.contentView?.addSubview(table)
        app.fixtureFocus = table
        table.reloadData()
        table.layoutSubtreeIfNeeded()
        @MainActor func tracking(_ sink: EventSink, content: Bool = true) -> CaptureSession {
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: content,
                                              recordTableRowIndices: true)
            return CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: bundle))
        }
        table.selectRowIndexes([0], byExtendingSelection: false)
        let defaultSink = Sink(), defaultSession = local(defaultSink)
        var indexReads = 0
        defaultSession.ownAXBatch = { names, values in
            if names.contains(kAXIndexAttribute) { indexReads += 1 }
            return values
        }
        try defaultSession.start(pollingInterval: nil)
        try defaultSession.captureOwnAX(window: fixture.window)
        try check("default schema keeps selectedItems without extra fields or index probes",
                  indexReads == 0 && defaultSink.last?.body["selection"]?["selectedItems"] != nil &&
                  defaultSink.last?.body["selection"]?["localRowIndices"] == nil)
        try defaultSession.stop()

        let sequence = [[0], [1], [7], [2], [2, 4], [3, 5], []]
        for content in [true, false] {
            let segments = try storedEvents { store in
                let session = tracking(store, content: content)
                try session.start(at: epoch, pollingInterval: nil)
                for indices in sequence {
                    table.selectRowIndexes(IndexSet(indices), byExtendingSelection: false)
                    guard Array(table.selectedRowIndexes) == indices else { throw Failed(label: "table fixture selection") }
                    try session.captureOwnAX(window: fixture.window, at: epoch)
                    try session.captureOwnAX(window: fixture.window, at: epoch)
                }
                try session.stop(at: epoch)
                return epoch
            }
            let records = segments.flatMap(\.events)
            let selections = records.compactMap { $0["selection"] as? [String: Any] }
            let label = content ? "content" : "metadata"
            try check("\(label) one selection per change, one full tree, no idle duplicates",
                      selections.count == sequence.count && records.count == sequence.count + 3 &&
                      records.filter { $0["ax"] != nil }.count == 1)
            for (selection, indices) in zip(selections, sequence) {
                let rows = selection["selectedItems"] as? [[String: String]]
                if indices.isEmpty {
                    try check("\(label) clearing omits both arrays",
                              selection["selectedItems"] == nil && selection["localRowIndices"] == nil)
                } else {
                    try check("\(label) selectedItems and verified row positions \(indices)",
                              selection["localRowIndices"] as? [Int] == indices && rows?.count == indices.count &&
                              rows?.allSatisfy { $0["role"] == kAXRowRole && $0["subrole"] == kAXTableRowSubrole &&
                                  $0["identifier"] == nil && $0["value"] == nil } == true)
                }
            }
            if !content {
                let data = try JSONSerialization.data(withJSONObject: records)
                try check("metadata has no cell text", !String(decoding: data, as: UTF8.self).contains("identical cell"))
            }
        }

        table.selectRowIndexes([2, 4], byExtendingSelection: false)
        for (name, bad): (String, AnyObject) in [
            ("absent", NSNull()), ("negative", NSNumber(value: -1)), ("boolean", NSNumber(value: true)),
            ("floating point", NSNumber(value: 4.0)), ("wrong slot", NSNumber(value: 7)),
            ("duplicate", NSNumber(value: 2)), ("selection changed", NSNull())
        ] {
            let sink = Sink(), session = tracking(sink)
            var visits = 0
            session.ownAXBatch = { names, values in
                var altered = values
                if names == [kAXIndexAttribute, kAXWindowAttribute] {
                    visits += 1
                    if visits == 2 && name != "selection changed" { altered[0] = bad }
                }
                if name == "selection changed" && names == [kAXSelectedRowsAttribute, kAXWindowAttribute] {
                    altered[0] = NSNull()
                }
                return altered
            }
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: fixture.window)
            let selection = sink.last?.body["selection"]
            try check("\(name) evidence omits all positions and preserves descriptors",
                      visits == 2 && selection?["selectedItems"] != nil && selection?["localRowIndices"] == nil)
            try session.stop()
        }

        let sink = Sink(), session = tracking(sink)
        session.ownAXBatch = defaultSession.ownAXBatch
        fixture.text.setAccessibilitySubrole(.secureTextField)
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: fixture.window)
        try check("secure sibling blocks the table before row lookup",
                  indexReads == 0 && sink.events.count == 1 && sink.suppressed.count == 1)
        try session.stop()

        // Host controls can expose NSAccessibilityElement rows directly.
        // Use the selected-items order even when it differs from the sort order.
        fixture.text.setAccessibilitySubrole(nil)
        table.removeFromSuperview()
        let host = NSView(frame: table.frame)
        fixture.window.contentView?.addSubview(host)
        host.setAccessibilityElement(true)
        host.setAccessibilityRole(.table)
        let rows = (0..<3).map { index in
            let row = NSAccessibilityElement()
            row.setAccessibilityRole(.row)
            row.setAccessibilitySubrole(.tableRow)
            row.setAccessibilityIndex(index)
            row.setAccessibilityParent(host)
            row.setAccessibilityWindow(fixture.window)
            return row
        }
        host.setAccessibilityRows(rows)
        host.setAccessibilityChildren(rows)
        host.setAccessibilitySelectedRows([rows[2], rows[0]])
        let localSink = Sink(), localSession = tracking(localSink)
        try localSession.start(pollingInterval: nil)
        try localSession.capture(window: fixture.window, target: host)
        try check("host accessibility rows preserve descriptor order",
                  localSink.last?.body["selection"]?["localRowIndices"] == .array([.int(2), .int(0)]))
        host.setAccessibilitySelectedRows([rows[1]])
        rows[1].setAccessibilityIndex(0)
        try localSession.capture(window: fixture.window, target: host)
        try check("host row mismatch drops positions",
                  localSink.events.count == 4 && localSink.last?.body["selection"]?["localRowIndices"] == nil)
        try localSession.stop()
        host.removeFromSuperview()
        try tableActionChecks(app, window: fixture.window)
    }
}

/// Spec: capture.md 记录项, 共同字段
/// Mechanism: the positions of selected rows.
@MainActor
private func tableActionChecks(_ app: FixtureApplication, window: NSWindow) throws {
    let model = LabeledRows()
    defer { withExtendedLifetime(model) {}; app.fixtureHit = nil }
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 280, height: 150))
    let table = NSTableView(frame: scroll.bounds)
    table.dataSource = model
    table.delegate = model
    table.rowHeight = 20
    table.allowsMultipleSelection = true
    table.addTableColumn(NSTableColumn(identifier: .init("Words")))
    scroll.documentView = table
    window.contentView?.addSubview(scroll)
    table.reloadData()
    scroll.layoutSubtreeIfNeeded()
    table.layoutSubtreeIfNeeded()
    app.fixtureFocus = table
    func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.07)) }
    drain()
    func expectedTitle() -> String {
        let range = table.rows(in: table.visibleRect)
        return (range.location..<NSMaxRange(range)).map { "Row-\($0)" }.joined(separator: " ")
    }
    for content in [true, false] {
        let sink = Sink()
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: content, recordActions: true,
                                          recordKeyboard: true)
        let session = CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: bundle) {
            CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
        })
        try session.start(pollingInterval: nil)
        table.deselectAll(nil)
        try session.captureOwnAX(window: window)
        let mouse = try session.watchOwnMouse(window: window)
        let commands = try session.ownKeyboard()
        let title = expectedTitle()
        for i in [0, 1] {
            guard let label = table.view(atColumn: 0, row: i, makeIfNecessary: true) as? NSTextField else {
                throw Failed(label: "visible table cell")
            }
            app.fixtureHit = label.cell
            mouse.event(.leftMouseDown, try mouseValue(.leftMouseDown))
            table.selectRowIndexes([i], byExtendingSelection: false)
            mouse.event(.leftMouseUp, try mouseValue(.leftMouseUp))
            drain()
            let hit = sink.last?.body["mouse"]?["target"]
            try check("content=\(content) click on static text identifies verified row \(i)",
                      sink.last?.kind == "mouse.click" && hit?["role"] == .string("AXRow") &&
                      hit?["subrole"] == .string("AXTableRow") &&
                      hit?["title"] == (content ? .string("Row-\(i)") : nil) && hit?["value"] == nil)
            let marks = sink.last?.text?.split(separator: "\n").filter { $0.hasSuffix(" selected") }.count
            try check("row and cell have independent selected marks in the AX difference", marks == 2)
            try session.captureOwnAX(window: window)
            let items = sink.last?.body["selection"]?["selectedItems"]
            guard case .array(let rows) = items else { throw Failed(label: "missing selected rows") }
            try check("selected item and row click retain independent scope and labels",
                      sink.last?.kind == "local.selection_changed" && sink.last?.body["localContext"] == .string("rowClick") &&
                      rows.count == 1 && rows[0]["title"] == (content ? .string("Row-\(i)") : nil))
        }
        commands(.keyDown, try commandValue(kVK_DownArrow, [.maskShift]))
        table.selectRowIndexes([1, 2], byExtendingSelection: false)
        drain()
        let arrow = sink.last?.body["keyboard"]
        try check("content=\(content) Shift-Down has a table target, visible-row title and no AX",
                  sink.last?.kind == "keyboard.shortcut" && sink.last?.mode == nil &&
                  arrow?["keyEquivalent"] == .string("down_arrow") && arrow?["modifiers"] == .array([.string("shift")]) &&
                  arrow?["target"]?["role"] == .string("AXTable") &&
                  arrow?["target"]?["title"] == (content ? .string(title) : nil))
        try session.captureOwnAX(window: window)
        try check("the two selected rows follow the navigation but do not become a second shortcut",
                  sink.last?.kind == "local.selection_changed" &&
                  sink.last?.body["localContext"] == .string("keyboardNavigation") &&
                  sink.events.filter { $0.kind == "keyboard.shortcut" }.count == 1)
        table.selectRowIndexes([3, 4], byExtendingSelection: false)
        try session.captureOwnAX(window: window)
        func titles(_ event: Event?) -> [String]? {
            guard case .array(let items) = event?.body["selection"]?["selectedItems"], items.count == 2 else { return nil }
            return items.compactMap { $0["title"]?.text }
        }
        try check("same-count table selections preserve both ordered labels only with content enabled",
                  sink.last?.kind == "selection.changed" &&
                  titles(sink.events.dropLast().last) == (content ? ["Row-1", "Row-2"] : []) &&
                  titles(sink.last) == (content ? ["Row-3", "Row-4"] : []))
        commands(.keyDown, try commandValue(kVK_DownArrow))
        drain()
        table.selectRowIndexes([5], byExtendingSelection: false)
        try session.captureOwnAX(window: window)
        try check("a different row set just after an arrow retains independent selection status",
                  sink.last?.kind == "selection.changed" && sink.last?.body["localContext"] == nil)
        app.fixtureHit = table
        mouse.event(.leftMouseDown, try mouseValue(.leftMouseDown))
        table.deselectAll(nil)
        mouse.event(.leftMouseUp, try mouseValue(.leftMouseUp))
        drain()
        let blank = sink.last?.body["mouse"]?["target"]
        try check("empty table click retains only its native table descriptor",
                  sink.last?.kind == "mouse.click" && blank?["role"] == .string("AXTable") &&
                  blank?["title"] == nil && blank?["value"] == nil)
        try session.captureOwnAX(window: window)
        try check("verified table clear is recorded without inventing a selected row",
                  sink.last?.kind == "local.selection_changed" && sink.last?.body["localContext"] == .string("rowClick") &&
                  sink.last?.body["selection"]?["selectedItems"] == nil)
        if content {
            scroll.setFrameSize(NSSize(width: 280, height: 95))
            scroll.layoutSubtreeIfNeeded()
            table.layoutSubtreeIfNeeded()
            drain()
            commands(.keyDown, try commandValue(kVK_DownArrow))
            drain()
            try check("title follows a different visible range with no fixed row count",
                      expectedTitle() != title && sink.last?.body["keyboard"]?["target"]?["title"] == .string(expectedTitle()))
        } else {
            let leak = try sink.contains("Row-")
            try check("metadata-only click, navigation, tree and selections contain no cell value", !leak)
        }
        try session.stop()
    }
}
