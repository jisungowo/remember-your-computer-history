import Foundation
#if DEBUG
@testable import RecorderStore
#else
import RecorderStore
#endif

/// Mechanism: reading a store in parallel.
func scanChecks() {
    check("15 strict Gregorian timestamps through the cutover, leap years and normalized invalid dates") { root in
        let store = try SegmentStore(root: root)
        for seconds in [-12_219_292_801.0, -12_219_292_800, -12_212_553_600, -1, 951_782_400, 1_709_164_800] {
            try store.append(kind: "window.changed", at: Date(timeIntervalSince1970: seconds), body: [:])
        }
        try store.append(kind: "window.changed", at: at(90), body: [:])
        try store.close(at: at(120))
        try clean(root)
        let file = url(root)
        let original = try bytes(file)
        for stamp in ["2026-01-01T00:00:60Z", "2025-12-31T24:00:01Z", "2026-01-01T00:01:01z",
                      "2026-02-29T00:00:00Z", "2026-01-01T00:01:00.000Z"] {
            let event: Object = ["id": 7, "timestamp": stamp, "kind": "window.changed"]
            try write(JSONSerialization.data(withJSONObject: event) + Data([10]), file)
            try problems(root, "invalid event identity")
            try rejects { _ = try SegmentStore(root: root) }
        }
        try write(original, file)
        try clean(root)
    }

    check("15 sparse IDs, word boundaries, holes and Int64.max have exact membership after reopen") { root in
        let ids: [Int64] = [1, 63, 64, 65, 127, 128, (1 << 53) + 1, Int64.max]
        try seed(root, count: ids.count)
        var data = Data()
        for id in ids {
            data += Data("{\"id\":\(id),\"kind\":\"window.changed\",\"timestamp\":\"2026-01-01T00:00:00Z\"}\n".utf8)
        }
        try write(data, url(root))
        let store = try SegmentStore(root: root)
        for id in ids { try expect(store.containsEvent(id: id)) }
        let holes: [Int64] = [Int64.min, -1, 0, 2, 62, 66, 126, 129, 1 << 53, Int64.max - 1]
        for id in holes { try expect(!store.containsEvent(id: id)) }
        try rejects { try store.append(kind: "window.changed", at: at(10), body: [:]) }
        try store.close(at: at(11))
        try clean(root)
    }

    check("15 parallel scan locates cross-batch duplicates before repair and merges ID reservations") { root in
        try makeDir(root)
        let iso = ISO8601DateFormatter()
        func start(_ n: Int) -> String { iso.string(from: at(Double(n * 600))) }
        func name(_ n: Int) -> String { start(n).replacingOccurrences(of: ":", with: "-") }
        func event(_ n: Int, id: Int) -> Data {
            Data("{\"id\":\(id),\"kind\":\"window.changed\",\"timestamp\":\"\(start(n))\"}\n".utf8)
        }
        for n in 0...512 {
            try makeDir(root.appendingPathComponent(name(n)))
            let metadata: Object = ["id": name(n), "startedAt": start(n), "endedAt": start(n + 1),
                                    "eventsPath": "/synthetic/events.jsonl", "eventCount": 1, "suppressedEventCount": 0]
            try write(JSONSerialization.data(withJSONObject: metadata), url(root, name(n), "metadata.json"))
            try write(event(n, id: n + 5), url(root, name(n)))
        }
        // The oldest file can hold the newest event. Its torn suffix must stay
        // untouched until every other batch has passed preflight.
        let damaged = event(0, id: 2000) + Data([123])
        try write(damaged, url(root))
        for n in [128, 512] { try write(event(n, id: 2000), url(root, name(n))) }
        try problems(root, "\(name(128))/events.jsonl line 1: duplicate id",
                     "\(name(512))/events.jsonl line 1: duplicate id", "line 2: damaged tail")
        try rejects { _ = try SegmentStore(root: root) }
        try expect(bytes(url(root)) == damaged && entries(root).count == 513)
        for n in [128, 512] { try write(event(n, id: n + 5), url(root, name(n))) }
        try makeDir(root.appendingPathComponent(".mac-history-update.\(first).2500.\(UUID().uuidString)"))
        let writer = try SegmentStore(root: root)
        try expect(writer.containsEvent(id: 2000) && writer.containsEvent(id: 133) && writer.containsEvent(id: 517))
        try expect(!writer.containsEvent(id: 2500) && !writer.containsEvent(id: 2501))
        try expect(try writer.append(kind: "window.changed", at: at(0), body: [:]) == 2502)
        try writer.close(at: at(1))
        let evidence = try entries(root).filter { $0.hasPrefix(".mac-history-repair.") }
        try expect(evidence.count == 1 && bytes(url(root, evidence.first!)) == damaged)
        let report = try SegmentVerifier.verify(root: root)
        try expect(report.problems.count == 2 && report.warnings.filter { !$0.hasPrefix(first) }.count == 512)
    }

    check("15 UTF-8 across blocks, exact-boundary LF, large torn tail and missing LF preserve bytes") { root in
        try seed(root, count: 3)
        let block = 64 * 1024
        func head(_ id: Int) -> Data {
            Data("{\"id\":\(id),\"kind\":\"window.changed\",\"timestamp\":\"2026-01-01T00:00:00Z\",\"text\":\"".utf8)
        }
        let end = Data("\"}\n".utf8)
        var prefix = head(1)
        prefix += Data(repeating: 97, count: block - prefix.count - 1)
        prefix += Data("🧪".utf8) + end + head(2)
        prefix += Data(repeating: 98, count: 2 * block - prefix.count - end.count)
        prefix += end
        let damaged = prefix + head(3) + Data(repeating: 99, count: 2 * block) + Data([0xff, 10])
        try write(damaged, url(root))
        try problems(root, "line 3: damaged tail", "eventCount mismatch")
        let reopened = try SegmentStore(root: root)
        try expect(bytes(url(root)) == prefix)
        let evidence = try entries(root).filter { $0.hasPrefix(".mac-history-repair.") }
        try expect(evidence.count == 1 && bytes(url(root, evidence.first!)) == damaged)
        try expect(try reopened.append(kind: "window.changed", at: at(3), body: [:]) == 4)
        try reopened.close(at: at(4))
        let complete = try bytes(url(root))
        try write(complete.dropLast(), url(root))
        try SegmentStore(root: root).close(at: at(5))
        try expect(bytes(url(root)) == complete && meta(root)["eventCount"] as? Int == 3)
    }

    check("15 a bad line ending at a block boundary is not a repairable tail if another row follows") { root in
        try seed(root)
        let damaged = Data(repeating: 120, count: 65_535) + Data([10]) + (try bytes(url(root)))
        try write(damaged, url(root))
        try problems(root, "line 1: bad line")
        try rejects { _ = try SegmentStore(root: root) }
        try expect(bytes(url(root)) == damaged && entries(root) == [first])
    }

    #if DEBUG
    check("15 premature EOF during a pinned read is a change, never a tail repair") { root in
        try seed(root)
        let dir = try PrivateFile.root(PrivateFile.path(root), create: false)
        let files = try SegmentFiles(dir, first)
        do {
            try files.events.lines(length: files.version.events.size + 1) { _, _ in }
            throw CheckFailure(line: #line)
        } catch RecorderStoreError.changedOnDisk {}
        try clean(root)
    }
    #endif
}
