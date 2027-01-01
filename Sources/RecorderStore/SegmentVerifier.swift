import Foundation

public struct StoreVerification {
    /// Consistency of the files present. Success cannot establish that an
    /// export includes all ID reservations or is safe to resume writing.
    public var ok: Bool
    public var problems: [String]
    /// Includes missing historical evidence and, by default, AX replay findings.
    /// Warnings alone do not make ok false.
    public var warnings: [String] = []
}

public enum SegmentVerifier {
    /// Read-only. Use a quiescent directory for a consistent view across segments.
    /// An archive of another origin can depend on preceding segments, so AX findings are warnings.
    /// Per segment, first_not_fullTree counts distinct (PID, windowID) pairs.
    /// diff_missing_base counts individual diffs without a usable prior fullTree.
    /// The first orphan diff contributes to both. Missing scope and unsupported
    /// mode are counted separately. No window or process identities are reported.
    public static func verify(root: URL) throws -> StoreVerification {
        try verify(root: root, requireAXBases: false)
    }

    /// Set requireAXBases for a known new capture that must start each window
    /// with a fullTree in each segment. Origin cannot be inferred from the files.
    /// This promotes all AX findings to problems. The check uses only scope,
    /// mode and session boundaries. It does not inspect AX text or apply edits.
    public static func verify(root: URL, requireAXBases: Bool) throws -> StoreVerification {
        let path = try PrivateFile.path(root)
        let dir = try PrivateFile.root(path, create: false)
        let scan = try StoreScan(dir, replay: requireAXBases ? .requireBases : .warn)
        let problems = scan.errors + scan.notices
        return StoreVerification(ok: problems.isEmpty, problems: problems, warnings: scan.warnings)
    }
}

/// A staging name also records the highest ID that must not be reissued. A process
/// interruption can leave either side of an atomic swap here. Never auto-delete it.
struct StagingName {
    let name: String
    let reserved: Int64
    let repair: Bool

    init(segment: Segment, reserved: Int64, repair: Bool) {
        self.reserved = reserved
        self.repair = repair
        name = ".mac-history-\(repair ? "repair" : "update").\(segment.name).\(reserved).\(UUID().uuidString)"
    }

    init?(_ name: String) {
        let parts = name.components(separatedBy: ".")
        guard parts.count == 5, parts[0].isEmpty,
              parts[1] == "mac-history-repair" || parts[1] == "mac-history-update",
              UTC.start(parts[2]) != nil,
              let id = Int64(parts[3]), id >= 0, String(id) == parts[3],
              UUID(uuidString: parts[4])?.uuidString == parts[4] else { return nil }
        self.name = name
        reserved = id
        repair = parts[1] == "mac-history-repair"
    }
}

/// The original version stays pinned through preflight. Keep a byte count instead
/// of retaining the full contents of every segment that needs tail recovery.
struct TailRepair {
    let prefix: off_t
    let addLF: Bool
}

/// Both the writer and the verifier use this scan. Only a damaged final physical line
/// can be repaired. Semantic conflicts, foreign files and ambiguous counts block opening.
final class StoreScan {
    // Only offline verification evaluates replay. Never change writer recovery
    // or reject a pinned snapshot based on historical cross-segment dependencies.
    enum ReplayPolicy { case skip, warn, requireBases }
    private let replay: ReplayPolicy
    var segments = [Int64: Segment]()
    // This is a scan of retained data only. Moving away the whole newest segment
    // can be undetectable and can cause ID reuse. No independent archive ledger exists.
    var highestID: Int64 = 0
    var errors = [String]()
    var notices = [String]()
    var warnings = [String]()
    var repairs = [Int64: TailRepair]()
    // Consecutive IDs share a word. Sparse, late and Int64.max IDs never
    // require allocation proportional to the largest ID or fill a missing bit.
    private var ids = [Int64: UInt64]()

    func containsEvent(id: Int64) -> Bool {
        id > 0 && ids[id / 64, default: 0] & (1 << (id % 64)) != 0
    }

    private init(replay: ReplayPolicy = .skip) { self.replay = replay }

    convenience init(_ root: PrivateFile, replay: ReplayPolicy = .skip) throws {
        self.init(replay: replay)
        let before = try root.version(directory: true)
        let names = try root.names().sorted()
        segments.reserveCapacity(names.count)
        // Bound both open descriptors and temporary results. Merge in
        // directory order before any writer may perform repairs.
        let batch = 128
        for start in stride(from: 0, to: names.count, by: 4 * batch) {
            let end = min(start + 4 * batch, names.count)
            if end - start <= batch {
                read(names[start..<end], in: root)
                continue
            }
            for job in Self.parallelRead(names[start..<end], batch: batch, in: root, replay: replay) {
                let part = job.scan
                if part.ids.contains(where: { ids[$0.key, default: 0] & $0.value != 0 }) {
                    // On a collision replay just this batch against earlier IDs for
                    // precise line diagnostics. Never accept a disappearing conflict.
                    let previous = errors.count
                    read(job.names, in: root)
                    if errors.count == previous { errors.append("duplicate id changed while reading") }
                    continue
                }
                ids.merge(part.ids, uniquingKeysWith: |)
                highestID = max(highestID, part.highestID)
                segments.merge(part.segments) { _, new in new }
                repairs.merge(part.repairs) { _, new in new }
                errors += part.errors
                notices += part.notices
                warnings += part.warnings
            }
        }
        if try root.version(directory: true) != before { errors.append("root changed while reading") }
        if let newest = segments.keys.max() {
            for segment in segments.values where segment.start != newest && segment.end == nil {
                warnings.append(segment.name + ": no recorded end for an older segment")
            }
        }
    }

    private typealias Batch = (names: ArraySlice<String>, scan: StoreScan)

    private static func parallelRead(_ names: ArraySlice<String>, batch: Int,
                                     in root: PrivateFile, replay: ReplayPolicy) -> [Batch] {
        // Neither a mutable scan nor a general file handle can be shared.
        // Limit the cross-thread access to this synchronous fan-out. Each
        // index has a distinct scan. The directory only anchors openat(),
        // and nobody reads the results until concurrentPerform has joined.
        struct Reads: @unchecked Sendable {
            let root: PrivateFile
            let batches: [Batch]

            func run(_ index: Int) {
                let part = batches[index]
                part.scan.read(part.names, in: root)
            }
        }
        let jobs = stride(from: names.startIndex, to: names.endIndex, by: batch).map { start in
            Batch(names: names[start..<min(start + batch, names.endIndex)], scan: StoreScan(replay: replay))
        }
        let reads = Reads(root: root, batches: jobs)
        DispatchQueue.concurrentPerform(iterations: jobs.count) { reads.run($0) }
        return jobs
    }

    private func read(_ names: ArraySlice<String>, in root: PrivateFile) {
        for name in names { autoreleasepool { scanEntry(name, in: root) } }
    }

    private func scanEntry(_ name: String, in root: PrivateFile) {
        do {
            if let retained = StagingName(name) {
                let dir = try root.directory(name)
                let names = try dir.names()
                guard names.isSubset(of: Segment.allowedFiles) else { throw RecorderStoreError.inconsistentStore }
                for file in names { _ = try dir.file(file) }
                highestID = max(highestID, retained.reserved)
                notices.append(name + (retained.repair ? ": retained tail repair" : ": interrupted update"))
            } else if let start = UTC.start(name) {
                let files = try SegmentFiles(root, name)
                let segment = try inspect(files, start: start, metadata: files.metadata.read(),
                                          observation: files.observation?.read())
                if repairs[start] != nil && !segment.hasSuppressionCount {
                    errors.append(name + ": cannot repair damaged historical rows without counts")
                }
                if try SegmentFiles(root, name).version != files.version {
                    errors.append(name + ": changed while reading")
                }
                segments[start] = segment
            } else {
                errors.append("unexpected root entry")
            }
        } catch {
            // Never echo an arbitrary filename or a Foundation/JSON diagnostic.
            let label = UTC.start(name) != nil ? name : "root"
            errors.append(label + ": unsafe, unreadable or unexpected files")
        }
    }

    // A live read can only certify a complete, counted publication. Historical
    // evidence without a count remains inspectable via the offline verifier.
    static func validateSnapshot(_ files: SegmentFiles, start: Int64, metadata: Data, observation: Data?,
                                 observeBytes: (Data) -> Void) throws -> (count: Int64, lastID: Int64?) {
        let scan = StoreScan()
        let segment = try scan.inspect(files, start: start, metadata: metadata, observation: observation,
                                       requireCount: true, observeBytes: observeBytes)
        guard scan.errors.isEmpty, scan.notices.isEmpty, scan.repairs.isEmpty else {
            throw RecorderStoreError.inconsistentStore
        }
        return (segment.count, segment.count == 0 ? nil : scan.highestID)
    }

    private func inspect(_ files: SegmentFiles, start: Int64, metadata: Data, observation: Data?,
                         requireCount: Bool = false, observeBytes: (Data) -> Void = { _ in }) throws -> Segment {
        var segment = Segment(start: start)
        segment.version = files.version
        let expected = readMetadata(metadata, segment: &segment)
        if requireCount && expected == nil { throw RecorderStoreError.inconsistentStore }
        try readEvents(files.events, length: files.version.events.size, expected: expected,
                       segment: &segment, observeBytes: observeBytes)
        readTimes(observation, mark: files.version.timeMark, segment: &segment)
        return segment
    }

    private func readTimes(_ observation: Data?, mark: Data?, segment: inout Segment) {
        if let observation {
            guard segment.end == nil, let object = JSON.object(observation), object.count == 1,
                  let text = object["observedThrough"] as? String, let floor = UTC.parse(text),
                  floor >= segment.lastSecond, floor < segment.boundary else {
                errors.append(segment.name + "/" + Segment.observation + ": conflicting observation time")
                return
            }
            segment.lastSecond = floor
        }
        guard let mark else {
            // A closed two-file copy carries its floor in endedAt. If that field was
            // itself edited, only contradictions with surviving rows can be detected.
            // An open segment carries observed-through.json. A copy that lost
            // both that and the xattr can close earlier than the source despite
            // having the same count. Warn and use the remaining dates.
            if segment.end != nil {
                warnings.append(segment.name + ": historical end based on metadata alone")
            } else if observation == nil && segment.suppressed > 0 {
                warnings.append(segment.name + ": latest suppression time unavailable")
            }
            return
        }
        // The optional attribute can stand in for a lost file. If independent
        // evidence is present, it must agree with the portable representation.
        guard mark.count == 21, let floor = UTC.parse(String(decoding: mark.dropFirst(), as: UTF8.self)),
              floor >= segment.lastSecond, floor <= segment.boundary,
              observation == nil || floor == segment.lastSecond,
              segment.end == nil ? (mark.first == UInt8(ascii: "O") && floor < segment.boundary)
                                 : (mark.first == UInt8(ascii: "C") && segment.end == floor) else {
            errors.append(segment.name + ": endedAt or observations conflict with time mark")
            return
        }
        segment.lastSecond = floor
    }

    private func readMetadata(_ data: Data, segment: inout Segment) -> Int64? {
        let name = segment.name
        let file = name + "/" + Segment.metadata
        let keys: Set<String> = ["id", "startedAt", "endedAt", "eventsPath", "eventCount", "suppressedEventCount"]
        // eventsPath describes the source machine. Never resolve, stat or follow it.
        // SegmentFiles opens the fixed sibling events.jsonl via the pinned directory.
        guard let object = JSON.object(data), Set(object.keys).isSubset(of: keys),
              object["id"] as? String == name,
              let startText = object["startedAt"] as? String, let startedAt = UTC.parse(startText),
              startedAt < segment.boundary,
              let source = object["eventsPath"] as? String, source.hasPrefix("/"), !source.utf8.contains(0) else {
            errors.append(file + ": invalid metadata")
            return nil
        }
        segment.startedAt = startedAt
        segment.lastSecond = max(segment.start, startedAt)
        if let raw = object["suppressedEventCount"] {
            guard let suppressed = JSON.integer(raw), suppressed >= 0 else {
                errors.append(file + ": invalid suppressedEventCount")
                return nil
            }
            segment.suppressed = suppressed
        } else {
            segment.hasSuppressionCount = false
            warnings.append(file + ": suppressedEventCount unknown, historical segment is read-only")
        }
        if object["endedAt"] == nil {
            warnings.append(file + ": endedAt not reported")
        } else if !(object["endedAt"] is NSNull) {
            guard let text = object["endedAt"] as? String, let end = UTC.parse(text),
                  (segment.lastSecond ... segment.boundary).contains(end) else {
                errors.append(file + ": invalid endedAt")
                return nil
            }
            segment.end = end
            segment.lastSecond = end
        }
        guard let raw = object["eventCount"] else {
            warnings.append(file + ": eventCount unreported, only observed rows can be counted")
            return nil
        }
        guard let count = JSON.integer(raw), count >= 0 else {
            errors.append(file + ": invalid eventCount")
            return nil
        }
        return count
    }

    private func readEvents(_ events: PrivateFile, length: off_t,
                            expected: Int64?, segment: inout Segment, observeBytes: (Data) -> Void) throws {
        let file = segment.name + "/" + Segment.events
        var offset: off_t = 0
        var count: Int64 = 0
        var previous: Int64 = 0
        var line = 0
        var brokenTail = false
        var ax = replay == .skip ? nil : AXReplayCheck()
        try events.lines(length: length, observe: observeBytes) { bytes, terminated in
            line += 1
            var label: String { "\(file) line \(line)" }
            let next = offset + off_t(bytes.count) + (terminated ? 1 : 0)
            defer { offset = next }
            guard let row = JSON.object(bytes) else {
                // Don't guess which interpretation of an ambiguous but parseable row to keep.
                if next == length,
                   (try? JSONSerialization.jsonObject(with: bytes, options: .fragmentsAllowed)) == nil {
                    brokenTail = true
                    repairs[segment.start] = TailRepair(prefix: offset, addLF: false)
                    notices.append(label + ": damaged tail (\(next - offset) bytes)")
                } else {
                    errors.append(label + ": bad line")
                }
                return
            }
            count += 1
            if !terminated {
                repairs[segment.start] = TailRepair(prefix: length, addLF: true)
                notices.append(label + ": missing final newline")
            }
            guard let id = JSON.integer(row["id"]), id > 0,
                  let kind = row["kind"] as? String, !kind.isEmpty,
                  let stamp = row["timestamp"] as? String, let second = UTC.parse(stamp) else {
                errors.append(label + ": invalid event identity")
                return
            }
            ax?.observe(row, kind: kind)
            if second < segment.start || second >= segment.boundary {
                errors.append(label + ": timestamp outside segment")
            } else if let end = segment.end, second > end {
                errors.append(label + ": timestamp after endedAt")
            }
            // A late event can have a larger ID than events in a later directory.
            // Within a file IDs must increase; across files they must be unique.
            if id <= previous { errors.append(label + ": id regression") }
            if containsEvent(id: id) { errors.append(label + ": duplicate id") }
            ids[id / 64, default: 0] |= 1 << (id % 64)
            previous = id
            highestID = max(highestID, id)
            segment.lastSecond = max(segment.lastSecond, second)
        }
        if let ax {
            let findings = ax.findings(in: segment.name)
            if replay == .requireBases { errors += findings }
            else { warnings += findings }
        }
        segment.count = count
        if let expected, expected != count {
            let message = "\(file): eventCount mismatch (\(expected) vs \(count))"
            if brokenTail && expected == count + 1 {
                notices.append(message)
            } else {
                errors.append(message)
            }
        }
    }
}
