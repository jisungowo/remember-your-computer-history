import AppKit
import RecorderCapture
import RecorderStore

/// A verified, ephemeral archive. Read the actual stored payloads, not
/// the capture status or only the store's structural verification result.
/// Helper
@MainActor
func storedEvents(metadata: ((Data) throws -> Void)? = nil,
                  exportTo: URL? = nil,
                  eventBytes: ((Int) -> Void)? = nil,
                  _ body: (SegmentStore) throws -> Date) throws -> [(name: String, events: [[String: Any]])] {
    var path = Array("/tmp/test-capture-readback.XXXXXX".utf8CString)
    guard mkdtemp(&path) != nil else { throw Failed(label: "private capture readback directory") }
    let root = URL(fileURLWithPath: String(cString: path), isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try SegmentStore(root: root)
    let end = try body(store)
    try store.close(at: end)
    guard try SegmentVerifier.verify(root: root, requireAXBases: true).ok else {
        throw Failed(label: "synthetic store failed strict AX verification")
    }
    if let exportTo { try FileManager.default.copyItem(at: root, to: exportTo) }
    let reader = try SegmentReader(root: root)
    return try reader.segmentNames().map { name in
        var bytes = Data()
        let snapshot = try reader.snapshot(named: name)
        try metadata?(snapshot.metadata)
        try snapshot.readEvents { bytes.append($0) }
        eventBytes?(bytes.count)
        let records = try bytes.split(separator: 10).map { line -> [String: Any] in
            guard let object = try JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else {
                throw Failed(label: "malformed synthetic event")
            }
            return object
        }
        return (name, records)
    }
}

/// Mechanism: a tree that starts anew in every file.
@MainActor
func segmentEdgeChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        item.text.string = "Fixed fixture"
        for (label, boundary, own) in [("new year", epoch, false), ("ten minutes", epoch.addingTimeInterval(600), true),
                                       ("reference epoch", Date(timeIntervalSinceReferenceDate: 0), true),
                                       ("Unix epoch", Date(timeIntervalSince1970: 0), false)] {
            let before = Date(timeIntervalSinceReferenceDate: boundary.timeIntervalSinceReferenceDate.nextDown)
            let start = boundary.addingTimeInterval(-5), end = boundary.addingTimeInterval(2)
            let left = try SegmentStore.segmentTime(for: before), right = try SegmentStore.segmentTime(for: boundary)
            let segments = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
                let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
                try session.start(at: start, pollingInterval: nil)
                item.text.setSelectedRange(NSRange(location: 0, length: 0))
                for time in [start, before, boundary, boundary.addingTimeInterval(1)] {
                    if own {
                        if time == boundary {
                            item.text.setSelectedRange(NSRange(location: 0, length: 5))
                            try session.captureOwnAX(window: item.window, at: time)
                        }
                        try session.captureOwnAX(window: item.window, action: .click(), at: time)
                    } else {
                        try session.capture(window: item.window, target: item.text, action: .click(), at: time)
                    }
                }
                try session.stop(at: end)
                return end
            }
            guard segments.count == 2 else { throw Failed(label: "expected two adjacent segments") }
            let frames = segments.map { $0.events.compactMap { $0["ax"] as? [String: String] } }
            try check("\(label) nextDown belongs to the preceding bucket without a premature new tree",
                      left.second == right.start - 1 && right.start - left.start == 600 &&
                      frames[0].compactMap { $0["mode"] } == ["fullTree", "fullTree", "diffFromPrevious"] &&
                      frames[0].last?["text"] == "no_change")
            try check("\(label) first AX in the new segment stands alone, then no_change",
                      segments[1].events.first?["kind"] as? String == (own ? "selection.changed" : "mouse.click") &&
                      frames[1].compactMap { $0["mode"] } == ["fullTree", "diffFromPrevious"] &&
                      frames[1].first?["text"]?.contains("Fixed fixture") == true && frames[1].last?["text"] == "no_change")
        }
    }
}
