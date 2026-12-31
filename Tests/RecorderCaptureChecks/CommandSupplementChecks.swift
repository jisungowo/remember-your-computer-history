import AppKit
import Carbon.HIToolbox
import RecorderCapture
import RecorderStore

/// Inert callback and hidden, synthetic controls only. Match a
/// first command and an unfocused prompt. No event is posted.
/// Spec: capture.md 记哪些窗口, 记录项
/// Mechanism: the second look after a command.
@MainActor
func commandSupplementChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { item in
        let window = item.window
        let field = NSTextField(string: "Fixture 42")
        field.frame = NSRect(x: 4, y: 144, width: 170, height: 24)
        let prompt = NSTextField(labelWithString: "")
        prompt.frame = NSRect(x: 4, y: 174, width: 370, height: 24)
        window.contentView?.addSubview(field)
        window.contentView?.addSubview(prompt)
        let before = "现在操作    按 ⌘⇧K 一次"
        let receipt = "已取得本步回执，等候复核…"
        let allowed = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
        var rights = allowed
        @MainActor func drain(_ delay: Double) {
            RunLoop.main.run(until: Date().addingTimeInterval(delay))
        }
        for scenario in ["receipt", "unchanged", "pause", "stop", "focus", "private", "excluded",
                         "secure", "permission", "metadata", "next command", "late secure"] {
            app.fixtureFocus = field.cell
            window.title = "Synthetic Window"
            rights = allowed
            prompt.stringValue = before
            var changedAt = Date.distantFuture
            let rows = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: scenario != "metadata",
                    recordActions: true, excludedWindowTitlePatterns: ["Excluded"], recordKeyboard: true)
                let session = CaptureSession(configuration: config, sink: store,
                    source: .inProcess(bundleIdentifier: bundle, permissionProvider: { rights }))
                try session.start(pollingInterval: nil)
                try session.captureOwnAX(window: window)
                try session.watchOwnAXChanges(window: window)
                let callback = try session.ownKeyboard()
                callback(.keyDown, try commandValue(kVK_ANSI_K, [.maskCommand, .maskShift]))
                let deadline = Date().addingTimeInterval(1)
                while session.status.eventCount < 3, Date() < deadline { drain(0.01) }
                try check("\(scenario) command committed before status change", session.status.eventCount == 3)
                changedAt = Date()
                if scenario != "unchanged" { prompt.stringValue = receipt }
                switch scenario {
                case "pause": session.pause(); session.resume()
                case "stop": try session.stop()
                case "focus": app.fixtureFocus = item.button.cell
                case "private": window.title = "Private Browsing"
                case "excluded": window.title = "Excluded"
                case "secure": rights = CapturePermissions(accessibilityTrusted: true, secureInput: true, inputMonitoring: true)
                case "permission": rights = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: false)
                case "next command": callback(.keyDown, try commandValue(kVK_Tab))
                case "late secure":
                    session.ownAXBatch = { names, slots in
                        if names.contains(kAXHelpAttribute) {
                            rights = CapturePermissions(accessibilityTrusted: true, secureInput: true, inputMonitoring: true)
                        }
                        return slots
                    }
                default: break
                }
                drain(scenario == "receipt" ? 0.60 : 0.33)
                if scenario == "late secure" { try check("review actually reached content", rights.secureInput == true) }
                // The receipt disappears without any further command.
                prompt.stringValue = "Preparing next step"
                if scenario == "receipt" { drain(0.20) }
                try session.stop()
                return Date()
            }.flatMap(\.events)
            let snapshots = rows.filter { $0["kind"] as? String == "local.interface_snapshot" }
            let commands = rows.filter { $0["kind"] as? String == "keyboard.shortcut" }
            let frames = rows.compactMap { ($0["ax"] as? [String: String])?["text"] }
            let hits = frames.filter { $0.contains(receipt) }.count
            print("PROMPT scenario=\(scenario) commands=\(commands.count) snapshots=\(snapshots.count) hits=\(hits)")
            if scenario == "receipt" {
                let target = ((commands.first?["keyboard"] as? [String: Any])?["target"] as? [String: Any])?["value"] as? String
                let original = (commands.first?["ax"] as? [String: String])?["text"]
                try check("one real command keeps early prompt and editor", commands.count == 1 &&
                          original?.contains(before) == true && original?.contains(receipt) == false && target == "Fixture 42")
                let last = snapshots.last?["ax"] as? [String: String]
                let observed = ISO8601DateFormatter().date(from: snapshots.last?["timestamp"] as? String ?? "")
                try check("later prompt survives once as a standalone observation without editing the action",
                          snapshots.count == 2 && hits == 1 && last?["mode"] != nil &&
                          last?["text"]?.contains(receipt) == true && last?["text"]?.contains(before) == false &&
                          (observed?.timeIntervalSince1970 ?? 0) >= floor(changedAt.timeIntervalSince1970))
                try checkReplay("command and supplement replay separately", data: rows, script: #"""
                import sys,json
                sys.path.insert(0,sys.argv[1])
                from ax_decode import Replay
                rows=json.load(sys.stdin)
                for skip in (True,False):
                    replay=Replay()
                    for row in rows:
                        if 'ax' in row and not (skip and row['kind'].startswith('local.')):
                            tree=replay.feed((1,),row['ax'])
                    text='\n'.join(n.body for n in tree.values())
                    assert ('已取得本步回执' in text)==(not skip) and ('现在操作' in text)==skip
                """#)
            } else {
                try check("\(scenario) no stale or redundant supplement", snapshots.count == 1 &&
                          !(snapshots.first?["ax"] as? [String: String] ?? [:]).values.contains { $0.contains(receipt) })
            }
        }
    }
}
