import AppKit
import RecorderCapture
import RecorderStore

/// Spec: capture.md 记哪些窗口, 记录项
@MainActor
func startupChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { a in
        let b = Fixture("Second window")
        for variant in ["ordinary", "unchanged", "metadata", "no action", "segment", "clock back"] {
            let first = epoch.addingTimeInterval(100)
            let next = first.addingTimeInterval(variant == "segment" ? 600 : variant == "clock back" ? -600 : 1)
            let finish = max(first, next).addingTimeInterval(9)
            let segments = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: variant != "metadata",
                                                  recordActions: variant != "no action")
                let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
                try session.start(at: first, pollingInterval: nil)
                a.text.string = "UniqueStart"
                a.text.setSelectedRange(NSRange(location: 0, length: 0))
                try session.capture(window: a.window, target: a.text, at: first)
                if variant != "no action" {
                    if variant != "unchanged" { a.text.string = "OnFirstAction" }
                    try session.capture(window: a.window, target: a.button, action: .click(), at: next)
                    a.text.string = "OnNextAction"
                    try session.capture(window: a.window, target: a.button, action: .click(), at: next.addingTimeInterval(1))
                }
                if variant == "ordinary" {
                    try session.capture(window: b.window, at: finish.addingTimeInterval(-5))
                    try session.capture(window: a.window, at: finish.addingTimeInterval(-4))
                    try session.capture(window: a.window, isFrontmost: false, at: finish.addingTimeInterval(-3))
                    try session.capture(window: a.window, at: finish.addingTimeInterval(-2))
                }
                try session.stop(at: finish)
                return finish
            }
            let rows = segments.flatMap(\.events)
            let starts = rows.filter { $0["kind"] as? String == "local.interface_snapshot" }
            let switches = rows.filter { $0["kind"] as? String == "window.changed" }
            let clicks = rows.filter { $0["kind"] as? String == "mouse.click" }
            func ax(_ row: [String: Any]) -> [String: String] { row["ax"] as? [String: String] ?? [:] }
            print("START \(variant) snapshots=\(starts.count) switches=\(switches.count) actions=\(clicks.map { ax($0)["mode"] ?? "nil" }) segments=\(segments.count)")
            try check("\(variant) initial observation is local and kept even without an action",
                      starts.count == 1 && ax(starts[0])["mode"] == "fullTree" &&
                      ax(starts[0])["text"]?.contains("UniqueStart") == (variant != "metadata"))
            try check("\(variant) only observed switches and returns are counted",
                      switches.count == (variant == "ordinary" ? 3 : 0) &&
                      switches.allSatisfy { ax($0)["mode"] == "fullTree" })
            if variant != "no action" {
                try check("\(variant) first click is self-contained, second click replays from it",
                          clicks.count == 2 && ax(clicks[0])["mode"] == "fullTree" &&
                          ax(clicks[0])["text"]?.contains(variant == "unchanged" ? "UniqueStart" : "OnFirstAction") == (variant != "metadata") &&
                          ax(clicks[1])["mode"] == "diffFromPrevious")
            }
            try checkReplay("\(variant) each segment replays independently with or without local events",
                            data: segments.map(\.events), script: #"""
            import json,sys
            sys.path.insert(0,sys.argv[1])
            from ax_decode import Replay
            for rows in json.load(sys.stdin):
                states=[]
                for include in (True,False):
                    reader=Replay()
                    history=[]
                    for row in rows:
                        if 'ax' not in row or (not include and row['kind'].startswith('local.')):continue
                        frame=reader.feed((row['app']['processIdentifier'],row['window']['windowID']),row['ax'])
                        if not row['kind'].startswith('local.'): history.append([(k,v.body) for k,v in frame.items()])
                    states.append(history)
                assert states[0]==states[1]
            """#)
        }
    }
}
