import CryptoKit
import Foundation

/// Read-only access to a running SegmentStore. The root is the segments
/// directory itself. No writer lock, recovery, file creation or fsync.
///
/// Use exported files for read-only analysis. Never resume a writer from a
/// collection of snapshots. It omits .mac-history-repair.* and .mac-history-update.*,
/// which can hold the only record of an issued ID. Even a verified export
/// can be byte-identical to an earlier store that never issued that ID.
public struct SegmentReader {
    private let path: String
    private let root: PrivateFile
    private static let attempts = 8

    #if DEBUG
    enum OpenStep { case directory, metadata }
    var testDuringOpen: ((OpenStep) throws -> Void)?
    #endif

    public init(root: URL) throws {
        path = try PrivateFile.path(root)
        self.root = try PrivateFile.root(path, create: false)
    }

    private func checkRoot() throws {
        guard try root.sameDirectory(as: PrivateFile.root(path, create: false)) else {
            throw RecorderStoreError.changedOnDisk
        }
    }

    /// Discover published segments. This excludes recovery evidence and ID
    /// reservations in .mac-history-* directories. Revisit old as well as new buckets
    /// on later passes; late events can change previously closed buckets.
    public func segmentNames() throws -> [String] {
        func published() throws -> Set<String> {
            try root.names().filter { name in
                if UTC.start(name) != nil { return true }
                guard StagingName(name) != nil else { throw RecorderStoreError.inconsistentStore }
                return false
            }
        }
        // Compare published names only. Every append can change root ctime.
        var previous = try published()
        for _ in 0..<Self.attempts {
            let names = try published()
            if names == previous {
                try checkRoot()
                return names.sorted()
            }
            previous = names
        }
        throw RecorderStoreError.changedOnDisk
    }

    /// Capture one published version with a verified eventCount and strictly
    /// increasing IDs. ID gaps are legal (other buckets and reserved IDs).
    /// Different buckets are not synchronized to a global instant.
    /// Repeated exchanges during acquisition throw changedOnDisk after 8 tries.
    public func snapshot(named name: String) throws -> SegmentSnapshot {
        guard let start = UTC.start(name) else { throw RecorderStoreError.unsafePath }
        for retry in 0..<Self.attempts {
            let dir = try root.directory(name)
            let files: SegmentFiles, metadata: Data, observation: Data?
            do {
                #if DEBUG
                try testDuringOpen?(.directory)
                #endif
                files = try SegmentFiles(directory: dir)
                metadata = try files.metadata.read()
                #if DEBUG
                try testDuringOpen?(.metadata)
                #endif
                observation = try files.observation?.read()
                // Check the published name again before the potentially long
                // payload scan. Never combine files from successive attempts.
                guard try SegmentFiles(root, name).version == files.version else {
                    throw RecorderStoreError.changedOnDisk
                }
            } catch {
                // Old entries can disappear between any two openat calls. Only
                // retry when a different directory actually took this name.
                if try dir.sameDirectory(as: root.directory(name)) { throw error }
                continue
            }
            try checkRoot()
            return try SegmentSnapshot(name: name, start: start, files: files, metadata: metadata,
                                       observation: observation, retries: retry)
        }
        throw RecorderStoreError.changedOnDisk
    }
}

/// One published segment for read-only analysis. Copy one at a time. Each
/// snapshot retains a read descriptor even after its directory is replaced.
public struct SegmentSnapshot {
    public let name: String
    /// Exact metadata.json bytes. Never reopen the source via eventsPath.
    public let metadata: Data
    /// Exact observed-through.json bytes when present. Include them in the copy.
    /// An open segment that lost it may only have a time xattr. Its suppression time
    /// cannot be preserved by copying the ordinary files alone.
    public let observation: Data?
    public let eventCount: Int64
    /// Last ID in this version, nil for an empty segment. With one append-only
    /// writer, a multi-segment archive can choose a cutoff already seen before
    /// its pass (e.g. the preceding pass's maximum). Re-list and copy every
    /// bucket, keeping whole files. Advance through that cutoff only on success.
    /// A higher ID first seen mid-pass can hide a late append to an earlier bucket.
    /// This is not the writer's highest reserved ID.
    public let lastEventID: Int64?
    public let retries: Int
    private let events: PrivateFile
    private let version: FileVersion
    private let digest: SHA256.Digest

    fileprivate init(name: String, start: Int64, files: SegmentFiles, metadata: Data,
                     observation: Data?, retries: Int) throws {
        self.name = name
        self.metadata = metadata
        self.observation = observation
        self.retries = retries
        events = files.events
        version = files.version.events
        // Unlink changes ctime. A previously opened writable descriptor could
        // still modify bytes and restore mtime, so remember the exact stream
        // checked by the verifier. No hash or index is written to the archive.
        var hash = SHA256()
        let info = try StoreScan.validateSnapshot(files, start: start, metadata: metadata, observation: observation) {
            hash.update(data: $0)
        }
        eventCount = info.count
        lastEventID = info.lastID
        digest = hash.finalize()
        try events.checkSnapshot(version)
    }

    /// Stream exact events.jsonl bytes from offset zero. No callbacks occur
    /// during acquisition or retries. The digest is checked after the final
    /// callback. Publish the destination only on success and discard it on error.
    public func readEvents(_ receive: (Data) throws -> Void) throws {
        try events.checkSnapshot(version)
        var hash = SHA256()
        try events.chunks(length: version.size) { chunk in
            hash.update(data: chunk)
            try receive(chunk)
        }
        guard hash.finalize() == digest else { throw RecorderStoreError.changedOnDisk }
        try events.checkSnapshot(version)
    }
}
