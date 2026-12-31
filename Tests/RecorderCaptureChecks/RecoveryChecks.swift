import AppKit
import RecorderCapture
import RecorderStore

private typealias Record = [String: Any]

/// A genuine AXValueChanged races the focus transition inside the getter.
/// The label, URL, second editor and timestamps come from independent,
/// subsequent samples. No user events or activation are required.
/// Spec: capture.md 记录项, 不记什么, 排除
@MainActor
func recoveryChecks(_ app: FixtureApplication, group: String) throws {
    try withHiddenWindow(app) { item in
        let window = item.window
        item.text.isContinuousSpellCheckingEnabled = false
        item.text.isGrammarCheckingEnabled = false
        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: 5, y: 155, width: 270, height: 26)
        let other = NSTextView(frame: NSRect(x: 140, y: 92, width: 215, height: 43))
        window.contentView?.addSubview(label)
        window.contentView?.addSubview(other)
        if group == "--recovery-return" || group == "--recovery-twins" {
            return try editorRecoveryChecks(app, item, label, other, returning: group == "--recovery-return")
        }
        let base = "https://orchard.invalid/"
        let cases: [String]
        switch group {
        case "--recovery-panel":
            cases = ["firstUnrelated","firstReturn","secondReturn","firstClean","secondClean",
                     "stable","laterLabel","laterEditor","laterNewValue","twoLabels","helpOnly"]
        case "--recovery-path":
            cases = ["immediate","next","masked","revert","sameValue","twoChanges","excluded"]
        default:
            cases = ["pause","stop","private","secure","site","revoked","latePause","lateStop","lateSecure",
                     "actions","labelThenClick","reordered"]
        }
        var failures = [String](), trials = [[String: Any]]()
        for mode in cases {
            let lateCut = ["latePause", "lateStop", "lateSecure"].contains(mode)
            let initial = group == "--recovery-path" ? "Anchor" : "Seated"
            let retained = ["firstUnrelated","stable","laterLabel","laterEditor","twoLabels",
                            "laterNewValue","labelThenClick","reordered","helpOnly"].contains(mode)
            let changed = ["firstClean","secondClean"].contains(mode)
            let policy = try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["denied.invalid"])
            let options = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true,
                recordActions: ["actions","labelThenClick"].contains(mode),
                excludedWindowTitlePatterns: ["Excluded"], websitePolicy: policy)
            let grant = CapturePermissions(accessibilityTrusted: true, secureInput: false)
            var permissions = grant, cut = false, notices = 0, seen = 0, late = false, pausedReads = 0
            var counts = [Int](), rejectedReply = 0
            window.title = "Reader"
            window.setAccessibilityURL(URL(string: base + "A"))
            label.stringValue = "InitialPanel"
            other.string = "DifferentEditor"
            item.text.setAccessibilityHelp(nil)
            item.text.string = initial
            item.text.setSelectedRange(NSRange(location: 0, length: 0))
            app.fixtureWindow = window
            app.fixtureFocus = item.text
            let segments = try storedEvents { store in
                let session = CaptureSession(configuration: options, sink: store,
                    source: .inProcess(bundleIdentifier: bundle, permissionProvider: { permissions }))
                defer { session.ownAXBatch = nil; item.text.onRead = nil }
                try session.start(at: epoch.addingTimeInterval(598), pollingInterval: nil)
                try session.captureOwnAX(window: window, at: epoch.addingTimeInterval(599))
                try session.watchOwnAXChanges(window: window, valueNoticed: { notices += 1 })
                item.text.onRead = {
                    item.text.onRead = nil
                    app.fixtureFocus = item.button
                    item.text.string = "TurnoverToken"
                    cut = true
                }
                session.ownAXBatch = { _, values in
                    if values.contains(where: { $0 as? String == "TurnoverToken" }) { rejectedReply += 1 }
                    return values
                }
                item.text.insertText("RequestPending", replacementRange: NSRange(location: 0, length: initial.utf16.count))
                RunLoop.main.run(until: Date().addingTimeInterval(0.22))
                guard cut, notices > 0, app.fixtureFocus === item.button else { throw Failed(label: "focus cut \(mode)") }
                if !retained { item.text.string = changed ? "NowVisible" : initial }
                if mode == "reordered" {
                    label.removeFromSuperview()
                    window.contentView?.addSubview(label, positioned: .below, relativeTo: item.text)
                }
                session.ownAXBatch = { keys, values in
                    if values.contains(where: { $0 as? String == "FirstAllowedPanel" }) { seen += 1 }
                    if lateCut, !late, keys.contains(kAXHelpAttribute) {
                        late = true
                        switch mode {
                        case "latePause": session.pause()
                        case "lateStop": try? session.stop(at: epoch.addingTimeInterval(600))
                        default: permissions = .init(accessibilityTrusted: true, secureInput: true)
                        }
                    }
                    return values
                }
                let denied = ["pause","stop","private","secure","site","revoked","excluded"].contains(mode)
                if denied {
                    label.stringValue = "BlockedPart"
                    switch mode {
                    case "pause": session.pause()
                    case "stop": try session.stop(at: epoch.addingTimeInterval(600))
                    case "private": window.title = "Private Browsing"
                    case "secure": permissions = .init(accessibilityTrusted: true, secureInput: true)
                    case "site": window.setAccessibilityURL(URL(string: "https://denied.invalid/B"))
                    case "revoked": permissions = .init(accessibilityTrusted: false, secureInput: false)
                    default: window.title = "Excluded"
                    }
                }
                if mode == "pause" || mode == "stop" {
                    session.ownAXBatch = { _, data in pausedReads += 1; return data }
                }
                for i in 0..<3 {
                    if i == 0 {
                        if mode == "helpOnly" { item.text.setAccessibilityHelp("FreshIndependentHint") }
                        if ["immediate","revert","twoChanges"].contains(mode) {
                            window.setAccessibilityURL(URL(string: base + "B?token=MaskedQuery"))
                        }
                        if mode == "masked" { window.setAccessibilityURL(URL(string: base + "A?token=MaskedQuery")) }
                        if mode.hasPrefix("first") || lateCut ||
                            ["sameValue","twoChanges","twoLabels","actions","labelThenClick","reordered"].contains(mode) {
                            label.stringValue = "FirstAllowedPanel"
                        }
                    } else if i == 1 {
                        if mode.hasPrefix("second") || mode == "laterLabel" { label.stringValue = "FirstAllowedPanel" }
                        if mode == "laterEditor" { other.string = "SecondEditorChanged" }
                        if mode == "laterNewValue" { item.text.string = "NowVisible" }
                        if mode == "next" { window.setAccessibilityURL(URL(string: base + "B")) }
                        if mode == "revert" { window.setAccessibilityURL(URL(string: base + "A")) }
                        if mode == "twoChanges" || mode == "excluded" {
                            window.setAccessibilityURL(URL(string: base + "D"))
                        }
                        if mode == "twoChanges" || mode == "twoLabels" || (denied && mode != "stop") {
                            if mode == "pause" { session.ownAXBatch = nil; session.resume() }
                            if mode == "site" { window.setAccessibilityURL(URL(string: base + "A")) }
                            window.title = "Reader"
                            permissions = grant
                            label.stringValue = "FinalPanel"
                        }
                    }
                    if i > 0 { RunLoop.main.run(until: Date().addingTimeInterval(0.83)) }
                    let time = epoch.addingTimeInterval(Double(600+i))
                    try session.captureOwnAX(window: window, at: time)
                    counts.append(session.status.eventCount)
                    if mode == "labelThenClick" && i == 0 {
                        try session.captureOwnAX(window: window, action: .click(), at: time)
                    }
                }
                try session.stop(at: epoch.addingTimeInterval(605))
                return epoch.addingTimeInterval(605)
            }
            let rows = segments.flatMap(\.events)
            let raw = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
            // Back from there, the window has a row of its own again.
            let away = ["private","excluded","site"].contains(mode)
            let screens = rows.filter { $0["kind"] as? String == "local.interface_snapshot" || away && $0["kind"] as? String == "window.changed" }
            let bodies = screens.compactMap { ($0["ax"] as? [String:String])?["text"] }
            let paths = screens.compactMap { ($0["window"] as? [String:Any])?["url"] as? String }
            let expected = ["immediate":"AB","next":"AB","masked":"AA","revert":"ABA","sameValue":"AA",
                            "twoChanges":"ABD","excluded":"AD"][mode]
            let first = bodies.filter { $0.contains("FirstAllowedPanel") }.count
            let forbidden = ["TurnoverToken","RequestPending","BlockedPart","MaskedQuery","denied.invalid"].contains { raw.contains($0) }
            var ok = !forbidden && pausedReads == 0 && !raw.contains("local.editor") && raw.contains("window.changed") == away &&
                rows.filter { $0["kind"] as? String == "local.front_ended" }.count == (away ? 1 : 0) &&
                bodies.count == screens.count && screens.allSatisfy { $0["ax"] != nil }
            if let expected {
                let bare = paths.map { String($0.prefix { $0 != "?" }) }
                ok = ok && bare == expected.map { base + String($0) } &&
                    paths.allSatisfy { !$0.contains("?") || $0.hasSuffix("?token=[REDACTED_SECRET]") }
            } else if ["stable","stop","latePause","lateStop","lateSecure"].contains(mode) {
                ok = ok && bodies.count == 1
            } else if mode == "helpOnly" {
                ok = ok && bodies.count == 2 && bodies.last?.contains("FreshIndependentHint") == true
            } else if mode == "laterEditor" {
                ok = ok && bodies.count == 2 && bodies.last?.contains("SecondEditorChanged") == true
            } else if mode == "laterNewValue" {
                ok = ok && bodies.count == 2 && bodies.last?.contains("NowVisible") == true
            } else if group == "--recovery-scope" && !["actions","labelThenClick","reordered"].contains(mode) {
                ok = ok && bodies.count == 2 && bodies.last?.contains("FinalPanel") == true
            } else {
                ok = ok && first == 1
            }
            if lateCut { ok = ok && late }
            if mode == "labelThenClick" { ok = ok && rows.filter { $0["kind"] as? String == "mouse.click" }.count == 1 }
            if mode.hasPrefix("first") || ["immediate","sameValue","twoChanges"].contains(mode) {
                ok = ok && counts.first == 3
            }
            if mode == "twoChanges" || mode == "twoLabels" {
                ok = ok && first == 1 && bodies.last?.contains("FinalPanel") == true
            }
            if changed { ok = ok && bodies.contains { $0.contains("NowVisible") } }
            print("RECOVERY \(mode) invalidReply=\(rejectedReply) reads=\(seen) counts=\(counts) frames=\(screens.count) paths=\(paths.compactMap { $0.prefix { $0 != "?" }.last }) old=\(forbidden) ok=\(ok)")
            if !ok { failures.append(mode) }
            trials.append(["mode":mode,"segments":segments.map(\.events)])
        }
        try checkReplay("independent recovery replay by segment", data: trials, script: #"""
        import sys,json
        sys.path.insert(0,sys.argv[1])
        from ax_decode import Replay
        for trial in json.load(sys.stdin):
            # Notices carry the real time, which is later than the rest.
            first, *rest = trial['segments']
            second = [e for rows in rest for e in rows]
            for rows in (first,second):
                replay=Replay()
                for e in rows:
                    if 'ax' not in e:continue
                    state=replay.feed((1,),e['ax'])
                    if e['ax']['mode']=='fullTree':
                        assert state==Replay().feed((1,),e['ax'])
                    if rows is first:assert any('InitialPanel' in n.body for n in state.values())
                    else:assert e['timestamp']>='2026-01-01T00:10:00Z'
        """#)
        try check("recovery coverage, failures \(failures)", failures.isEmpty)
    }
}

/// Equal text on a different AX control never inherits an interruption.
/// Spec: capture.md 记录项
@MainActor
private func editorRecoveryChecks(_ app: FixtureApplication, _ item: Fixture, _ label: NSTextField,
                                  _ sibling: NSTextView, returning: Bool) throws {
    let window = item.window, common = "SharedPanelToken"
    item.text.setAccessibilityLabel("InterruptedControl")
    sibling.setAccessibilityLabel("IndependentControl")
    sibling.isContinuousSpellCheckingEnabled = false
    let modes = returning ? ["reappear","fresh","newControl","sameFocus","noClick","vetoedY"] :
        ["label","sibling","both","preexisting","returned","reorder","hiddenTitle"]
    var cases = [[String: Any]]()
    for mode in modes {
        window.title = "Twin"
        app.fixtureFocus = item.text
        item.text.string = "OrangeInitial"
        sibling.string = mode == "preexisting" ? common : "GreenInitial"
        label.stringValue = "InitialHeading"
        item.text.setSelectedRange(NSRange(location: 0, length: 0))
        var notices = 0, cut = false
        let segments = try storedEvents { writer in
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                              excludedWindowTitlePatterns: ["Excluded"])
            let session = CaptureSession(configuration: config, sink: writer,
                source: .inProcess(bundleIdentifier: bundle, permissionProvider: {
                    CapturePermissions(accessibilityTrusted: true, secureInput: false)
                }))
            try session.start(at: epoch.addingTimeInterval(597), pollingInterval: nil)
            try session.captureOwnAX(window: window, at: epoch.addingTimeInterval(598))
            try session.watchOwnAXChanges(window: window, valueNoticed: { notices += 1 })
            item.text.onRead = {
                item.text.onRead = nil
                app.fixtureFocus = item.button
                item.text.string = common
                cut = true
            }
            item.text.insertText("ProvisionalOnly", replacementRange: NSRange(location: 0, length: item.text.string.utf16.count))
            RunLoop.main.run(until: Date().addingTimeInterval(0.22))
            guard cut && notices > 0 else { throw Failed(label: "missing control change") }
            @MainActor func sample(_ second: Int, click: Bool = false) throws {
                if second > 0 { RunLoop.main.run(until: Date().addingTimeInterval(0.83)) }
                try session.captureOwnAX(window: window, action: click ? .click() : nil,
                                         at: epoch.addingTimeInterval(600 + Double(second)))
            }
            if returning {
                let chosen = mode == "newControl" ? sibling : item.text
                try sample(0)
                if mode != "sameFocus" {
                    chosen.string = "SeparateConfirmedDraft"
                    if mode == "vetoedY" { window.title = "Excluded" }
                    try sample(1)
                    window.title = "Twin"
                }
                app.fixtureFocus = chosen
                if mode == "vetoedY" { chosen.string = common }
                try sample(2, click: mode != "noClick")
                chosen.string = mode == "fresh" ? "OtherNewDraft" : common
                chosen.setSelectedRange(NSRange(location: 0, length: 0))
                label.stringValue = "VisibleAfterFocus"
                try sample(3)
                try sample(4, click: true)
            } else {
                if mode == "returned" { item.text.string = "OrangeInitial" }
                if mode == "reorder" {
                    sibling.removeFromSuperview()
                    window.contentView?.addSubview(sibling, positioned: .below, relativeTo: item.text)
                }
                if !["label","preexisting"].contains(mode) { sibling.string = common }
                label.stringValue = ["label","both"].contains(mode) ? common : "IndependentHeading"
                if mode == "hiddenTitle" { window.title = "Excluded" }
                try sample(0)
                try sample(1)
            }
            try session.stop(at: epoch.addingTimeInterval(605))
            return epoch.addingTimeInterval(605)
        }
        let rows = segments.flatMap(\.events)
        let targets = rows.filter { $0["kind"] as? String == "mouse.click" }.map {
            (($0["mouse"] as? Record)?["target"] as? Record)?["value"] as? String ?? "withheld"
        }
        let body = rows.compactMap { ($0["ax"] as? Record)?["text"] as? String }.last { $0.contains("VisibleAfterFocus") }
        print("EDITOR \(mode) targets=\(targets) lastVisible=\(body?.contains(common) == true) rows=\(rows.count)")
        cases.append(["mode":mode, "segments":segments.map(\.events)])
    }
    try checkReplay("independent control identity, focus return and click targets", data: cases, script: #"""
    import sys,json
    sys.path.insert(0,sys.argv[1])
    from ax_decode import Replay
    common='SharedPanelToken'
    failed=[]
    for case in json.load(sys.stdin):
        name=case['mode']
        try:
            assert 'ProvisionalOnly' not in json.dumps(case)
            rows=case['segments'][1]
            snapshots=[r for r in rows if r['kind']=='local.interface_snapshot']
            if name=='hiddenTitle':
                assert not snapshots
                continue
            replay=Replay()
            states=[]
            for row in rows:
                if 'ax' not in row:continue
                nodes=replay.feed((1,),row['ax'])
                if row['ax']['mode']=='fullTree':assert nodes==Replay().feed((1,),row['ax'])
                text=[x.body for x in nodes.values()]
                old,=[s for s in text if 'InterruptedControl' in s]
                other,=[s for s in text if 'IndependentControl' in s]
                states.append((old,other))
            assert snapshots and states
            clicks=[r['mouse']['target'] for r in rows if r['kind']=='mouse.click']
            old,other=states[-1]
            if clicks:
                assert 'VisibleAfterFocus' in snapshots[-1]['ax']['text']
                if name in ('sameFocus','vetoedY'):
                    assert all('value' not in t for t in clicks)
                    assert all(common not in a for a,b in states)
                    assert 'SeparateConfirmedDraft' not in json.dumps(rows)
                else:
                    if name!='noClick':assert clicks[0]['value']=='SeparateConfirmedDraft'
                    wanted='OtherNewDraft' if name=='fresh' else common
                    assert clicks[-1].get('value')==wanted
                    assert all(wanted in pair[int(name=='newControl')] for pair in states[-2:])
                    if name=='newControl':assert all(common not in a for a,b in states)
                    else:assert all(common not in a for a,b in states[:-2])
            else:
                assert len(snapshots)==1 and common not in old
                if name=='returned':assert 'OrangeInitial' in old
                else:assert 'editor value withheld' in old
                assert (common in other)==(name!='label')
                assert sum(common in s for s in text)==(2 if name=='both' else 1)
        except AssertionError:failed.append(name)
    print('IDENTITY failures',failed)
    assert not failed
    """#)
}
