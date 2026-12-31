import Darwin
import Foundation
import RecorderStore

/// What the user did and wrote lies in one folder. Spotlight reads nothing
/// below a folder whose name ends in `.noindex`.
///
/// Up to 0.42.0 all of it lay one level higher. `move` takes it over once, and
/// until then the old place is the one that counts, for whoever reads or writes.
enum DataFolder {
    static let name = "Data.noindex"
    /// The records go last. Where they are, the rest is or comes.
    static let parts = ["Memory", "Statistics", SavedPrompt.filename, "Records"]

    static func of(_ base: URL) -> URL {
        let new = base.appendingPathComponent(name)
        return !there(new.appendingPathComponent("Records")) && there(base.appendingPathComponent("Records")) ? base : new
    }

    /// Only while nobody writes there: the lock is the one that every session
    /// holds until it ends. Either everything goes or everything stays. What
    /// was broken off goes on with the next call.
    @discardableResult
    static func move(in base: URL) -> Bool { move(base, base.appendingPathComponent(name)) }

    /// For the version before, that knows only the old place.
    @discardableResult
    static func moveBack(in base: URL) -> Bool {
        guard move(base.appendingPathComponent(name), base) else { return false }
        rmdir(base.appendingPathComponent(name).path)
        return true
    }

    /// What keeps the data from being in one folder of this app: something else
    /// with its name, such as a link, or parts that are still at the old place.
    /// Nothing is deleted then, since it would be half of it, or somebody else's.
    static func astray(in base: URL) -> [URL] {
        let new = base.appendingPathComponent(name)
        if there(new), !Records.isFolder(new) { return [new] }
        return there(new) ? parts.map(base.appendingPathComponent).filter(there) : []
    }

    private static func there(_ file: URL) -> Bool {
        var info = stat()
        return lstat(file.path, &info) == 0
    }

    private static func move(_ from: URL, _ to: URL) -> Bool {
        let left = parts.filter { there(from.appendingPathComponent($0)) && !there(to.appendingPathComponent($0)) }
        guard !left.isEmpty else { return true }
        var held: Int32 = -1
        defer { if held >= 0 { close(held) } }
        for folder in [from, to].map({ $0.appendingPathComponent("Records") }) where there(folder) {
            guard held < 0, let lock = try? PrivateFile.lock(folder) else { return false }
            held = lock
        }
        guard mkdir(to.path, 0o700) == 0 || errno == EEXIST, Records.isFolder(to) else { return false }
        var done = [String]()
        for part in left {
            // One step for each, on the same disk. Nothing is copied or replaced.
            guard renamex_np(from.appendingPathComponent(part).path, to.appendingPathComponent(part).path, UInt32(RENAME_EXCL)) == 0 else {
                for part in done.reversed() { _ = renamex_np(to.appendingPathComponent(part).path, from.appendingPathComponent(part).path, UInt32(RENAME_EXCL)) }
                return false
            }
            done.append(part)
        }
        return true
    }
}
