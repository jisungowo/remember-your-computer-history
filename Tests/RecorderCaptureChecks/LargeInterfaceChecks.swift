import AppKit
import RecorderCapture
import RecorderStore

private typealias Record = [String: Any]

// Optional export for the pinned archive/restore bench. Only synthetic
// fixtures, only to a fresh subdirectory. copyItem refuses replacement.
/// Helper
private func exportURL(_ name: String) -> URL? {
    ProcessInfo.processInfo.environment["TEST_SYNTHETIC_BENCH"].map {
        URL(fileURLWithPath: $0, isDirectory: true).appendingPathComponent(name)
    }
}

/// Inspect only the hidden fixture's own AX server, independently of Snapshot.
/// Mechanism: the synthetic dialog itself.
@MainActor
private func measureDialog(depth: Int, paragraphs: [String], helps: [String]) throws {
    func read(_ node: AXUIElement, _ key: String) -> AnyObject? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, key as CFString, &value) == .success else { return nil }
        return value
    }
    let own = AXUIElementCreateApplication(getpid())
    guard let root = read(own, kAXFocusedWindowAttribute) else { throw Failed(label: "missing fixture") }
    var pending = [(root as! AXUIElement, 0)]
    var count = 0, maximum = 0, ends = 0, lines = [String](), hints = [String]()
    while let (node, level) = pending.popLast() {
        count += 1
        maximum = max(maximum, level)
        if let value = read(node, kAXValueAttribute) as? String {
            if value.hasPrefix("LineBegin") { lines.append(value) }
            if value == "SideEnd33" && level == depth { ends += 1 }
        }
        if let help = read(node, kAXHelpAttribute) as? String, help.hasPrefix("HintOnly") { hints.append(help) }
        for child in (read(node, kAXChildrenAttribute) as? [AXUIElement] ?? []).reversed() {
            pending.append((child, level + 1))
        }
    }
    print("SOURCE nodes=\(count) depth=\(maximum) leaf=\(ends) body=\(lines.count) chars=\(lines.joined().count) help=\(hints.count)")
    try check("independent AX confirms dialog dimensions and ordered content",
              count == 54 + depth && maximum == depth && ends == 1 && lines == paragraphs &&
              lines.joined().count == 5628 && hints == helps)
}

/// Spec: capture.md 窗口里记多少
@MainActor
func largeInterfaceChecks(_ app: FixtureApplication, flag: String) throws {
    try withHiddenWindow(app) { item in
        let group = NSView(frame: item.text.frame)
        group.setAccessibilityElement(true)
        group.setAccessibilityRole(.group)
        item.window.contentView?.addSubview(group)
        if flag == "--ax-words" { return try wordChecks(item, group) }
        if flag == "--ax-search" { return try searchChecks(item, group) }
        if flag == "--ax-capacity" { return try capacityChecks(item, group) }
        if flag == "--ax-boundaries" { return try boundaryChecks(item, group) }
        if flag == "--ax-guards" { return try guardChecks(item, group) }
        if flag == "--ax-overflow" || flag == "--ax-slow" {
            return try overflowChecks(item, group, slow: flag == "--ax-slow")
        }
        func child(_ role: NSAccessibility.Role, parent: AnyObject? = nil) -> NSAccessibilityElement {
            let node = NSAccessibilityElement()
            node.setAccessibilityRole(role)
            node.setAccessibilityParent(parent ?? group)
            node.setAccessibilityWindow(item.window)
            return node
        }
        let literalTrial = flag == "--ax-literal" || flag == "--ax-syntax"
        let dialog = flag == "--ax-deep" || flag == "--ax-small" || literalTrial
        let depth = flag == "--ax-deep" ? 75 : 11
        let wide = flag == "--ax-wide"
        var paragraphs: [String] = [], helps: [String] = []
        let huge = dialog || wide ? "" : String(repeating: "v", count: 4 * 1024 * 1024 + 1)
        var children: [NSAccessibilityElement] = []
        let end: NSAccessibilityElement
        if dialog {
            for i in 1...28 {
                let tag = String(format: "%02d", i), role = i.isMultiple(of: 2) ? "回答" : "提问"
                let line = "LineBegin\(tag) \(role)  " + String(repeating: "离线资料示例，比较可见对话和滚动区域中的既有正文。", count: 7) + " LineEnd\(tag)"
                let label = child(.staticText)
                label.setAccessibilityValue(line)
                paragraphs.append(line)
                children.append(label)
                if i <= 11 {
                    let button = child(.button)
                    button.setAccessibilityTitle("示例 " + tag)
                    button.setAccessibilityHelp("HintOnly" + tag)
                    helps.append("HintOnly" + tag)
                    children.append(button)
                }
            }
            for _ in 0..<12 { children.append(child(.group)) }
            var side = child(.group)
            side.setAccessibilityLabel("SideRoot")
            children.append(side)
            for index in 1...(depth - 3) {
                let next = child(.group, parent: side)
                next.setAccessibilityLabel("SideDepth\(index)")
                side.setAccessibilityChildren([next])
                side = next
            }
            end = child(.staticText, parent: side)
            side.setAccessibilityChildren([end])
        } else {
            if wide {
                for _ in 0..<8192 {
                    let row = child(.button)
                    row.setAccessibilityEnabled(true)
                    children.append(row)
                }
            } else {
                let data = child(.staticText)
                if flag == "--ax-help" { data.setAccessibilityHelp(huge) }
                else { data.setAccessibilityValue(huge) }
                children.append(data)
            }
            end = child(.staticText)
            end.setAccessibilityEnabled(false)
            children.append(end)
        }
        end.setAccessibilityValue("SideEnd33")
        group.setAccessibilityChildren(children)
        if dialog { try measureDialog(depth: depth, paragraphs: paragraphs, helps: helps) }
        if literalTrial {
            try literalChecks(app, item: item, group: group, children: children, leaf: end,
                              paragraphs: paragraphs, helps: helps, syntax: flag == "--ax-syntax")
            return
        }
        var times: [Int] = [], sizes: [Int] = []
        let segments = try storedEvents(exportTo: exportURL(flag), eventBytes: { sizes.append($0) }) { store in
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
            let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
            try session.start(at: epoch, pollingInterval: nil)
            for t in [0, 1, 2, 600, 601] {
                if t == 1 { end.setAccessibilityValue("SideNew33") }
                let start = ProcessInfo.processInfo.systemUptime
                try session.captureOwnAX(window: item.window, action: .click(), at: epoch.addingTimeInterval(Double(t)))
                times.append(Int(1000 * (ProcessInfo.processInfo.systemUptime - start)))
            }
            let finish = epoch.addingTimeInterval(602)
            try session.stop(at: finish)
            return finish
        }
        let clicks = segments.map { $0.events.filter { $0["kind"] as? String == "mouse.click" } }
        let first = clicks.first?.first ?? [:]
        let ax = first["ax"] as? [String: String]
        let text = ax?["text"] ?? ""
        print("ARCHIVE \(flag) ms=\(times) jsonl=\(sizes) clicks=\(clicks.map(\.count)) mode=\(ax?["mode"] ?? "nil") omission=\(first["localAXOmission"] ?? "none") bytes=\(text.utf8.count) body=\(paragraphs.filter { text.contains($0) }.count) help=\(helps.filter { text.contains($0) }.count) leaf=\(text.contains("SideEnd33")) oversized=\(!huge.isEmpty && text.utf8.count >= huge.utf8.count)")
        try check("clicks and strict standalone trees in both ten-minute segments",
                  clicks.map(\.count) == [3, 2] && clicks.allSatisfy { ($0[0]["ax"] as? Record)?["mode"] as? String == "fullTree" })
        try check("first full frame retains last leaf and oversized field",
                  text.contains("SideEnd33") && (huge.isEmpty || text.contains(huge)))
        try checkReplay("standalone click, no_change, leaf edit and isolated next segment", data: [
            "clicks": clicks, "lines": paragraphs, "hints": helps, "depth": dialog ? depth : 0, "wide": wide,
        ], script: #"""
        import sys,json
        sys.path.insert(0,sys.argv[1])
        from ax_decode import Replay
        d=json.load(sys.stdin)
        for s, events in enumerate(d["clicks"]):
            replay=Replay()
            for i,event in enumerate(events):
                ax=event['ax']
                tree=replay.feed((1,),ax)
                assert (i==(1 if s else 2))==(ax['text']=='no_change')
                rows=[tree[n].body for n in sorted(tree)]
                text='\n'.join(rows)
                leaf='SideNew33' if s or i>=1 else 'SideEnd33'
                assert text.count(leaf)==1
                if d['depth']:
                    assert any(leaf in n.body and n.depth==d['depth'] for n in tree.values())
                    assert 'SideRoot' in text and 'SideDepth'+str(d['depth']-3) in text
                    assert [line for row in rows for line in d['lines'] if line in row]==d['lines']
                    for hint in d['hints']:
                        assert sum('Help: '+hint in row and '示例 '+hint[-2:] in row for row in rows)==1
                if d['wide']:
                    ids=event['localAXNodes']
                    assert len(ids['enabled'])>=8192 and any(j>=8192 and leaf in rows[j] for j in ids['disabled'])
                if i==2: changed=tree
                if s: assert tree==changed
        """#)
    }
}

/// Spec: architecture.md 承诺
@MainActor
private func boundaryChecks(_ item: Fixture, _ group: NSView) throws {
    let node = NSAccessibilityElement()
    node.setAccessibilityRole(.textField)
    node.setAccessibilityParent(group)
    node.setAccessibilityWindow(item.window)
    group.setAccessibilityChildren([node])
    let accents = "\u{301}L\n~0 edited\t\r\\\"\u{0}汉👩🏽‍💻"
    let events = try storedEvents(exportTo: exportURL("split")) { store in
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
        let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
        try session.start(at: epoch, pollingInterval: nil)
        for split in [false, true, true, false] {
            node.setAccessibilityTitle(split ? "Alpha" : "Alpha, Value: Beta")
            node.setAccessibilityValue(split ? "Beta" : nil)
            node.setAccessibilityHelp(accents)
            try session.captureOwnAX(window: item.window, action: .click(), at: epoch)
        }
        try session.stop(at: epoch)
        return epoch
    }.flatMap(\.events).filter { $0["kind"] as? String == "mouse.click" }
    let texts = events.compactMap { ($0["ax"] as? Record)?["text"] as? String }
    let preserved = texts.first?.utf8.contains(Data("Help: \u{301}L".utf8)) == true
    print("FIELDS leadingMark=\(preserved) noChange=\(texts.map { $0 == "no_change" })")
    let hits = texts.filter { $0.contains("Alpha, Value: Beta") }.count
    print("SPLIT hits=\(hits)")
    try check("literal field syntax and combining mark stay distinct", hits == 3 && preserved &&
              texts.map { $0 == "no_change" } == [false, false, true, false])
    try checkReplay("no injected rows or edits and exact reversal", data: events, script: #"""
    import sys,json
    sys.path.insert(0,sys.argv[1])
    from ax_decode import Replay
    replay=Replay()
    a,b,c,d=[replay.feed((1,),e['ax']) for e in json.load(sys.stdin)]
    assert a==d and a!=b and b==c and a.keys()==b.keys()
    assert any('Alpha, Value: Beta' in n.body and 'Help: \u0301L\n~0 edited\t\r' in n.body for n in b.values())
    """#)
}

/// Mechanism: fields that a tree refuses.
@MainActor
private func guardChecks(_ item: Fixture, _ group: NSView) throws {
    for (name, length) in [("title", 16384), ("title", 16385), ("role", 128), ("role", 129)] {
        let sink = Sink(), session = local(sink)
        item.window.title = name == "title" ? String(repeating: "t", count: length) : "Public"
        group.setAccessibilityRole(name == "role" ? .init(rawValue: "AX" + String(repeating: "z", count: length - 2)) : .group)
        let before = item.text.reads
        try session.start(at: epoch, pollingInterval: nil)
        try session.capture(window: item.window, target: item.button, action: .click(), at: epoch)
        try session.stop(at: epoch)
        let click = sink.events.first { $0.kind == "mouse.click" }
        print("GUARD \(name) bytes=\(length) accepted=\(click != nil) reads=\(item.text.reads-before)")
        try check("invalid structural fields and oversized titles fail closed", length.isMultiple(of: 2)
                  ? click?.mode == "fullTree" : click == nil && item.text.reads == before)
    }
}

/// Spec: capture.md 没记到或只记到一部分
@MainActor
private func overflowChecks(_ item: Fixture, _ group: NSView, slow: Bool) throws {
    let data = NSAccessibilityElement()
    data.setAccessibilityRole(.staticText)
    data.setAccessibilityParent(group)
    data.setAccessibilityWindow(item.window)
    data.setAccessibilityValue(slow ? "small" : "Head33" + String(repeating: "\n", count: 8_400_000) + "Tail33")
    let children = (0..<26).map { i -> NSAccessibilityElement in
        let n = NSAccessibilityElement()
        n.setAccessibilityRole(.button)
        n.setAccessibilityTitle("Marker\(i)")
        n.setAccessibilityWindow(item.window)
        n.setAccessibilityParent(group)
        return n
    }
    group.setAccessibilityChildren([data] + children)
    let events = try storedEvents(exportTo: exportURL(slow ? "slow" : "escaped")) { store in
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
        let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
        try session.start(at: epoch, pollingInterval: nil)
        if slow {
            session.ownAXBatch = { names, values in
                if let i = names.firstIndex(of: kAXTitleAttribute), names.contains(kAXHelpAttribute),
                   (values[i] as? String)?.hasPrefix("Marker") == true {
                    Thread.sleep(forTimeInterval: 0.085)
                }
                return values
            }
        }
        try session.captureOwnAX(window: item.window, action: .click(), at: epoch)
        session.ownAXBatch = nil
        data.setAccessibilityValue("Recovered33")
        for t in [1.0, 2.0] {
            try session.captureOwnAX(window: item.window, action: .click(), at: epoch.addingTimeInterval(t))
        }
        try session.stop(at: epoch.addingTimeInterval(3))
        return epoch.addingTimeInterval(3)
    }.flatMap(\.events).filter { $0["kind"] as? String == "mouse.click" }
    let frames = events.compactMap { $0["ax"] as? [String: String] }
    print("OVERFLOW slow=\(slow) clicks=\(events.count) modes=\(frames.compactMap { $0["mode"] }) omission=\(events.first?["localAXOmission"] ?? "none")")
    // One text over the limit costs that text. Running out of time costs the rest.
    let gaps = events.map { ($0["missing"] as? [[String: Any]] ?? []).filter { $0["part"] as? String != "input" } }, gap = gaps.first
    try check("what fits is kept, and the gap is named",
              events.count == 3 && frames.count == 3 && events[0]["localAXOmission"] == nil && gap?.count == 1 &&
              gap?[0]["reason"] as? String == "overLimit" && gap?[0]["part"] as? String == (slow ? "interface" : "controls") &&
              frames[0]["text"]?.contains("Marker0") == true && frames[0]["text"]?.contains("Marker25") == !slow &&
              gaps.dropFirst().allSatisfy(\.isEmpty))
    try checkReplay("the frames after a gap still replay", data: frames, script: #"""
    import sys,json
    sys.path.insert(0,sys.argv[1])
    from ax_decode import Replay
    replay=Replay()
    first,second,third=[replay.feed((1,),frame) for frame in json.load(sys.stdin)]
    assert second==third and any('Recovered33' in node.body for node in second.values())
    assert any('Marker25' in node.body for node in second.values())
    """#)
}

/// Cross both projection limits independently. Use the AppKit source
/// so a machine's AX round-trip latency can't turn this into a timeout.
/// Spec: capture.md 不记什么, 没记到或只记到一部分
@MainActor
private func capacityChecks(_ item: Fixture, _ group: NSView) throws {
    for (name, count, deep, fits) in [("chain2000", 1999, true, true), ("chain8190", 8186, true, false),
                                       ("slots100000", 99996, false, true), ("slots100001", 99997, false, false)] {
        let nodes = (0..<count).map { _ -> NSAccessibilityElement in
            let n = NSAccessibilityElement()
            n.setAccessibilityRole(.group)
            return n
        }
        if deep {
            for (a, b) in zip(nodes, nodes.dropFirst()) { a.setAccessibilityChildren([b]) }
            group.setAccessibilityChildren([nodes[0]])
        } else { group.setAccessibilityChildren(nodes) }
        nodes[0].setAccessibilityLabel("Begin33")
        nodes[100].setAccessibilityLabel("Kept33")
        nodes.last?.setAccessibilityLabel("Past33")
        defer {
            group.setAccessibilityChildren([])
            if deep { for node in nodes { node.setAccessibilityChildren([]) } }
        }
        var sizes = [Int](), ms = 0
        let records = try storedEvents(exportTo: exportURL(name), eventBytes: { sizes.append($0) }) { store in
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
            let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
            try session.start(at: epoch, pollingInterval: nil)
            let start = ProcessInfo.processInfo.systemUptime
            try session.capture(window: item.window, target: item.button, action: .click(), at: epoch)
            ms = Int(1000 * (ProcessInfo.processInfo.systemUptime - start))
            let reads = item.text.reads
            nodes.last?.setAccessibilitySubrole(.secureTextField)
            try session.capture(window: item.window, target: item.button, action: .click(), at: epoch)
            try check("secure tail at \(name) vetoes before reading any value",
                      item.text.reads == reads && session.status.suppressedEventCount == 1)
            try session.stop(at: epoch)
            return epoch
        }.flatMap(\.events).filter { $0["kind"] as? String == "mouse.click" }
        let ax = records.first?["ax"] as? [String: String]
        print("CAPACITY \(name) ms=\(ms) jsonl=\(sizes) ax=\(ax?["mode"] ?? "nil") omission=\(records.first?["localAXOmission"] ?? "none")")
        let gap = (records.first?["missing"] as? [[String: Any]])?.first { $0["part"] as? String == "interface" }
        let shown = ax?["text"]?.split(separator: "\n").count ?? 0
        try check("complete, or cut with the number of controls left out, at \(name)",
                  records.count == 1 && ax?["mode"] == "fullTree" && records[0]["localAXOmission"] == nil &&
                  (fits ? gap == nil : gap?["reason"] as? String == "overLimit" && shown + (gap?["count"] as? Int ?? 0) == count + 4 &&
                   ax?["text"]?.contains("Begin33") == true && ax?["text"]?.contains("Past33") == false))
        if let ax, fits {
            try checkReplay("\(name) complete through last row", data: ["ax": ax, "count": count + 4], script: #"""
            import json,sys
            sys.path.insert(0,sys.argv[1])
            from ax_decode import Replay
            d=json.load(sys.stdin)
            tree=Replay().feed((1,),d['ax'])
            assert len(tree)==d['count'] and 'Past33' in tree[len(tree)-1].body
            """#)
        }
    }
}

/// Match the three clicks, intervening asynchronous update and shallow
/// branch from literal33a, using the inert own-process mouse callback.
/// Spec: architecture.md 承诺
@MainActor
private func literalChecks(_ app: FixtureApplication, item: Fixture, group: NSView,
                           children: [NSAccessibilityElement], leaf: NSAccessibilityElement,
                           paragraphs: [String], helps: [String], syntax: Bool) throws {
    let before = syntax ? "SideEnd33\n12 item in an outline" : "SideEnd33, Value: Invoice"
    let after = syntax ? "SideNew33\n~3 approximate count" : "SideNew33, Help: Invoice"
    group.setAccessibilityChildren([])
    app.fixtureFocus = item.button.cell
    app.fixtureHit = item.button.cell
    defer { app.fixtureHit = nil }
    let rows = try storedEvents(exportTo: exportURL(syntax ? "syntax" : "literal")) { store in
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
        let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle,
            permissionProvider: { CapturePermissions(accessibilityTrusted: true, secureInput: CapturePermissions.current().secureInput) }))
        try session.start(pollingInterval: nil)
        try session.captureOwnAX(window: item.window)
        try session.watchOwnAXChanges(window: item.window)
        group.setAccessibilityChildren(children)
        leaf.setAccessibilityValue(before)
        for i in 0..<3 {
            let tap = try session.watchOwnMouse(window: item.window)
            for type in [CGEventType.leftMouseDown, .leftMouseUp] { tap.event(type, try mouseValue(type)) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            if i == 0 {
                leaf.setAccessibilityValue(after)
                RunLoop.main.run(until: Date().addingTimeInterval(2.25))
            }
        }
        try session.stop()
        return Date()
    }.flatMap(\.events)
    let texts = rows.compactMap { ($0["ax"] as? Record)?["text"] as? String }
    let hits = [before, after, #"SideEnd33\u{002C} Value: Invoice"#, #"SideNew33\u{002C} Help: Invoice"#]
        .map { term in texts.filter { $0.contains(term) }.count }
    print("LITERAL hits=\(hits) frames=\(texts.count) noChange=\(texts.last == "no_change")")
    let initial = syntax ? "SideEnd33\n 12 item in an outline" : before
    try check("click, supplement and following click keep literals except the conflicting full-tree header",
              hits == (syntax ? [0, 2, 0, 0] : [1, 2, 0, 0]) && texts.count == 5 && texts.last == "no_change")
    try checkReplay("literal old/new/new with and without supplements", data: [
        "rows": rows, "lines": paragraphs, "hints": helps, "old": initial, "new": after, "raw": before, "syntax": syntax
    ], script: #"""
    import sys,json
    sys.path.insert(0,sys.argv[1])
    from ax_decode import Replay
    d=json.load(sys.stdin)
    for skip in (False,True):
        replay=Replay()
        i=0
        for row in d['rows']:
            if 'ax' not in row or skip and row['kind'].startswith('local.'): continue
            tree=replay.feed((1,),row['ax'])
            if row['kind']!='mouse.click': continue
            text='\n'.join(n.body for n in tree.values())
            assert all(text.count(t)==1 for t in d['lines']+d['hints'])
            assert len(tree)==65 and tree[64].depth==11
            assert (d['old'] in text)==(i==0) and (d['new'] in text)==(i>0)
            if d['syntax'] and i==0:
                assert tree[64].body.startswith('[fields v!')
                assert d['raw'] in tree[64].body.replace('\n ', '\n')
            i+=1
        assert i==3
    """#)
}

/// Spec: product.md 承诺和目标
@MainActor
private func searchChecks(_ item: Fixture, _ group: NSView) throws {
    let node = NSAccessibilityElement()
    node.setAccessibilityRole(.textField)
    node.setAccessibilityParent(group)
    node.setAccessibilityWindow(item.window)
    group.setAccessibilityChildren([node])
    let terms = ["First, ordinary", "A, Description: B", "C, Value: D", "E, Placeholder: F",
                 "G, Identifier: H", "I, URL: J", "K, Help: L", #"say "quoted""#, #"path\to\file"#,
                 "line one\nline two", "cell A\tcell B", "\u{301}Leading", "👩🏽‍💻", "A\r\nB",
                 "NUL\u{0}end", "line\u{2028}sep", "part\u{2029}sep", #"literal\nsequence"#]
    item.window.title = "Window, Value: Today"
    node.setAccessibilityTitle("Title, Help: Today")
    node.setAccessibilityHelp("Hint, URL: Today")
    let events = try storedEvents(exportTo: exportURL("search")) { store in
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
        let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
        try session.start(at: epoch, pollingInterval: nil)
        let body = terms.joined(separator: " | ")
        for value in [body, "A\n2 fake\n+\t1 edit\n~0 changed\n3\n 2 natural", "A\n 2 fake\n+\t1 edit\n~0 changed\n3\n  2 natural", body, body] {
            node.setAccessibilityValue(value)
            try session.captureOwnAX(window: item.window, action: .click(), at: epoch)
        }
        try session.stop(at: epoch)
        return epoch
    }.flatMap(\.events).filter { $0["kind"] as? String == "mouse.click" }
    let texts = events.compactMap { ($0["ax"] as? Record)?["text"] as? String }
    let bytes = Data((texts.first ?? "").utf8)
    let missing = terms.indices.filter { bytes.range(of: Data(terms[$0].utf8)) == nil }
    print("SEARCH terms=\(terms.count) missing=\(missing) changes=\(texts.map { $0 != "no_change" })")
    try check("literal prose in values, titles, Help and window titles", missing.isEmpty &&
              ["Window, Value: Today", "Title, Help: Today", "Hint, URL: Today"].allSatisfy {
                  bytes.range(of: Data($0.utf8)) != nil
              })
    try checkReplay("decoder-safe continuations and row-like lines remain distinct", data: events, script: #"""
    import json,sys
    sys.path.insert(0,sys.argv[1])
    from ax_decode import Replay,decode
    events=json.load(sys.stdin)
    replay=Replay()
    a,b,c,d,e=[replay.feed((1,),row['ax']) for row in events]
    assert a==d==e and b!=c and len(a)==5 and a.keys()==b.keys()==c.keys()
    assert events[1]['ax']['mode']=='fullTree' and 'A\n 2 fake\n+\t1 edit\n~0 changed' in events[1]['ax']['text']
    assert events[2]['ax']['mode']=='fullTree'
    assert b[4].body.split('] ',1)[1]==c[4].body.split('] ',1)[1]
    assert len(decode(events[3]['ax']).changed)==1
    assert events[4]['ax']['text']=='no_change'
    """#)
}

// The 18 synthetic AX values in the independent word34 trial. JSON keeps
// invisible whitespace and scalar spelling reproducible in source review.
/// Spec: capture.md 窗口里记多少
@MainActor
private func wordChecks(_ item: Fixture, _ group: NSView) throws {
    let source = #"""
    ["Probe01, Value: Invoice","Probe02, Help: Invoice","Probe03, Description: Stage","Probe04, URL: appendix","Probe05, Identifier: Token","Probe06, Placeholder: Type","Probe07, ordinary text","Probe08\tmiddle","Probe09\nsecond line","Probe10\u00a0tail","Probe11 \"draft\"","Probe12\\local","Probe13\\u{002C} Value: Text","Probe14, Value: A, Help: B","Probe15  hold  space","Probe16e\u0301","Probe17_\u200d_","Probe18\r\nnext"]
    """#
    let terms = try JSONDecoder().decode([String].self, from: Data(source.utf8))
    let labels = terms.map { text -> NSAccessibilityElement in
        let n = NSAccessibilityElement()
        n.setAccessibilityRole(.staticText)
        n.setAccessibilityWindow(item.window)
        n.setAccessibilityParent(group)
        n.setAccessibilityValue(text)
        return n
    }
    let events = try storedEvents(exportTo: exportURL("words")) { store in
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
        let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
        try session.start(at: epoch, pollingInterval: nil)
        try session.captureOwnAX(window: item.window, at: epoch)
        group.setAccessibilityChildren(labels)
        try session.captureOwnAX(window: item.window, action: .click(), at: epoch)
        try session.stop(at: epoch)
        return epoch
    }.flatMap(\.events).filter { $0["kind"] as? String == "mouse.click" }
    let bytes = Data(((events.first?["ax"] as? Record)?["text"] as? String ?? "").utf8)
    let hits = terms.indices.filter { bytes.range(of: Data(terms[$0].utf8)) != nil }.map { $0 + 1 }
    print("WORDS hits=\(hits.count)/18 indices=\(hits)")
    try checkReplay("18 literal values each remain one independent row", data: ["events": events, "terms": terms], script: #"""
    import json,sys
    sys.path.insert(0,sys.argv[1])
    from ax_decode import Replay
    d=json.load(sys.stdin)
    event,=d['events']
    tree=Replay().feed((1,),event['ax'])
    assert len(tree)==22
    assert all(t.encode() in tree[i+4].body.encode() for i,t in enumerate(d['terms']))
    """#)
    try check("18/18 word34 values literally searchable", hits == Array(1...18))
}
