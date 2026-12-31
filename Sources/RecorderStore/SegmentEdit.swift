import Darwin
import Foundation

/// Takes rows out of a finished segment. Its folder must have no writer. The
/// new pair is complete before it takes the place of the old one, as in
/// `SegmentStore`, and the old one is gone when this returns.
public enum SegmentEdit {
    /// `count` says how many rows `events` holds. Every other statement about
    /// the segment stays, such as when it ended and how much was held back.
    public static func replace(in root: URL, name: String, events: Data, count: Int) throws {
        guard let start = UTC.start(name) else { throw RecorderStoreError.inconsistentStore }
        let dir = try PrivateFile.root(PrivateFile.path(root), create: false)
        try dir.lock()
        let old = try SegmentFiles(dir, name)
        guard var metadata = try JSON.object(old.metadata.read()) else { throw RecorderStoreError.inconsistentStore }
        if metadata["eventCount"] != nil { metadata["eventCount"] = count }
        let staging = StagingName(segment: Segment(start: start), reserved: 0, repair: false).name
        do {
            let new = try dir.directory(staging, create: true)
            try new.create(Segment.events, content: events)
            try new.create(Segment.metadata, content: JSON.encode(metadata))
            if let observation = old.observation { try new.create(Segment.observation, content: observation.read()) }
            if let mark = old.version.timeMark { try new.setTimeMarkIfSupported(mark) }
            try new.sync()
            guard try SegmentFiles(dir, name).version == old.version else { throw RecorderStoreError.changedOnDisk }
            guard renameatx_np(dir.fd, staging, dir.fd, name, UInt32(RENAME_SWAP)) == 0 else { throw RecorderStoreError.io(errno) }
        } catch {
            try? discard(staging, in: dir)
            throw error
        }
        try dir.sync()
        try discard(staging, in: dir)
    }

    private static func discard(_ name: String, in root: PrivateFile) throws {
        let dir = try root.directory(name)
        for file in try dir.names() { guard unlinkat(dir.fd, file, 0) == 0 else { throw RecorderStoreError.io(errno) } }
        guard unlinkat(root.fd, name, AT_REMOVEDIR) == 0 else { throw RecorderStoreError.io(errno) }
    }
}
