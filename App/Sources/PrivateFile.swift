import Darwin
import Foundation
import RecorderStore

/// Owner-only file helpers shared by the recorder, updates and summaries.
/// Files are never followed through links and never readable by others.
enum PrivateFile {
    static let invalid = CocoaError(.fileReadCorruptFile)

    /// Holds the folder for one writer. Fails if another process holds it.
    static func lock(_ root: URL) throws -> Int32 {
        let fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw invalid }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw invalid
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(fd)
            throw RecorderStoreError.io(code)
        }
        return fd
    }

    static func read(_ url: URL) throws -> Data {
        let file = try handle(url)
        defer { try? file.close() }
        return try file.readToEnd() ?? Data()
    }

    static func handle(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_uid == getuid(),
              st.st_nlink == 1, st.st_mode & 0o077 == 0 else { throw invalid }
        return file
    }

    /// Writes a new file and syncs it. Never replaces an existing one.
    static func create(_ data: Data, at file: URL) throws {
        let fd = open(file.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw invalid }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    /// Replaces the file as a whole, or leaves it as it was.
    static func replace(_ file: URL, with data: Data) throws {
        let pending = file.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
        try create(data, at: pending)
        guard rename(pending.path, file.path) == 0 else {
            unlink(pending.path)
            throw invalid
        }
    }
}
