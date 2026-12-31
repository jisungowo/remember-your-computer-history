import AppKit
import Carbon.HIToolbox
import RecorderCapture
import RecorderStore

private typealias Record = [String: Any]

/// All stimuli are host-owned accessibility changes. Read the actual
/// verified segments, including the first independent frame after a gap.
/// Spec: capture.md 记哪些窗口
@MainActor
func screenChecks(_ app: FixtureApplication, group: String) throws {
    try withHiddenWindow(app) { item in
        let window = item.window
        let label = NSTextField(labelWithString: "")
        label.frame = NSRect(x: 10, y: 142, width: 310, height: 28)
        window.contentView?.addSubview(label)
        app.fixtureFocus = item.button.cell
        let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false)
        let native = "https://field.invalid/"
        let cases: [String]
        switch group {
        case "--resume-screen":
            cases = ["pauseOnly", "justBefore", "justAfter", "seeded", "unchanged", "blocked", "secure", "off"]
        case "--address-screen":
            cases = ["path", "on", "proof", "return", "content", "masked", "area", "reject",
                     "nativeReject", "resumePath", "resumeMasked"]
        default:
            cases = ["excluded", "private", "denied", "secureField", "site", "unselected",
                     "same", "repeated", "latePause", "lateStop", "lateSecure", "lateSite", "actionBase"]
        }
        var failed = [String](), replay = [[String: Any]]()
        func drain() { RunLoop.main.run(until: Date().addingTimeInterval(0.82)) }
        for mode in cases {
            let address = group == "--address-screen"
            let content = mode != "off"
            let actions = (address && mode != "path") || mode == "actionBase"
            var rights = granted
            let web = ["area", "reject", "site"].contains(mode) ? Page(window) : nil
            defer { web?.host.removeFromSuperview() }
            window.title = "Synthetic"
            window.setAccessibilityURL(URL(string: native + "A"))
            label.stringValue = "Original_ST"
            let secure = NSSecureTextField(frame: label.frame)
            let policy = try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["denied.invalid"])
            let config = CaptureConfiguration(bundleIdentifiers: mode == "unselected" ? [] : [bundle],
                recordContent: content, recordActions: actions, excludedWindowTitlePatterns: ["Excluded"],
                websiteHostsByBundle: ["reject","site"].contains(mode) ? [bundle: ["books.invalid","field.invalid"]] : [:],
                websitePolicy: ["nativeReject","lateSite"].contains(mode) ? policy : nil)
            var pausedReads = 0, restricted = 0, fullReads = 0, armed = false, fired = false
            var paused = false, duringVeto = false, stopped = false
            let output = try storedEvents { store in
                let session = CaptureSession(configuration: config, sink: store,
                    source: .inProcess(bundleIdentifier: bundle, permissionProvider: { rights }))
                @MainActor func sample(_ second: Int, action: CaptureAction? = nil) throws {
                    try session.captureOwnAX(window: window, action: action, at: epoch.addingTimeInterval(Double(second)))
                }
                session.ownAXBatch = { keys, values in
                    if paused { pausedReads += 1 }
                    if duringVeto && values.contains(where: { ($0 as? String) == "Restricted" }) { restricted += 1 }
                    if keys.contains(kAXHelpAttribute), values.first as? String == kAXWindowRole { fullReads += 1 }
                    if armed && !fired && keys == [kAXTitleAttribute] && fullReads >= 2 {
                        fired = true
                        switch mode {
                        case "latePause": session.pause()
                        case "lateStop": try? session.stop(at: epoch.addingTimeInterval(600)); stopped = true
                        case "lateSecure": rights = .init(accessibilityTrusted: true, secureInput: true)
                        case "lateSite": window.setAccessibilityURL(URL(string: "https://denied.invalid/private"))
                        default: break
                        }
                    }
                    return values
                }
                defer { session.ownAXBatch = nil }
                try session.start(at: epoch, pollingInterval: nil)
                try sample(0)
                if address {
                    let proof = mode == "proof" || mode == "masked"
                    if proof { try sample(1, action: .click()) }
                    let resume = mode.hasPrefix("resume")
                    if resume { session.pause(); session.resume() }
                    if let web {
                        web.area.setAccessibilityURL(URL(string: mode == "reject" ? "https://denied.invalid/B" : "https://books.invalid/B"))
                    } else if mode == "nativeReject" {
                        window.setAccessibilityURL(URL(string: "https://denied.invalid/B"))
                    } else {
                        let suffix = mode == "masked" || mode == "resumeMasked" ? "A?token=HiddenQuery" : "B?page=2&token=HiddenQuery"
                        window.setAccessibilityURL(URL(string: native + suffix))
                    }
                    if mode == "content" { label.stringValue = "Visible_Mid" }
                    if mode == "reject" || mode == "nativeReject" { label.stringValue = "Restricted"; duringVeto = true }
                    for i in 600...601 { if !resume || i == 601 { drain() }; try sample(i) }
                    if proof { try sample(602, action: .click()) }
                    if mode == "return" {
                        window.setAccessibilityURL(URL(string: native + "A"))
                        drain()
                        try sample(603)
                    }
                } else {
                    if mode == "actionBase" { try sample(1, action: .click()) }
                    if !["excluded","private","denied","secureField","site"].contains(mode) {
                        session.pause()
                        paused = true
                        label.stringValue = "StrictlyWhilePaused"
                        try sample(598)
                        if mode == "repeated" { session.resume(); session.pause(); try sample(598) }
                        label.stringValue = mode == "justBefore" ? "Visible_Mid" : "Original_ST"
                    }
                    let veto = ["blocked","secure","excluded","private","denied","secureField","site"].contains(mode)
                    if veto {
                        label.stringValue = "Restricted"
                        duringVeto = true
                        switch mode {
                        case "blocked", "excluded": window.title = "Excluded"
                        case "private": window.title = "Private Browsing"
                        case "denied": rights = .init(accessibilityTrusted: false, secureInput: false)
                        case "secure": rights = .init(accessibilityTrusted: true, secureInput: true)
                        case "secureField": window.contentView?.addSubview(secure)
                        case "site": web?.area.setAccessibilityURL(URL(string: "https://denied.invalid/B"))
                        default: break
                        }
                    }
                    if paused { paused = false; session.resume() }
                    if mode == "seeded" { try sample(599); drain() }
                    if !veto && !["unchanged","pauseOnly","same"].contains(mode) { label.stringValue = "Visible_Mid" }
                    if mode.hasPrefix("late") { armed = true }
                    if veto { drain() }
                    try sample(600)
                    if !mode.hasPrefix("late") {
                        drain()
                        try sample(601)
                    }
                    if mode == "actionBase" {
                        for i in 602...604 {
                            if i == 603 { label.stringValue = "Last_Version" }
                            try sample(i, action: .click())
                        }
                    } else if veto || ["justAfter","justBefore","pauseOnly","seeded","off"].contains(mode) {
                        duringVeto = false
                        label.stringValue = "Last_Version"
                        secure.removeFromSuperview()
                        web?.area.setAccessibilityURL(URL(string: "https://books.invalid/Public"))
                        window.title = "Synthetic"
                        rights = granted
                        for i in 602...603 { drain(); try sample(i) }
                    }
                }
                if !stopped { try session.stop(at: epoch.addingTimeInterval(605)) }
                return epoch.addingTimeInterval(605)
            }
            let rows = output.flatMap(\.events)
            let data = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
            // Back from there, the window has a row of its own again.
            let away = ["blocked","excluded","private"].contains(mode)
            let snapshots = rows.filter { $0["kind"] as? String == "local.interface_snapshot" || away && $0["kind"] as? String == "window.changed" }
            let clicks = rows.filter { $0["kind"] as? String == "mouse.click" }
            let urls = snapshots.compactMap { ($0["window"] as? Record)?["url"] as? String }
            let bodies = snapshots.compactMap { ($0["ax"] as? Record)?["text"] as? String }
            let middle = bodies.filter { $0.contains("Visible_Mid") }.count
            let last = bodies.filter { $0.contains("Last_Version") }.count
            var ok = pausedReads == 0 && restricted == 0 && !data.contains("StrictlyWhilePaused") &&
                !data.contains("Restricted") && !data.contains("denied.invalid") && !data.contains("HiddenQuery") &&
                data.contains("window.changed") == away && data.contains("local.front_ended") == (away || ["lateSite", "nativeReject"].contains(mode)) && snapshots.allSatisfy {
                    $0["ax"] != nil && $0["keyboard"] == nil && $0["mouse"] == nil
                }
            if address {
                var wanted = [web?.routes.first ?? (native + "A")]
                // The whole address counts, with only the credential masked.
                if mode == "masked" || mode == "resumeMasked" {
                    wanted.append(native + "A?token=[REDACTED_SECRET]")
                } else if !["nativeReject","reject"].contains(mode) {
                    wanted.append(web == nil ? native + "B?page=2&token=[REDACTED_SECRET]" : "https://books.invalid/B")
                }
                if mode == "return" { wanted.append(native + "A") }
                let clickURLs = clicks.compactMap { ($0["window"] as? Record)?["url"] as? String }
                ok = ok && urls == wanted && urls.count == snapshots.count
                if mode == "proof" || mode == "masked" { ok = ok && clickURLs == [native+"A", wanted.last!] }
                if mode == "content" { ok = ok && middle == 1 }
                print("ADDRESS \(mode) reads=\(fullReads) urls=\(urls) clickURLs=\(clickURLs) ok=\(ok)")
            } else {
                let wantMid = ["justBefore","justAfter","seeded","repeated","actionBase"].contains(mode)
                let wantLast = ["justBefore","justAfter","seeded","pauseOnly","blocked","secure","excluded",
                                "private","denied","secureField","site"].contains(mode)
                let count = (mode == "unselected" ? 0 : 1) + (wantMid ? 1 : 0) + (wantLast ? 1 : 0)
                ok = ok && snapshots.count == count && middle == (wantMid ? 1 : 0) && last == (wantLast ? 1 : 0)
                if mode.hasPrefix("late") { ok = ok && fired }
                if mode == "actionBase" {
                    let ax = clicks.compactMap { $0["ax"] as? [String:String] }
                    ok = ok && ax.map { $0["mode"] } == ["fullTree","fullTree","diffFromPrevious","diffFromPrevious"] &&
                        ax.last?["text"] == "no_change"
                }
                print("RESUME \(mode) pausedReads=\(pausedReads) restricted=\(restricted) mid=\(middle) last=\(last) frames=\(snapshots.count) ok=\(ok)")
            }
            if !ok { failed.append(mode) }
            replay.append(["mode":mode,"segments":output.map(\.events)])
        }
        try checkReplay("independent replay with and without local screens", data: replay, script: #"""
        import sys,json
        sys.path.insert(0,sys.argv[1])
        from ax_decode import Replay
        for case in json.load(sys.stdin):
            for segment in case['segments']:
                state=None
                for skip in (True,False):
                    replay=Replay()
                    for row in segment:
                        if 'ax' not in row or skip and row['kind'].startswith('local.'):continue
                        ax=row['ax']
                        nodes=replay.feed((1,),ax)
                        # The first frame of a segment stands alone.
                        if row['kind']=='local.interface_snapshot' and ax['mode']=='fullTree':
                            assert Replay().feed((1,),ax)==nodes
                        text='\n'.join(n.body for n in nodes.values())
                        assert 'StrictlyWhilePaused' not in text and 'Restricted' not in text
                        if case['mode']=='actionBase' and row['kind']=='mouse.click':
                            if skip:state=nodes
                            if ax['text']=='no_change':assert 'Last_Version' in text and state==nodes
        """#)
        try check("eligible same-window screens, failures \(failed)", failed.isEmpty)
        if group == "--resume-scope" { try resumedEditorChecks(app, item) }
    }
}

/// The former editor and keyboard callbacks must stay retired even
/// when the first fresh observation has different visible content.
/// Spec: product.md 承诺和目标
/// Spec: capture.md 记录项
@MainActor
private func resumedEditorChecks(_ app: FixtureApplication, _ item: Fixture) throws {
    try checkNoPosting()
    let window = item.window, text = item.text
    app.fixtureFocus = text
    window.title = "Editor"
    for keep in [false, true] {
        text.string = "Initial"
        text.setSelectedRange(NSRange(location: 0, length: 0))
        var reads = 0, notices = 0
        let frames = try storedEvents { store in
            let session = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: true,
                recordKeyboard: true), sink: store, source: .inProcess(bundleIdentifier: bundle, permissionProvider: {
                    CapturePermissions(accessibilityTrusted: true, secureInput: CapturePermissions.current().secureInput,
                                       inputMonitoring: true)
                }))
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            try session.watchOwnAXChanges(window: window, valueNoticed: { notices += 1 })
            let old = try session.ownKeyboard()
            text.insertText("PendingOld", replacementRange: NSRange(location: 0, length: text.string.utf16.count))
            RunLoop.main.run(until: Date().addingTimeInterval(0.14))
            try check("live editor notice before pause", notices > 0 && session.status.eventCount == 2)
            old(.keyDown, try commandValue(kVK_Escape))
            session.pause()
            let delivered = notices
            text.string = "PausedOnly"
            old(.keyDown, try commandValue(kVK_Return))
            try session.captureOwnAX(window: window)
            text.string = keep ? "StillVisible" : "PausedOnly"
            RunLoop.main.run(until: Date().addingTimeInterval(1.1))
            try check("pending edit, queued Escape and paused callback produce no events",
                      session.status.eventCount == 2 && delivered == notices)
            session.resume()
            if !keep { text.string = "Restored" }
            session.ownAXBatch = { names, values in
                if names.contains(kAXValueAttribute) &&
                   values.contains(where: { $0 as? String == (keep ? "StillVisible" : "Restored") }) { reads += 1 }
                return values
            }
            try session.captureOwnAX(window: window)
            try check("fresh verified editor screen before the stale callback", reads > 0 && session.status.eventCount == 3)
            try session.watchOwnAXChanges(window: window)
            let count = session.status.eventCount
            old(.keyDown, try commandValue(kVK_Escape))
            RunLoop.main.run(until: Date().addingTimeInterval(1.1))
            try check("retired port and pending edit do not rebind across the fresh observation",
                      session.status.eventCount == count)
            text.insertText("NewEdit", replacementRange: NSRange(location: 0, length: text.string.utf16.count))
            RunLoop.main.run(until: Date().addingTimeInterval(1.3))
            try session.stop()
            return Date()
        }.flatMap(\.events)
        let payload = String(decoding: try JSONSerialization.data(withJSONObject: frames), as: UTF8.self)
        let kinds = frames.compactMap { $0["kind"] as? String }
        try check("only a current screen and a subsequent real edit survive, still visible=\(keep)",
                  kinds == ["session.started", "local.interface_snapshot", "local.interface_snapshot",
                            "local.editor_value_changed", "session.ended"] &&
                  !payload.contains("PendingOld") && !payload.contains("PausedOnly") &&
                  (frames[2]["ax"] as? Record)?["mode"] as? String == "fullTree" &&
                  ((frames[2]["ax"] as? Record)?["text"] as? String)?.contains(keep ? "StillVisible" : "Restored") == true &&
                  (frames[3]["editor"] as? Record)?["value"] as? String == "NewEdit")
    }
}
