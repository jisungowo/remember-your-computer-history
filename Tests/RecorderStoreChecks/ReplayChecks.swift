import Foundation
import RecorderStore

private typealias Body = [String: JSONValue]
private let full = "fullTree", diff = "diffFromPrevious"

/// Helper
private func frame(_ mode: String, _ pid: Int64 = 781231, _ window: Int64 = 812459) -> Body {
    ["app": .object(["processIdentifier": .int(pid), "name": .string(marker)]),
     "window": .object(["windowID": .int(window), "title": .string(marker)]),
     "ax": .object(["mode": .string(mode), "text": .string(mode == diff ? "no_change" : "0 " + marker)])]
}

// Require exact messages, including order. No PID, window number, line, path,
// caller-controlled mode, kind or text may appear even in strict mode.
/// Mechanism: the warnings of the verifier about trees without a base.
private func replay(_ root: URL, _ expected: [String]) throws {
    let report = try SegmentVerifier.verify(root: root)
    let strict = try SegmentVerifier.verify(root: root, requireAXBases: true)
    try expect(report.ok && report.problems.isEmpty)
    try expect(report.warnings.filter { $0.contains(": AX ") } == expected)
    try expect(strict.ok == expected.isEmpty && strict.problems == expected)
    try expect(strict.warnings == report.warnings.filter { !$0.contains(": AX ") })
    let messages = (report.warnings + strict.problems).joined(separator: "\n")
    try expect(!messages.contains(marker) && !messages.contains(root.path))
}

/// Mechanism: the warnings of the verifier about trees without a base.
func replayChecks() {
    let initial = first + ": AX first_not_fullTree="
    let orphan = first + ": AX diff_missing_base="

    check("21 two no_change rows across New Year need a local fullTree, recovery and snapshots stay usable") { root in
        let writer = try SegmentStore(root: root)
        try writer.append(kind: "window.changed", at: at(-1), body: frame(full))
        for n in 0...1 { try writer.append(kind: "mouse.click", at: at(Double(n)), body: frame(diff)) }
        try writer.close(at: at(2))
        let files = try entries(root)
        let reader = try SegmentReader(root: root)
        let before = try reader.snapshot(named: first)
        try replay(root, [initial + "1", orphan + "2"])
        let after = try reader.snapshot(named: first)
        try expect(after.eventCount == 2 && after.metadata == before.metadata && payload(after) == payload(before))
        try expect(entries(root) == files)
        let reopened = try SegmentStore(root: root)
        try expect(!reopened.openingWarnings.contains { $0.contains(": AX ") })
        try expect(try reopened.containsEvent(id: 3))
        try reopened.close(at: at(2))
    }

    check("21 interleaved scopes survive non-AX events, equal seconds and reversed timestamps") { root in
        let writer = try SegmentStore(root: root)
        for body in [frame(full, 1, 1), frame(full, 1, 2), frame(full, 2, 1)] {
            try writer.append(kind: "window.changed", at: at(50), body: body)
        }
        try writer.append(kind: "selection.changed", at: at(51), body: ["nested": .object(frame(diff))])
        try writer.append(kind: "keyboard.text_input", at: at(52), body: ["ax": .null])
        for body in [frame(diff, 2, 1), frame(diff, 1, 2), frame(diff, 1, 1)] {
            try writer.append(kind: "mouse.click", at: at(1), body: body)
        }
        try writer.close(at: at(60))
        try replay(root, [])
    }

    check("21 same PID or same window alone cannot supply a base, including adjacent large window IDs") { root in
        let writer = try SegmentStore(root: root)
        let w: Int64 = 1 << 53
        var noAX = frame(full, 1, w + 1)
        noAX["ax"] = nil
        for body in [frame(full, 1, w), noAX, frame(diff, 1, w + 1), frame(diff, 2, w),
                     frame(diff, 1, w), frame(diff, 2, w), frame(full, 1, w + 1),
                     frame(diff, 1, w + 1), frame(diff, 2, w)] {
            try writer.append(kind: "mouse.click", at: at(0), body: body)
        }
        try writer.close(at: at(5))
        try replay(root, [initial + "2", orphan + "4"])
    }

    check("21 a backfilled fullTree fixes only subsequent diffs in file order") { root in
        let writer = try SegmentStore(root: root)
        try writer.append(kind: "mouse.click", at: at(20), body: frame(diff))
        try writer.append(kind: "window.changed", at: at(610), body: frame(full))
        try writer.append(kind: "window.changed", at: at(1), body: frame(full))
        try writer.append(kind: "mouse.click", at: at(0), body: frame(diff))
        try writer.close(at: at(615))
        try replay(root, [initial + "1", orphan + "1"])
    }

    check("21 both session boundaries reset bases, first AX is counted once per pair per segment") { root in
        let writer = try SegmentStore(root: root)
        try writer.append(kind: "window.changed", at: at(0), body: frame(full))
        for kind in ["session.ended", "session.started"] {
            try writer.append(kind: kind, at: at(0), body: [:])
            try writer.append(kind: "mouse.click", at: at(0), body: frame(diff))
            try writer.append(kind: "window.changed", at: at(0), body: frame(full))
        }
        try writer.close(at: at(1))
        try replay(root, [orphan + "2"])
    }

    check("21 missing and non-integer scope cannot seed a chain or borrow a nested drag endpoint") { root in
        let writer = try SegmentStore(root: root)
        var a = frame(full), b = frame(full), c = frame(diff)
        a["app"] = .object(["processIdentifier": .bool(true)])
        b["window"] = .object(["windowID": .double(1.25)])
        c["window"] = nil
        c["mouse"] = .object(["origin": .object(frame(full))])
        for body in [frame(full), a, b, c, frame(diff)] {
            try writer.append(kind: "mouse.drag", at: at(1), body: body)
        }
        try writer.close(at: at(2))
        try replay(root, [orphan + "1", first + ": AX missing_scope=3"])
    }

    check("21 unknown modes break only their own chain and never escape into diagnostics") { root in
        let writer = try SegmentStore(root: root)
        var absent = frame(full, 3)
        absent["ax"] = .object(["text": .string("fullTree " + marker)])
        for body in [frame(full, 1), frame(full, 2), frame(marker, 1), frame(diff, 2),
                     frame(diff, 1), absent, frame(diff, 3)] {
            try writer.append(kind: marker, at: at(1), body: body)
        }
        try writer.close(at: at(2))
        try replay(root, [initial + "1", orphan + "2", first + ": AX unsupported_mode=2"])
    }

    check("21 historical metadata stays readable, many orphan edits produce only aggregate counts") { root in
        try historical(root, extra: [:])
        var data = Data()
        for id in 1...1024 {
            let row: Object = ["id": id, "timestamp": "2026-01-01T00:02:05Z", "kind": "mouse.click",
                               "app": ["processIdentifier": 123], "window": ["windowID": 456],
                               "ax": ["mode": diff, "text": "~0 " + marker]]
            data.append(try JSONSerialization.data(withJSONObject: row))
            data.append(10)
        }
        try write(data, url(root))
        try replay(root, [initial + "1", orphan + "1024"])
        try warnings(root, "eventCount unreported", "suppressedEventCount unknown")
        try expect(bytes(url(root)) == data)
    }

    check("21 parallel verify keeps segment-local counts and severity across scan batches") { root in
        let writer = try SegmentStore(root: root)
        for n in 0...128 {
            let body = frame(n == 1 || n == 128 ? diff : full)
            try writer.append(kind: "window.changed", at: at(Double(n * 600)), body: body)
        }
        try writer.close(at: at(128 * 600 + 1))
        let last = "2026-01-01T21-20-00Z"
        let expected = [second, last].flatMap { [$0 + ": AX first_not_fullTree=1", $0 + ": AX diff_missing_base=1"] }
        try replay(root, expected)

        // A cross-batch ID collision re-reads the last batch. Its AX counts
        // must appear exactly once, without masking the hard storage error.
        var row = try rows(root, last)[0]
        row["id"] = 1
        try write(JSONSerialization.data(withJSONObject: row) + Data([10]), url(root, last))
        let report = try SegmentVerifier.verify(root: root)
        let duplicate = last + "/events.jsonl line 1: duplicate id"
        try expect(!report.ok && report.problems == [duplicate])
        try expect(report.warnings.filter { $0.contains(": AX ") } == expected)
        let strict = try SegmentVerifier.verify(root: root, requireAXBases: true)
        try expect(!strict.ok && strict.problems.filter { $0 != duplicate } == expected)
        try expect(strict.problems.count == expected.count + 1)
    }
}
