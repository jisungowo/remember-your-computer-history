import Foundation
import Darwin
#if DEBUG
@testable import RecorderStore
#else
import RecorderStore
#endif

/// Helper
func payload(_ snapshot: SegmentSnapshot) throws -> Data {
    var data = Data()
    try snapshot.readEvents { data.append($0) }
    return data
}

/// Spec: storage.md 怎样存
/// Mechanism: copies that a reader takes while the store is written.
func snapshotChecks() {
    check("18 independent writer and reader processes, byte-exact prefixes and retained first publication") {
        try liveSnapshots($0, count: 128, report: false)
    }

    check("18 a fresh pass covers the previous cutoff across 16 concurrently backfilled buckets") {
        try liveBuckets($0, count: 128, report: false)
    }

    check("18 rollover, late IDs, suppression and a portable copy made from pinned versions") { root in
        let writer = try SegmentStore(root: root)
        let reader = try SegmentReader(root: root)
        try expect(reader.segmentNames().isEmpty)
        try writer.recordSuppressed(at: at(590))
        let empty = try reader.snapshot(named: first)
        try expect(empty.eventCount == 0 && empty.lastEventID == nil && payload(empty).isEmpty && empty.observation != nil)
        try writer.append(kind: "window.changed", at: at(1), body: [:])
        try writer.append(kind: "window.changed", at: at(601), body: [:])
        let old = try reader.snapshot(named: first)
        try writer.append(kind: "window.changed", at: at(2), body: [:])
        try writer.recordSuppressed(at: at(1101))
        let names = try reader.segmentNames()
        try expect(names == [first, second])
        let snapshots = try names.map { try reader.snapshot(named: $0) }
        try expect(snapshots.map(\.eventCount) == [2, 1] && old.eventCount == 1)
        try expect(snapshots[0].observation == nil && snapshots[1].observation != nil)
        for part in snapshots {
            try expect(payload(part) == bytes(url(root, part.name)))
            try expect(part.metadata == bytes(url(root, part.name, "metadata.json")))
        }
        try expect(snapshots[1].observation == bytes(url(root, second, "observed-through.json")))
        try writer.append(kind: "window.changed", at: at(1110), body: [:])
        try writer.close(at: at(1111))
        try expect(reader.snapshot(named: second).eventCount == 2)
        try expect(payload(old).split(separator: 10).count == 1 && payload(empty).isEmpty)
        let copy = root.deletingLastPathComponent().appendingPathComponent("portable")
        try makeDir(copy)
        for part in snapshots {
            try makeDir(copy.appendingPathComponent(part.name))
            try write(payload(part), url(copy, part.name))
            try write(part.metadata, url(copy, part.name, "metadata.json"))
            if let extra = part.observation { try write(extra, url(copy, part.name, "observed-through.json")) }
        }
        try clean(copy)
        try expect(rows(copy).compactMap { $0["id"] as? Int } == [1, 3])
        try expect(rows(copy, second).compactMap { $0["id"] as? Int } == [2])
        try SegmentStore(root: copy).close(at: at(602))
        try expect(meta(copy, second)["endedAt"] as? String == "2026-01-01T00:18:21Z")
        try clean(copy)
    }

    check("18 swaps during multi-block transfer do not splice, repeat or truncate bytes") { root in
        let writer = try SegmentStore(root: root)
        try writer.append(kind: "window.changed", at: at(10),
                          body: ["text": .string(String(repeating: "合成🧪", count: 32_768))])
        let expected = try bytes(url(root))
        let reader = try SegmentReader(root: root)
        let held = try reader.snapshot(named: first)
        var data = Data(), blocks = 0
        try held.readEvents { chunk in
            blocks += 1
            if blocks == 1 {
                try writer.recordSuppressed(at: at(11))
                try writer.append(kind: "window.changed", at: at(12), body: [:])
                try writer.close(at: at(30))
            }
            data.append(chunk)
        }
        try expect(blocks > 1 && data == expected && payload(held) == expected)
        try expect(held.observation != nil && object(held.metadata)["suppressedEventCount"] as? Int == 0)
        let later = try reader.snapshot(named: first)
        try expect(later.observation == nil && later.eventCount == 2 && payload(later) == bytes(url(root)))
        enum Stop: Error { case consumer }
        var callbacks = 0
        do {
            try held.readEvents { _ in callbacks += 1; throw Stop.consumer }
            throw CheckFailure(line: #line)
        } catch Stop.consumer {}
        try expect(callbacks == 1)
    }

    check("18 torn, duplicate, uncounted or miscounted sources cannot yield a snapshot or trigger repair") { root in
        try seed(root, count: 2)
        let reader = try SegmentReader(root: root)
        let original = try bytes(url(root))
        let line = Data(original.prefix { $0 != 10 }) + Data([10])
        for invalid in [original + Data([123]), original.dropLast(), line + line] {
            try write(invalid, url(root))
            try rejects { _ = try reader.snapshot(named: first) }
            try expect(bytes(url(root)) == invalid && entries(root) == [first])
        }
        try write(original, url(root))
        var header = try meta(root)
        for count in [3, nil] as [Int?] {
            header["eventCount"] = count
            try write(JSONSerialization.data(withJSONObject: header), url(root, first, "metadata.json"))
            try rejects { _ = try reader.snapshot(named: first) }
        }
        try expect(entries(root) == [first])
    }

    check("18 in-place mutation before or during transfer fails without replaying the consumer") { root in
        try seed(root)
        let reader = try SegmentReader(root: root)
        let file = url(root)
        let before = try reader.snapshot(named: first)
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        try output.seekToEnd()
        try output.write(contentsOf: Data([32, 10]))
        var callbacks = 0
        try rejects { try before.readEvents { _ in callbacks += 1 } }
        try expect(callbacks == 0)
        try output.truncate(atOffset: output.offsetInFile - 2)
        let next = try reader.snapshot(named: first)
        try rejects {
            try next.readEvents { _ in
                callbacks += 1
                try output.write(contentsOf: Data([10]))
            }
        }
        try expect(callbacks == 1)
    }

    check("18 same size and mtime cannot disguise a changed unlinked snapshot") { root in
        let writer = try SegmentStore(root: root)
        try writer.append(kind: "window.changed", at: at(10), body: [:])
        let mutable = try FileHandle(forWritingTo: url(root))
        defer { try? mutable.close() }
        let fd = mutable.fileDescriptor
        var before = stat(), after = stat()
        try expect(fstat(fd, &before) == 0)
        let held = try SegmentReader(root: root).snapshot(named: first)
        try writer.append(kind: "window.changed", at: at(12), body: [:])
        try writer.close(at: at(15))
        try mutable.write(contentsOf: Data([88]))
        try expect(futimens(fd, [before.st_atimespec, before.st_mtimespec]) == 0)
        try expect(fstat(fd, &after) == 0 && after.st_nlink == 0 && after.st_size == before.st_size)
        try expect(after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec &&
                   after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec)
        do {
            _ = try payload(held)
            throw CheckFailure(line: #line)
        } catch RecorderStoreError.changedOnDisk {}
        try clean(root)
    }

    check("18 missing roots, path traversal, staging names, links, broad modes and replaced roots fail closed") { root in
        try rejects { _ = try SegmentReader(root: root) }
        try expect(!FileManager.default.fileExists(atPath: root.path))
        try seed(root)
        let reader = try SegmentReader(root: root)
        let stage = ".mac-history-update.\(first).2.\(UUID().uuidString)"
        try makeDir(root.appendingPathComponent(stage))
        try expect(reader.segmentNames() == [first])
        for name in [stage, "../\(first)", first + "/.", first + "\0", "2026-01-01T00-01-00Z"] {
            try rejects { _ = try reader.snapshot(named: name) }
        }
        let event = url(root)
        let alias = root.deletingLastPathComponent().appendingPathComponent("alias")
        try expect(chmod(event.path, 0o640) == 0)
        try rejects { _ = try reader.snapshot(named: first) }
        try expect(chmod(event.path, 0o600) == 0)
        let held = try reader.snapshot(named: first)
        try FileManager.default.linkItem(at: event, to: alias)
        try rejects { _ = try reader.snapshot(named: first) }
        try rejects { _ = try payload(held) }
        try FileManager.default.removeItem(at: alias)
        try FileManager.default.moveItem(at: event, to: alias)
        try FileManager.default.createSymbolicLink(at: event, withDestinationURL: alias)
        try rejects { _ = try reader.snapshot(named: first) }
        try FileManager.default.removeItem(at: event)
        try FileManager.default.moveItem(at: alias, to: event)
        try FileManager.default.moveItem(at: root, to: alias)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: alias)
        try rejects { _ = try SegmentReader(root: root) }
        try FileManager.default.removeItem(at: root)
        try seed(root)
        try rejects { _ = try reader.snapshot(named: first) }
        try rejects { _ = try reader.segmentNames() }
    }

    #if DEBUG
    check("18 forced exchange during acquisition retries the whole segment even with unchanged event count") { root in
        let writer = try SegmentStore(root: root)
        try writer.append(kind: "window.changed", at: at(1), body: [:])
        var reader = try SegmentReader(root: root)
        var opens = 0
        reader.testDuringOpen = { step in
            guard step == .metadata else { return }
            opens += 1
            if opens == 1 { try writer.recordSuppressed(at: at(590)) }
        }
        let snapshot = try reader.snapshot(named: first)
        try expect(opens == 2 && snapshot.retries == 1 && snapshot.eventCount == 1)
        try expect(object(snapshot.metadata)["suppressedEventCount"] as? Int == 1)
        try expect(snapshot.observation == bytes(url(root, first, "observed-through.json")))
        try writer.close(at: at(5))
        try clean(root)
    }

    check("18 continual replacement exhausts eight attempts, then the same reader can recover") { root in
        let writer = try SegmentStore(root: root)
        try writer.recordSuppressed(at: at(10))
        var reader = try SegmentReader(root: root)
        var opens = 0
        reader.testDuringOpen = { step in
            guard step == .directory else { return }
            opens += 1
            try writer.recordSuppressed(at: at(11))
        }
        do {
            _ = try reader.snapshot(named: first)
            throw CheckFailure(line: #line)
        } catch RecorderStoreError.changedOnDisk {}
        try expect(opens == 8)
        reader.testDuringOpen = nil
        try expect(object(reader.snapshot(named: first).metadata)["suppressedEventCount"] as? Int == 9)
        try writer.close(at: at(15))
        try clean(root)
    }
    #endif
}
