import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

private final class DividedLabel: NSView {
    var shifted = false
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .textField }
    override func accessibilityTitle() -> String? { shifted ? "Order" : "Order sample" }
    override func accessibilityValue() -> Any? { shifted ? "sample 73" : "73" }
    override func accessibilityChildren() -> [Any]? { [] }
}

/// Spec: capture.md 窗口里记多少
@MainActor
func adjacentFieldChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let window = item.window
        let input = NSTextField(frame: NSRect(x: 5, y: 130, width: 150, height: 28))
        input.placeholderString = "WriteSoon"
        input.isEditable = false
        input.isSelectable = false
        let split = DividedLabel(frame: NSRect(x: 5, y: 165, width: 240, height: 28))
        window.contentView?.addSubview(input)
        window.contentView?.addSubview(split)
        app.fixtureFocus = item.button.cell
        for system in [true, false] {
            var slots = [String]()
            let rows = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
                let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
                session.ownAXBatch = { names, values in
                    if let p = names.firstIndex(of: kAXPlaceholderValueAttribute),
                       let v = names.firstIndex(of: kAXValueAttribute), values[p] as? String == "WriteSoon" {
                        slots.append(values[v] as? String ?? "missing")
                    }
                    return values
                }
                try session.start(at: epoch, pollingInterval: nil)
                for changed in [false, true, false, false] {
                    input.stringValue = changed ? "WriteSoon" : ""
                    split.shifted = changed
                    if system { try session.captureOwnAX(window: window, action: .click(), at: epoch) }
                    else { try session.capture(window: window, target: item.button, action: .click(), at: epoch) }
                }
                try session.stop(at: epoch)
                return epoch
            }.flatMap(\.events)
            let frames = rows.compactMap { ($0["ax"] as? [String: String])?["text"] }
            let edits = frames.dropFirst().map { $0.split(separator: "\n").filter { $0.first == "~" }.count }
            print("FIELDS system=\(system) changedRows=\(edits)")
            if system { try check("native AX batch saw the distinct placeholder and value slots", slots == ["", "WriteSoon", "", ""]) }
            try check("two adjacent field changes and their reversal survive the diff", edits == [0, 2, 2, 0])
            try checkReplay("placeholder versus value and title versus value round-trip without touching the clicked target",
                            data: rows, script: #"""
            import json,sys
            sys.path.insert(0,sys.argv[1])
            from ax_decode import Replay
            replay=Replay()
            rows=json.load(sys.stdin)[1:-1]
            assert [r['kind'] for r in rows]==['local.interface_snapshot']+['mouse.click']*4
            for i,r in enumerate(rows):
                nodes=replay.feed((r['app']['processIdentifier'],r['window']['windowID']),r['ax'])
                [draft]=[n.body for n in nodes.values() if 'WriteSoon' in n.body]
                [order]=[n.body for n in nodes.values() if 'Order' in n.body]
                assert ('Value: WriteSoon' if i==2 else 'Placeholder: WriteSoon') in draft and draft.count('WriteSoon')==1
                assert ('Order, Value: sample 73' if i==2 else 'Order sample, Value: 73') in order
                if i: assert r['mouse']==rows[1]['mouse'] and r['mouse']['target']['role']=='AXButton'
            """#)
        }
    }
}

/// A document much taller than its viewport. Keep the controls separate so
/// the replay check can verify every Help against its own exact row.
@MainActor
private final class Conversation: NSView {
    override var isFlipped: Bool { true }
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 100))
    var messages = [String]()
    var annotations = [[String]]()

    func install(in window: NSWindow, count: Int, buttons: Bool) {
        frame = NSRect(x: 0, y: 0, width: 350, height: count * 62)
        if scroll.superview == nil {
            scroll.documentView = self
            window.contentView?.addSubview(scroll)
        }
        for n in messages.count..<count {
            let token = String(format: "%03d", n)
            let value = "Start\(token) " + String(repeating: "离线消息🌳 ", count: n == 4 ? 800 : n + 1) + "End\(token)"
            let row = NSTextField(wrappingLabelWithString: value)
            row.frame = NSRect(x: 0, y: n * 62, width: 340, height: 34)
            addSubview(row)
            messages.append(value)
            if buttons {
                guard n.isMultiple(of: 3) else { continue }
                let button = NSButton(title: "Show\(token)", target: nil, action: nil)
                button.frame = NSRect(x: 0, y: n * 62 + 34, width: 120, height: 22)
                addSubview(button)
                button.setAccessibilityHelp("Hint\(token)")
                annotations.append([button.title, "Hint\(token)"])
            } else {
                row.setAccessibilityHelp("Hint\(token)")
                annotations.append([value, "Hint\(token)"])
            }
        }
        window.contentView?.layoutSubtreeIfNeeded()
    }
}

/// Spec: capture.md 记哪些窗口
/// Mechanism: how many times a window is looked at again after an action.
@MainActor
func delayedInterfaceChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { item in
        let window = item.window
        app.fixtureFocus = item.button.cell
        app.fixtureHit = item.button.cell
        defer { app.fixtureHit = nil }
        let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false)
        func drain(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        @MainActor func click(_ session: CaptureSession) throws {
            let tap = try session.watchOwnMouse(window: window)
            for type in [CGEventType.leftMouseDown, .leftMouseUp] { tap.event(type, try mouseValue(type)) }
            drain(0.05)
        }
        let sheet = Conversation()
        let firstBatch = 8
        defer { sheet.scroll.documentView = nil }
        let status = NSTextField(labelWithString: "Waiting")
        status.frame = NSRect(x: 120, y: 110, width: 200, height: 24)
        window.contentView?.addSubview(status)
        let rows = try storedEvents { store in
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
            let session = CaptureSession(configuration: config, sink: store,
                                         source: .inProcess(bundleIdentifier: bundle, permissionProvider: { granted }))
            var treeReads = 0
            session.ownAXBatch = { names, values in
                if names.contains(kAXHelpAttribute), values.first as? String == kAXWindowRole { treeReads += 1 }
                return values
            }
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            var notices = 0
            try session.watchOwnAXChanges(window: window, valueNoticed: { notices += 1 })
            try click(session)
            let start = ContinuousClock.now
            drain(1.1)
            sheet.install(in: window, count: firstBatch, buttons: true)
            status.stringValue = "First batch"
            drain(1.4)
            print("LOAD wait=\(start.duration(to: .now)) notices=\(notices) rowsBeforeNextAction=\(session.status.eventCount)")
            try check("updating an unfocused status label delivered a real AX value notice", notices > 0)
            try check("a delayed, non-editing window load survives without another action", session.status.eventCount == 4)
            let before = treeReads
            drain(0.4)
            sheet.install(in: window, count: 23, buttons: true)
            status.stringValue = "Ready"
            drain(1.6)
            print("STAGED notices=\(notices) rowsBeforeNextAction=\(session.status.eventCount) reads=\(treeReads - before)")
            try check("a second batch arriving after the first snapshot is retained as its own observation",
                      session.status.eventCount == 5 && treeReads == before + 1)
            drain(2.15)
            try check("observed growth cannot start an unbounded refresh loop", treeReads == before + 1)
            try click(session)
            drain(2.4)
            try check("unchanged follow-up adds no event or suppression", session.status.eventCount == 6 &&
                      session.status.suppressedEventCount == 0)
            try session.stop()
            return Date()
        }.flatMap(\.events)
        try checkReplay("the click stays early, a separate full tree carries every late node, both playback paths agree",
                        data: ["events": rows, "first": firstBatch, "messages": sheet.messages, "annotations": sheet.annotations], script: #"""
        import json,sys
        sys.path.insert(0,sys.argv[1])
        from ax_decode import Replay
        from segment_profile import FACTS
        t=json.load(sys.stdin)
        rows=t['events'][1:-1]
        assert [r['kind'] for r in rows]==['local.interface_snapshot','mouse.click']+['local.interface_snapshot']*2+['mouse.click']
        assert set(rows[2])-{'localAXNodes','localAXNodesUnchanged'}-set(FACTS)=={'id','kind','timestamp','window','app','ax'}
        assert rows[1]['timestamp']<rows[2]['timestamp']<rows[3]['timestamp']
        assert len({(r['app']['processIdentifier'],r['window']['windowID']) for r in rows})==1
        for include in [True,False]:
            replay=Replay()
            for i,r in enumerate(rows):
                if r['kind']=='local.interface_snapshot' and not include: continue
                fields=list(replay.feed((r['app']['processIdentifier'],r['window']['windowID']),r['ax']).values())
                if i<2:
                    assert not any('Start' in x.body or 'Hint' in x.body for x in fields)
                    continue
                lines=[n.body for n in fields]
                label='First batch' if i==2 else 'Ready'
                messages=t['messages'][:t['first']] if i==2 else t['messages']
                assert any(label in x for x in lines) and not any('Waiting' in x for x in lines)
                assert sum('Start' in x for x in lines)==len(messages)
                assert all(x in row for x,row in zip(messages,[l for l in lines if 'Start' in l]))
                for title,help in t['annotations']:
                    assert sum(title in x and help in x for x in lines)==(int(title[-3:]) < len(messages))
        """#)
        // Same real hidden window, independent sessions. No focus change,
        // polling or second action is needed to exercise the revalidation.
        var later = false, finalBatch = false
        let staged = ["then private", "then pause", "then action", "then revoke", "then secure", "then focus loss"]
        var cases = [(String, CaptureSession, Sink, () -> Int)]()
        for name in ["metadata", "paused", "stopped", "private", "excluded", "revoked", "secure input",
                     "secure sibling", "lost focus", "lost window", "changed page", "valid"] + staged {
            let sink = Sink()
            let session = local(sink, content: name != "metadata", excluded: ["Blocked"], permissions: {
                if !later { return granted }
                return CapturePermissions(accessibilityTrusted: name != "revoked" && !(finalBatch && name == "then revoke"),
                                          secureInput: name == "secure input" || finalBatch && name == "then secure")
            })
            var batches = 0
            session.ownAXBatch = { names, values in
                if name == "changed page", let url = names.firstIndex(of: kAXURLAttribute) {
                    var changed = values
                    changed[url] = URL(string: "https://fixture.invalid/same?view=" + (later ? "next" : "initial"))! as NSURL
                    return changed
                }
                guard later else { return values }
                if names.contains(kAXHelpAttribute) { batches += 1 }
                var adjusted = values
                if name == "lost focus" || finalBatch && name == "then focus loss",
                   let i = names.firstIndex(of: kAXFocusedUIElementAttribute) { adjusted[i] = NSNull() }
                if name == "lost window", let i = names.firstIndex(of: kAXFocusedWindowAttribute) { adjusted[i] = NSNull() }
                if let i = names.firstIndex(of: kAXTitleAttribute) {
                    if name == "private" || finalBatch && name == "then private" { adjusted[i] = "Private Window" as NSString }
                    if name == "excluded" { adjusted[i] = "Blocked" as NSString }
                }
                if name == "secure sibling", names.contains(kAXChildrenAttribute), let i = names.firstIndex(of: kAXSubroleAttribute),
                   values.first as? String == kAXTextAreaRole { adjusted[i] = kAXSecureTextFieldSubrole as NSString }
                return adjusted
            }
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            try click(session)
            guard sink.last?.kind == "mouse.click" else { throw Failed(label: "missing click before \(name)") }
            if name == "paused" { session.pause(); session.resume() }
            if name == "stopped" { try session.stop() }
            cases.append((name, session, sink, { batches }))
        }
        later = true
        let extra = NSTextField(labelWithString: "First addition")
        extra.frame = NSRect(x: 0, y: 105, width: 100, height: 24)
        window.contentView?.addSubview(extra)
        item.button.setAccessibilityHelp("LaterMessage")
        drain(2.4)
        var checkpoints = [String: Int]()
        for (name, session, sink, reads) in cases {
            let valid = name == "valid" || staged.contains(name)
            try check("follow-up rechecks \(name)", (reads() > 0) == valid &&
                      sink.events.filter { $0.text?.contains("LaterMessage") == true }.map(\.kind) ==
                      (valid ? ["local.interface_snapshot"] : []))
            if !staged.contains(name) { try session.stop(); continue }
            if name == "then pause" { session.pause(); session.resume() }
            if name == "then action" {
                try session.captureOwnAX(window: window, action: .click())
                try check("an intervening action is self-contained even before the final check",
                          sink.last?.kind == "mouse.click" && sink.last?.mode == "fullTree")
            }
            checkpoints[name] = reads()
        }
        finalBatch = true
        extra.stringValue = "NewerContent"
        drain(2.4)
        for (name, session, sink, reads) in cases where staged.contains(name) {
            try check("final check retires on \(name.dropFirst(5))", reads() == checkpoints[name] &&
                      !sink.events.contains { $0.text?.contains("NewerContent") == true })
            try session.stop()
        }
    }
}

/// Spec: capture.md 窗口里记多少
/// Mechanism: Help as an optional part of a row.
@MainActor
func helpChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let button = item.button, window = item.window
        button.setAccessibilityIdentifier("fixture.open")
        button.setAccessibilityLabel("Open detail")
        app.fixtureFocus = button.cell
        for (system, buttons, count) in [(true, true, 37), (true, false, 15), (false, true, 19), (false, false, 9)] {
            let sheet = Conversation()
            defer {
                sheet.scroll.removeFromSuperview()
                sheet.scroll.documentView = nil
                button.setAccessibilityHelp(nil)
            }
            let a = "PriorAnnotation"
            let b = "Updated " + String(repeating: "说明β ", count: 2500) + "FinalMarker"
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
            var batches = 0
            let records = try storedEvents { store in
                let session = CaptureSession(configuration: config, sink: store,
                                             source: .inProcess(bundleIdentifier: bundle))
                session.ownAXBatch = { keys, values in
                    if keys.contains(kAXHelpAttribute) && keys.contains(kAXValueAttribute) { batches += 1 }
                    return values
                }
                try session.start(at: epoch, pollingInterval: nil)
                @MainActor func sample(_ action: CaptureAction?) throws {
                    if system { try session.captureOwnAX(window: window, action: action, at: epoch) }
                    else { try session.capture(window: window, target: button, action: action, at: epoch) }
                }
                try sample(nil)
                sheet.install(in: window, count: count, buttons: buttons)
                for hint in [a, b, nil, nil] {
                    button.setAccessibilityHelp(hint)
                    try sample(.click())
                }
                try session.stop(at: epoch)
                return epoch
            }.flatMap(\.events)
            let frames = records.compactMap { $0["ax"] as? [String: String] }
            let text = frames.dropFirst().first?["text"] ?? ""
            let messages = sheet.messages.filter { text.utf8.firstRange(of: $0.utf8) != nil }.count
            let hints = sheet.annotations.filter { text.contains($0[1]) }.count
            print("HELP system=\(system) buttons=\(buttons) exact=\(messages)/\(count) hints=\(hints)/\(sheet.annotations.count) batches=\(batches)")
            try check("every complete message, including those outside the viewport", messages == count)
            try check("every Help reaches the stored tree on its own node", hints == sheet.annotations.count)
            try check("Help shares the content batch only on the AX path", system ? batches > count : batches == 0)
            try check("an unchanged sample emits no new difference", frames.count == 5 && frames.last?["text"] == "no_change")
            try checkReplay("stored diff and replay preserve order, attachment, replacement and removal", data: [
                "rows": records, "messages": sheet.messages, "annotations": sheet.annotations, "first": a, "second": b
            ], script: #"""
            import json,sys
            sys.path.insert(0,sys.argv[1])
            from ax_decode import Replay,decode
            t=json.load(sys.stdin)
            rows=t['rows'][1:-1]
            assert [x['kind'] for x in rows]==['local.interface_snapshot']+['mouse.click']*4
            def inspect(lines):
                values=[v for v in lines if 'Start' in v]
                assert len(values)==len(t['messages'])
                assert all(v.count(expected)==1 for v,expected in zip(values,t['messages']))
                assert sum(v.count('Hint') for v in lines)==len(t['annotations'])
                for title,hint in t['annotations']:
                    same=[v for v in lines if title in v]
                    assert len(same)==1 and same[0].count(hint)==1
            assert len({r['window']['windowID'] for r in rows})==1
            replay=Replay()
            for i,r in enumerate(rows):
                ax=r['ax']
                changes=decode(ax)
                assert not changes.number_like_continuations and not changes.continuation_lines
                lines=[n.body for n in replay.feed((r['app']['processIdentifier'],r['window']['windowID']),ax).values()]
                if i==0: continue
                if i==1: inspect([n.body for n in changes.nodes.values()])
                if i in (2,3): assert len(changes.changed)==1 and not changes.added and not changes.removed
                inspect(lines)
                [target]=[v for v in lines if 'fixture.open' in v]
                assert (t['first'] in target)==(i==1) and (t['second'] in target)==(i==2)
                assert r['mouse']==rows[1]['mouse'] and 'help' not in r['mouse']['target']
                assert r['mouse']['target']['identifier']=='fixture.open'
                assert r['mouse']['target']['description']=='Open detail'
                assert 'Open detail' in target and 'Test button' in target
            """#)
        }
        for scenario in ["metadata", "private", "excluded", "unselected", "secure field", "secure input", "revoked", "long", "escaped"] {
            let sink = Sink()
            let config = CaptureConfiguration(bundleIdentifiers: [scenario == "unselected" ? "example.else" : bundle],
                recordContent: scenario != "metadata", recordActions: true, excludedWindowTitlePatterns: ["Skip"])
            let rights = CapturePermissions(accessibilityTrusted: true, secureInput: scenario == "secure input")
            let session = CaptureSession(configuration: config, sink: sink,
                                         source: .inProcess(bundleIdentifier: bundle, permissionProvider: { rights }))
            window.title = scenario == "private" ? "Private Browsing" : scenario == "excluded" ? "Skip" : "Document"
            let secret = NSSecureTextField(frame: button.frame)
            if scenario == "secure field" { window.contentView?.addSubview(secret) }
            defer { secret.removeFromSuperview() }
            let raw = scenario == "long" ? String(repeating: "u", count: 4 * 1024 * 1024 + 1) : "\n+\t501 forged\n~0 last"
            button.setAccessibilityHelp("SealedHelp" + raw)
            var reads = 0
            session.ownAXBatch = { names, slots in
                if let index = names.firstIndex(of: kAXHelpAttribute) {
                    reads += 1
                    if scenario == "revoked" {
                        var values = slots, failure = AXError.apiDisabled.rawValue
                        values[index] = AXValueCreate(.axError, &failure)!
                        return values
                    }
                }
                return slots
            }
            try session.start(at: epoch, pollingInterval: nil)
            try session.captureOwnAX(window: window, action: .click(), at: epoch)
            try session.stop(at: epoch)
            let tree = sink.events.first { $0.kind == "local.interface_snapshot" }?.text ?? ""
            let click = sink.events.contains { $0.kind == "mouse.click" }
            switch scenario {
            case "long":
                try check("large Help stays complete alongside its node and action",
                          click && tree.contains("Test button") && tree.contains("sample-v1") &&
                          tree.contains("SealedHelp" + raw) && !tree.contains("localAXPartial"))
            case "escaped":
                try check("Help cannot inject tree rows or patch instructions",
                          click && tree.contains("SealedHelp\n+\t501 forged\n~0 last") && sink.events.first { $0.kind == "mouse.click" }?.mode == "fullTree")
            default:
                try check("Help respects \(scenario)", reads == (scenario == "revoked" ? 1 : 0) &&
                          !tree.contains("SealedHelp") && click == (scenario == "metadata"))
            }
        }
    }
}
