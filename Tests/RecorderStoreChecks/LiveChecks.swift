import Darwin
import Foundation
import RecorderStore

enum LiveFixture: String { case ordinary, large, backfill }

// Only this executable's synthetic child writes. The parent reads without
// owning a SegmentStore or taking any lock in the fixture.
/// Spec: storage.md 怎样存
func liveWriter(_ count: Int, fixture: LiveFixture) throws {
    let parent = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    try expect(parent.deletingLastPathComponent().path == "/private/tmp" &&
               parent.lastPathComponent.hasPrefix("test-S-check.") && (2...1000).contains(count))
    let root = parent.appendingPathComponent("segments")
    try makeDir(root)
    let writer = try SegmentStore(root: root)
    let padding = fixture == .large ? String(repeating: "x", count: 128 * 1024) : nil
    for i in 1...count {
        try autoreleasepool {
            var body: [String: JSONValue] = ["seq": .int(Int64(i))]
            if let padding { body["x"] = .string(padding) }
            var second = min(i, 599)
            if fixture == .backfill {
                // Establish 16 buckets in order, then interleave updates to
                // opposite halves while the reader walks in ascending order.
                let slot = (i - 1) % 16
                let bucket = i <= 16 ? slot : slot / 2 + (slot % 2) * 8
                second = bucket * 600 + (i - 1) / 16
            }
            let id = try writer.append(kind: "window.changed", at: at(Double(second)), body: body)
            try expect(id == i)
        }
        if i == 1 {
            try FileHandle.standardOutput.write(contentsOf: Data([1]))
            try expect(FileHandle.standardInput.readData(ofLength: 1) == Data([1]))
        }
    }
    try writer.close(at: at(fixture == .backfill ? 16 * 600 : 599))
}

/// Spec: storage.md 怎样存
private func withLiveWriter<State>(_ root: URL, count: Int, fixture: LiveFixture = .ordinary,
                                   prepare: () throws -> State, sample: (State) throws -> Void) throws -> State {
    let child = Process()
    child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    child.currentDirectoryURL = root.deletingLastPathComponent()
    child.arguments = ["--live-writer", String(count), fixture.rawValue]
    let start = Pipe(), ready = Pipe()
    child.standardInput = start
    child.standardOutput = ready
    try child.run()
    defer {
        start.fileHandleForWriting.closeFile()
        if child.isRunning { child.waitUntilExit() }
    }
    let reader = ready.fileHandleForReading
    try expect(reader.readData(ofLength: 1) == Data([1]))
    let state = try prepare()
    try start.fileHandleForWriting.write(contentsOf: Data([1]))
    var status = pollfd(fd: reader.fileDescriptor, events: Int16(POLLIN), revents: 0)
    while true {
        try autoreleasepool { try sample(state) }
        let result = poll(&status, 1, 0)
        if result > 0 { break }
        try expect(result == 0 || errno == EINTR)
    }
    child.waitUntilExit()
    try expect(child.terminationReason == .exit && child.terminationStatus == 0)
    try clean(root)
    return state
}

// Control experiment. Keep the event bytes and compare them with both
// metadata lookup strategies while the writer continuously swaps directories.
/// Spec: storage.md 怎样存
func liveRace(_ root: URL, count: Int) throws {
    func readFile(_ dir: Int32, _ path: String) throws -> Data {
        let fd = openat(dir, path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw RecorderStoreError.io(errno) }
        defer { Darwin.close(fd) }
        return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
    }
    var samples = 0, earlyMiss = 0, pathMiss = 0, pathMismatch = 0, pinnedMiss = 0, pinnedMismatch = 0
    let folder = root.appendingPathComponent(first)
    let metadata = url(root, first, "metadata.json")
    try withLiveWriter(root, count: count, prepare: {}) { _ in
        let dir = open(folder.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        try expect(dir >= 0)
        defer { Darwin.close(dir) }
        let data: Data
        do { data = try readFile(dir, "events.jsonl") }
        catch RecorderStoreError.io(ENOENT) { earlyMiss += 1; return }
        samples += 1
        let lines = data.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
        do {
            let latest = try object(readFile(AT_FDCWD, metadata.path))
            if latest["eventCount"] as? Int != lines { pathMismatch += 1 }
        } catch RecorderStoreError.io(ENOENT) { pathMiss += 1 }
        do {
            let pinned = try object(readFile(dir, "metadata.json"))
            if pinned["eventCount"] as? Int != lines { pinnedMismatch += 1 }
        } catch RecorderStoreError.io(ENOENT) { pinnedMiss += 1 }
    }
    print("CONTROL writes=\(count) samples=\(samples) eventsENOENT=\(earlyMiss)" +
          " pathMismatch=\(pathMismatch) pathENOENT=\(pathMiss)" +
          " pinnedMismatch=\(pinnedMismatch) pinnedENOENT=\(pinnedMiss)")
    try expect(samples > 0 && rows(root).count == count)
}

/// Spec: storage.md 怎样存
func liveSnapshots(_ root: URL, count: Int, report: Bool, large: Bool = false) throws {
    // Independent oracle for every possible publication, including every ID
    // and byte. Comparing lengths or the last ID alone would miss interior loss.
    let iso = ISO8601DateFormatter()
    // Share one immutable suffix across all rows, even in the 125 MiB case.
    let extra = large ? ",\"x\":\"" + String(repeating: "x", count: 128 * 1024) + "\"" : ""
    let suffix = Data((extra + "}\n").utf8)
    var expected = [Data]()
    func stamp(_ i: Int) -> String { iso.string(from: at(Double(min(i, 599)))) }
    for i in 1...count {
        expected.append(Data("{\"id\":\(i),\"kind\":\"window.changed\",\"seq\":\(i),\"timestamp\":\"\(stamp(i))\"".utf8))
        expected.append(suffix)
    }
    func compare(_ snapshot: SegmentSnapshot) throws {
        let n = Int(snapshot.eventCount)
        let header = try object(snapshot.metadata)
        try expect((1...count).contains(n) && snapshot.lastEventID == snapshot.eventCount &&
                   snapshot.name == first && header["id"] as? String == first)
        try expect(Set(header.keys) == six && header["eventCount"] as? Int == n &&
                   header["suppressedEventCount"] as? Int == 0)
        if let observation = snapshot.observation {
            try expect(header["endedAt"] is NSNull && object(observation)["observedThrough"] as? String == stamp(n))
        } else {
            try expect(n == count && header["endedAt"] as? String == stamp(599))
        }
        var part = 0, offset = 0
        try snapshot.readEvents { chunk in
            var rest = chunk
            while !rest.isEmpty {
                try expect(part < 2 * n)
                let next = min(expected[part].count, offset + rest.count)
                try expect(rest.prefix(next - offset) == expected[part][offset..<next])
                rest = rest.dropFirst(next - offset)
                offset = next
                if offset == expected[part].count { part += 1; offset = 0 }
            }
        }
        try expect(part == 2 * n && offset == 0)
    }
    var samples = 0, retries = 0, last: Int64 = 0, versions = 0
    let (reader, original) = try withLiveWriter(root, count: count, fixture: large ? .large : .ordinary, prepare: {
        let reader = try SegmentReader(root: root)
        let original = try reader.snapshot(named: first)
        try expect(original.eventCount == 1)
        return (reader, original)
    }) { reader, _ in
        try expect(reader.segmentNames() == [first])
        let snapshot = try reader.snapshot(named: first)
        try compare(snapshot)
        try expect(snapshot.eventCount >= last)
        if snapshot.eventCount != last { versions += 1 }
        last = snapshot.eventCount
        samples += 1
        retries += snapshot.retries
    }
    try compare(original)
    let final = try reader.snapshot(named: first)
    try compare(final)
    try expect(final.eventCount == count && final.observation == nil && samples > 0)
    if report {
        var usage = rusage()
        try expect(getrusage(RUSAGE_SELF, &usage) == 0)
        let size = expected.reduce(0) { $0 + $1.count }
        print("SNAPSHOT writes=\(count) samples=\(samples) distinctCounts=\(versions)" +
              " retries=\(retries) mismatches=0 finalRows=\(final.eventCount) eventsBytes=\(size)" +
              String(format: " readerPeakMiB=%.1f", Double(usage.ru_maxrss) / 1_048_576))
    }
}

/// Spec: storage.md 怎样存
func liveBuckets(_ root: URL, count: Int, report: Bool) throws {
    let iso = ISO8601DateFormatter()
    let expected = (0..<16).map { iso.string(from: at(Double($0 * 600))).replacingOccurrences(of: ":", with: "-") }
    var passes = 0, samples = 0, retries = 0, skew = 0, cutoff = 0
    var sizes = [Int](repeating: 0, count: 16)
    func copyPass(_ reader: SegmentReader) throws {
        let names = try reader.segmentNames()
        try expect(!names.isEmpty && names == Array(expected.prefix(names.count)))
        var ids = Set<Int>(), highest = 0
        for (bucket, name) in names.enumerated() {
            let part = try reader.snapshot(named: name)
            let lines = try payload(part).split(separator: 10)
            try expect(lines.count >= sizes[bucket] && lines.count == part.eventCount &&
                       object(part.metadata)["eventCount"] as? Int == lines.count)
            for (index, line) in lines.enumerated() {
                let slot = index == 0 ? bucket : (bucket % 8) * 2 + bucket / 8
                let id = 1 + slot + index * 16
                let row = try object(line)
                try expect(row["id"] as? Int == id && row["seq"] as? Int == id && ids.insert(id).inserted)
            }
            highest = max(highest, Int(part.lastEventID ?? 0))
            sizes[bucket] = lines.count
            samples += 1
            retries += part.retries
        }
        // This synthetic writer has no reservations. Only the previously seen
        // cutoff should be complete; later rows are kept as part of the source.
        try expect(ids.max() == highest)
        if cutoff > 0 { try expect((1...cutoff).allSatisfy(ids.contains)) }
        if ids.count != highest { skew += 1 }
        cutoff = highest
    }
    let reader = try withLiveWriter(root, count: count, fixture: .backfill, prepare: {
        try SegmentReader(root: root)
    }) { reader in
        try copyPass(reader)
        passes += 1
    }
    try copyPass(reader)
    try expect(cutoff == count && sizes.reduce(0, +) == count)
    try copyPass(reader)
    if report {
        print("BUCKETS writes=\(count) buckets=16 activePasses=\(passes) samplesIncludingFinal=\(samples)" +
              " retries=\(retries) skewedPasses=\(skew) cutoffGaps=0 duplicateIDs=0 finalRows=\(cutoff)")
    }
}
