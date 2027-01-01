import Foundation
import Darwin

/// One exclusive writer per segments directory. The caller supplies the directory itself.
/// Dropping the instance releases its lock but deliberately does not fabricate a stop time.
/// After initialization every access to mutable state, including fault
/// injection, takes mutex. Private write helpers run inside that same lock.
public final class SegmentStore: EventSink, @unchecked Sendable {
    /// Relative paths and counts only. A successful open can still retain evidence
    /// of a damaged tail or interrupted publication. The verifier also reports it.
    private var notices: [String]
    public var recoveryNotices: [String] { mutex.withLock { notices } }
    /// Incomplete historical evidence at open. These are separate from actual repairs.
    public let openingWarnings: [String]

    private let mutex = NSLock()
    private let path: String
    private var root: PrivateFile?
    private var rootVersion: FileVersion
    private var segments: [Int64: Segment]
    private var newest: Int64?
    private var highestID: Int64

    #if DEBUG
    // Instance-local fault injection for the executable checks. Absent in production.
    enum TestFailure: Equatable {
        case createStage, beforeRename, rename, rootSync, cleanup
        case write(String, after: Int), fileSync(String)
    }
    private var testFailure: TestFailure?
    private var testErrno: Int32 = EIO
    private var testCloneError: Int32?

    func inject(_ failure: TestFailure? = nil, code: Int32 = EIO, cloneError: Int32? = nil) {
        mutex.withLock {
            testFailure = failure
            testErrno = code
            testCloneError = cloneError
        }
    }
    #endif

    /// Resume only from a complete store, including its hidden recovery and ID
    /// reservation directories. A copy assembled from SegmentReader snapshots
    /// is for read-only analysis. Opening it for writing can reuse an issued ID.
    public init(root: URL) throws {
        path = try PrivateFile.path(root)
        let dir = try PrivateFile.root(path, create: true)
        try dir.lock()
        rootVersion = try dir.version(directory: true)
        let scan = try StoreScan(dir)
        guard scan.errors.isEmpty else { throw RecorderStoreError.inconsistentStore }
        self.root = dir
        notices = scan.notices
        openingWarnings = scan.warnings
        segments = scan.segments
        newest = segments.keys.max()
        highestID = scan.highestID
        // Reserve a slot for each possibly lost ID, even when the torn bytes are not JSON.
        // The retained directory name persists this upper bound across subsequent restarts.
        for start in scan.repairs.keys.sorted() {
            guard let segment = segments[start], let repair = scan.repairs[start] else {
                throw RecorderStoreError.inconsistentStore
            }
            if highestID < Int64.max { highestID += 1 }
            try publish(segment, reserved: highestID, repaired: repair)
        }
    }

    /// Unix seconds for the event (rounded down) and the start of its UTC
    /// interval [start, start + 600). Throws invalidTime outside the store range.
    /// Capture can use start as a segment key without opening a store.
    public static func segmentTime(for time: Date) throws -> (second: Int64, start: Int64) {
        let second = try UTC.second(time)
        return (second, UTC.bucket(second))
    }

    /// IDs give the global write order. On failure inspect RecorderStoreError.writeOutcome.
    /// Reopen and resolve .uncertain with containsEvent(id:) before attempting a retry.
    @discardableResult
    public func append(kind: String, at time: Date, body: [String: JSONValue]) throws -> Int64 {
        mutex.lock()
        defer { mutex.unlock() }
        guard root != nil else { throw RecorderStoreError.closed }
        guard highestID < Int64.max else { throw RecorderStoreError.idExhausted }
        let position = try Self.segmentTime(for: time)
        let id = highestID + 1
        let data = try JSON.event(id: id, second: position.second, kind: kind, body: body)
        try record(position, id: id, event: data)
        highestID = id
        return id
    }

    /// Resolve an append against the published rows under the writer lock. Staging
    /// reservations, repair evidence and IDs below a high watermark are not proof.
    /// A thrown error leaves the result unresolved. Query before issuing new writes.
    public func containsEvent(id: Int64) throws -> Bool {
        mutex.lock()
        defer { mutex.unlock() }
        guard let root else { throw RecorderStoreError.closed }
        guard try PrivateFile.root(path, create: false).version(directory: true) == rootVersion else {
            throw RecorderStoreError.changedOnDisk
        }
        // Retry the directory flush that may have failed after the original rename.
        try root.sync()
        let scan = try StoreScan(root)
        guard scan.errors.isEmpty, scan.repairs.isEmpty else { throw RecorderStoreError.inconsistentStore }
        guard scan.segments.count == segments.count,
              scan.segments.allSatisfy({ segments[$0.key]?.version == $0.value.version }) else {
            throw RecorderStoreError.changedOnDisk
        }
        return scan.containsEvent(id: id)
    }

    public func recordSuppressed(at time: Date) throws {
        mutex.lock()
        defer { mutex.unlock() }
        guard root != nil else { throw RecorderStoreError.closed }
        try record(Self.segmentTime(for: time), id: highestID, event: nil)
    }

    public func close(at time: Date) throws {
        mutex.lock()
        defer { root = nil; mutex.unlock() }
        guard root != nil, let newest, var segment = segments[newest],
              segment.hasSuppressionCount, segment.end == nil else { return }
        segment.end = min(segment.boundary, max(segment.lastSecond, try UTC.second(time)))
        try publish(segment, reserved: highestID)
    }

    private func record(_ position: (second: Int64, start: Int64), id: Int64, event: Data?) throws {
        let (second, start) = position
        var target = segments[start] ?? Segment(start: start)
        // Never silently turn an absent historical suppression count into zero.
        // Other buckets in the same archive remain writable.
        guard target.hasSuppressionCount else { throw RecorderStoreError.unknownSuppressionCount }
        if event == nil {
            guard target.suppressed < Int64.max else { throw RecorderStoreError.idExhausted }
            target.suppressed += 1
        } else {
            guard target.count < Int64.max else { throw RecorderStoreError.idExhausted }
            target.count += 1
        }
        target.lastSecond = max(target.lastSecond, second)
        if let newest, start < newest {
            // A previously empty bucket is already past its boundary. Preserve an early
            // stop if it still covers every event, otherwise extend it to the late second.
            target.end = max(target.end ?? target.boundary, second)
        } else {
            if let newest, start > newest, var previous = segments[newest],
               previous.hasSuppressionCount, previous.end == nil {
                previous.end = previous.boundary
                try publish(previous, reserved: highestID, rollover: true)
            }
            newest = start
            // Backfilling an already closed interval must not erase its published end.
            // Only an observation beyond it starts another open interval in this bucket.
            if let end = target.end, second > end { target.end = nil }
        }
        try publish(target, reserved: id, adding: event ?? Data())
    }

    private func publish(_ segment: Segment, reserved: Int64, adding: Data = Data(),
                         repaired: TailRepair? = nil, rollover: Bool = false) throws {
        guard let root else { throw RecorderStoreError.closed }
        var outcome = StoreWriteOutcome.notWritten
        do {
            try replacePair(in: root, segment: segment, reserved: reserved,
                            adding: adding, repaired: repaired, outcome: &outcome)
        } catch {
            self.root = nil // Require a fresh scan after any publication error.
            let cause = error as? RecorderStoreError ?? .io(EIO)
            // An error finishing the previous bucket precedes the requested write,
            // even if that previous bucket was itself successfully published.
            if rollover || repaired != nil { throw cause }
            throw RecorderStoreError.writeFailed(outcome: outcome, eventID: adding.isEmpty ? nil : reserved,
                                                 cause: cause)
        }
    }

    /// Publish the whole segment. APFS clones the old file copy-on-write, so appending does
    /// not re-encode or rewrite existing lines. There is no event/metadata commit gap.
    private func replacePair(in root: PrivateFile, segment: Segment, reserved: Int64,
                             adding: Data, repaired: TailRepair?, outcome: inout StoreWriteOutcome) throws {
        guard try PrivateFile.root(path, create: false).version(directory: true) == rootVersion else {
            throw RecorderStoreError.changedOnDisk
        }
        let name = segment.name
        let old = try segment.version.map { _ in try SegmentFiles(root, name) }
        guard old?.version == segment.version else { throw RecorderStoreError.changedOnDisk }

        let staging = StagingName(segment: segment, reserved: reserved, repair: repaired != nil)
        #if DEBUG
        if testFailure == .createStage { throw RecorderStoreError.io(testErrno) }
        #endif
        let dir = try root.directory(staging.name, create: true)
        let during = try root.version(directory: true)
        #if DEBUG
        dir.testCloneError = testCloneError
        if case let .write(file, after) = testFailure { dir.testWriteFailure = (file, after, testErrno) }
        if case let .fileSync(file) = testFailure { dir.testSyncFailure = (file, testErrno) }
        #endif
        try dir.create(Segment.events, content: repaired?.addLF == true ? Data([10]) : adding,
                       cloning: old?.events, prefix: repaired?.prefix)
        try dir.create(Segment.metadata, content: segment.encode(path: path))
        // Only open segments need separate ordinary-file evidence. In a closed pair
        // endedAt already covers every observation, including suppressed ones.
        let observation = try segment.end == nil
            ? JSON.encode(["observedThrough": UTC.stamp(segment.lastSecond)]) : nil
        if let observation { try dir.create(Segment.observation, content: observation) }
        try dir.setTimeMarkIfSupported(segment.timeMark)
        try dir.sync()
        let ready = try SegmentFiles(root, staging.name)
        guard try ready.observation?.read() == observation,
              ready.version.timeMark == nil || ready.version.timeMark == segment.timeMark else {
            throw RecorderStoreError.changedOnDisk
        }
        if let old, try SegmentFiles(root, name).version != old.version {
            throw RecorderStoreError.changedOnDisk
        }
        guard try PrivateFile.root(path, create: false).version(directory: true) == during else {
            throw RecorderStoreError.changedOnDisk
        }
        let flags = UInt32(old == nil ? RENAME_EXCL : RENAME_SWAP)
        #if DEBUG
        if testFailure == .beforeRename { throw RecorderStoreError.io(testErrno) }
        #endif
        // Never emulate a missing RENAME_SWAP with two non-atomic renames.
        let code: Int32 = {
            #if DEBUG
            if testFailure == .rename { return testErrno }
            #endif
            return renameatx_np(root.fd, staging.name, root.fd, name, flags) == 0 ? 0 : errno
        }()
        guard code == 0 else {
            if code == EIO || code == EINTR { outcome = .uncertain }
            throw RecorderStoreError.io(code)
        }
        outcome = .uncertain
        #if DEBUG
        if testFailure == .rootSync { throw RecorderStoreError.io(testErrno) }
        #endif
        try root.sync()
        guard try SegmentFiles(root, name).version == ready.version else {
            throw RecorderStoreError.changedOnDisk
        }
        outcome = .written
        #if DEBUG
        if testFailure == .cleanup { throw RecorderStoreError.io(testErrno) }
        #endif
        if let old {
            let displaced = try SegmentFiles(root, staging.name)
            guard displaced.version == old.version else { throw RecorderStoreError.changedOnDisk }
            if repaired != nil {
                notices.append(staging.name + ": retained tail repair")
            } else {
                // Never recursively remove a directory. Retain anything unexpected, and
                // always keep the entire original pair byte-for-byte after a tail repair.
                let files = displaced.observation == nil ? Segment.files : Segment.allowedFiles
                for file in files {
                    guard unlinkat(displaced.dir.fd, file, 0) == 0 else { throw RecorderStoreError.io(errno) }
                }
                guard unlinkat(root.fd, staging.name, AT_REMOVEDIR) == 0 else { throw RecorderStoreError.io(errno) }
            }
        }
        rootVersion = try root.version(directory: true)
        var committed = segment
        committed.version = ready.version
        segments[segment.start] = committed
    }
}
