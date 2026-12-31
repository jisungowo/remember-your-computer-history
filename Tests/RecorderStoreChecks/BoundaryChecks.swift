import Foundation
import RecorderStore

/// Mechanism: files of ten minutes and the seconds at their edges.
func boundaryChecks() {
    let iso = ISO8601DateFormatter()
    func stamp(_ second: Int64) -> String { iso.string(from: Date(timeIntervalSince1970: Double(second))) }
    func name(_ start: Int64) -> String { stamp(start).replacingOccurrences(of: ":", with: "-") }

    // Construct the adjacent instants in Date's native epoch. Derive expected
    // names and timestamps only from the known integer boundary.
    let boundaries: [Int64] = [1_767_225_600, 1_709_251_200, 1_767_312_000, 978_307_200, -600, 0, 600]
    for edge in boundaries {
        check("19 nextDown, microsecond control, exact and nextUp at \(stamp(edge))") { root in
            let boundary = Date(timeIntervalSince1970: Double(edge))
            let ref = boundary.timeIntervalSinceReferenceDate
            let store = try SegmentStore(root: root)
            for t in [ref - 0.000001, ref.nextDown, ref, ref.nextUp] {
                let time = Date(timeIntervalSinceReferenceDate: t)
                let earlier = t < ref
                try expect((time < boundary) == earlier)
                let want = earlier ? edge - 1 : edge
                let start = earlier ? edge - 600 : edge
                let actual = try SegmentStore.segmentTime(for: time)
                try expect(actual.second == want && actual.start == start)
                let id = try store.append(kind: "window.changed", at: time, body: [:])
                let row = try rows(root, name(start)).last
                try expect(row?["id"] as? Int64 == id && row?["timestamp"] as? String == stamp(want))
            }
            try store.close(at: boundary)
            try expect(entries(root) == [name(edge - 600), name(edge)])
            try expect(rows(root, name(edge - 600)).count == 2 && rows(root, name(edge)).count == 2)
            try clean(root)
        }
    }

    check("19 suppression, close and an interior whole second use the same floor") { root in
        let store = try SegmentStore(root: root)
        func before(_ s: Double) -> Date {
            Date(timeIntervalSinceReferenceDate: at(s).timeIntervalSinceReferenceDate.nextDown)
        }
        try store.append(kind: "window.changed", at: before(37), body: [:])
        try store.recordSuppressed(at: before(600))
        try expect(rows(root)[0]["timestamp"] as? String == "2026-01-01T00:00:36Z")
        try expect(meta(root)["suppressedEventCount"] as? Int == 1)
        let observed = try object(bytes(url(root, first, "observed-through.json")))
        try expect(observed["observedThrough"] as? String == "2026-01-01T00:09:59Z")
        try store.close(at: before(600))
        try expect(entries(root) == [first] && meta(root)["endedAt"] as? String == "2026-01-01T00:09:59Z")
        try clean(root)
    }

    check("19 segmentTime preserves the store range and rejects non-finite and extreme instants") { _ in
        let first = Date(timeIntervalSince1970: -62_135_596_800)
        let limit = Date(timeIntervalSince1970: 253_402_300_200).timeIntervalSinceReferenceDate
        try expect(SegmentStore.segmentTime(for: first).second == -62_135_596_800)
        let last = try SegmentStore.segmentTime(for: Date(timeIntervalSinceReferenceDate: limit.nextDown))
        try expect(last.second == 253_402_300_199 && last.start == 253_402_299_600)
        for t in [first.timeIntervalSinceReferenceDate.nextDown, limit, .nan, .infinity, -.infinity,
                  .greatestFiniteMagnitude, -.greatestFiniteMagnitude] {
            do {
                _ = try SegmentStore.segmentTime(for: Date(timeIntervalSinceReferenceDate: t))
                throw CheckFailure(line: #line)
            } catch RecorderStoreError.invalidTime {}
        }
    }

    check("20 identical published bytes before and after a repair hide a reserved cross-year ID") { root in
        let writer = try SegmentStore(root: root)
        try writer.append(kind: "window.changed", at: at(-1), body: [:])
        try writer.append(kind: "window.changed", at: at(1), body: [:])
        try writer.close(at: at(3))
        let reader = try SegmentReader(root: root)
        let names = try reader.segmentNames()
        try expect(names == ["2025-12-31T23-50-00Z", first])
        let before = try names.map { try reader.snapshot(named: $0) }
        try expect(before.compactMap(\.lastEventID) == [1, 2])
        let late = try SegmentStore(root: root)
        try expect(try late.append(kind: "window.changed", at: at(-2), body: [:]) == 3)
        try late.close(at: at(3))
        try write(payload(before[0]) + Data("BROKEN\n".utf8), url(root, names[0]))
        let repaired = try SegmentStore(root: root)
        try expect(repaired.recoveryNotices.contains { $0.contains("retained tail repair") })
        try expect(reader.segmentNames() == names)
        for old in before {
            let current = try reader.snapshot(named: old.name)
            try expect(current.metadata == old.metadata && current.observation == old.observation &&
                       payload(current) == payload(old))
        }
        try expect(try repaired.append(kind: "window.changed", at: at(4), body: [:]) == 4)
        try repaired.close(at: at(5))
    }
}
