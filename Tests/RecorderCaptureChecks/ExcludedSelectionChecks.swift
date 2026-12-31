import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

/// Spec: capture.md 排除
@MainActor
func excludedSelectionChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let w = item.window
        let title = w.title
        var failures = [String]()
        for actions in [false, true] {
            for content in [false, true] {
                w.title = title
                item.text.string = "Public"
                item.text.setSelectedRange(NSRange(location: 0, length: 0))
                let label = "actions=\(actions) content=\(content)"
                var stored = 0
                let rows = try storedEvents(metadata: { data in
                    guard let info = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let value = info["suppressedEventCount"] as? Int else { throw Failed(label: "missing metadata count") }
                    stored += value
                }) { store in
                    let session = CaptureSession(configuration: .init(bundleIdentifiers: [bundle], recordContent: content,
                                                                      recordActions: actions, excludedWindowTitlePatterns: ["^OmitFixture"]),
                                                 sink: store, source: .inProcess(bundleIdentifier: bundle) {
                        CapturePermissions(accessibilityTrusted: true, secureInput: false)
                    })
                    try session.start(pollingInterval: nil)
                    try session.captureOwnAX(window: w)
                    let count = session.status.eventCount
                    var batches = 0
                    try session.watchOwnAXChanges(window: w, sampled: { name in
                        if name == kAXSelectedTextChangedNotification { batches += 1 }
                    })
                    RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                    // Keep focus, identity and ownership unchanged. A blocked
                    // notice must not need a read of the new selection.
                    w.title = "OmitFixture private heading"
                    let prior = item.text.reads
                    item.text.setSelectedRange(NSRange(location: 1, length: 3))
                    let deadline = Date().addingTimeInterval(1)
                    while batches == 0 && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
                    let observed = session.status.suppressedEventCount
                    for _ in 0..<5 { try session.captureOwnAX(window: w) }
                    print("BLOCK \(label) batches=\(batches) suppressed=\(observed) afterPolls=\(session.status.suppressedEventCount) writes=\(session.status.eventCount - count) reads=\(item.text.reads - prior)")
                    try check("\(label) one AX notification batch, no excluded values, and only the end of the window before",
                              batches == 1 && item.text.reads == prior && session.status.eventCount == count + 1)
                    if observed != 1 || session.status.suppressedEventCount != 1 { failures.append(label) }
                    try session.stop()
                    return Date()
                }.flatMap(\.events)
                let bytes = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
                try check("\(label) exactly one suppressedEventCount persisted", stored == 1)
                try check("\(label) no excluded title or selection in the verified segment",
                          !bytes.contains("OmitFixture") && !rows.contains { $0["selection"] != nil } &&
                          rows.filter { $0["kind"] as? String == "local.front_ended" }.count == 1)
            }
        }
        try check("one suppression per blocked selection attempt, none for polling, failures=\(failures)", failures.isEmpty)
    }
}
