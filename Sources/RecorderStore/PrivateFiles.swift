import Foundation
import Darwin

/// A version is compared before replacing either member of a previously validated pair.
struct FileVersion: Equatable {
    let device: dev_t
    let inode: ino_t
    let size: off_t
    let modified, changed: Int
    let modifiedNS, changedNS: Int

    init(_ st: stat) {
        device = st.st_dev
        inode = st.st_ino
        size = st.st_size
        modified = st.st_mtimespec.tv_sec
        modifiedNS = st.st_mtimespec.tv_nsec
        changed = st.st_ctimespec.tv_sec
        changedNS = st.st_ctimespec.tv_nsec
    }
}

struct SegmentVersion: Equatable {
    let device: dev_t
    let inode: ino_t
    let events, metadata: FileVersion
    let observation: FileVersion?
    let timeMark: Data?
}

/// All children are opened relative to a pinned directory. Never follow links or open a
/// FIFO/device as event data. The root lock lives on the directory itself, not a lock file.
final class PrivateFile {
    let fd: Int32
    private static let flags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK
    private static let directoryFlags = flags | O_DIRECTORY | O_RDONLY

    private init(_ descriptor: Int32) throws {
        guard descriptor >= 0 else { throw RecorderStoreError.io(errno) }
        fd = descriptor
    }

    deinit { Darwin.close(fd) }

    static func path(_ url: URL) throws -> String {
        let path = url.path
        let encoded = url.path(percentEncoded: true)
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
              url.query == nil, url.fragment == nil, url.user == nil, url.password == nil, url.port == nil,
              !encoded.contains("%00"), !encoded.lowercased().contains("%2f"),
              path.hasPrefix("/"), !path.utf8.contains(0), !path.split(separator: "/").contains("..") else {
            throw RecorderStoreError.unsafePath
        }
        // Normalize redundant separators and "." without resolving a symlink or "..".
        let parts = path.split(separator: "/").filter { $0 != "." }
        guard !parts.isEmpty else { throw RecorderStoreError.unsafePath }
        let normalized = "/" + parts.joined(separator: "/")
        // macOS aliases for system temporary directories. Never resolve caller-supplied links.
        if normalized.hasPrefix("/tmp/") || normalized.hasPrefix("/var/") { return "/private" + normalized }
        return normalized
    }

    static func root(_ path: String, create: Bool) throws -> PrivateFile {
        var dir = try PrivateFile(open("/", directoryFlags))
        for part in path.split(separator: "/") {
            let name = String(part)
            var next = openat(dir.fd, name, directoryFlags)
            if next < 0 && errno == ENOENT && create {
                if mkdirat(dir.fd, name, 0o700) != 0 && errno != EEXIST { throw RecorderStoreError.io(errno) }
                next = openat(dir.fd, name, directoryFlags)
            }
            if next < 0 && (errno == ELOOP || errno == ENOTDIR) { throw RecorderStoreError.unsafePath }
            dir = try PrivateFile(next)
        }
        _ = try dir.version(directory: true)
        return dir
    }

    func lock() throws {
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK { throw RecorderStoreError.writerBusy }
            throw RecorderStoreError.io(errno)
        }
    }

    static func validate(_ st: stat, directory: Bool, allowUnlinked: Bool = false) throws {
        guard st.st_uid == getuid(),
              st.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
              st.st_mode & 0o7777 == (directory ? 0o700 : 0o600),
              directory || st.st_nlink == 1 || (allowUnlinked && st.st_nlink == 0) else {
            throw RecorderStoreError.unsafePath
        }
    }

    func version(directory: Bool = false) throws -> FileVersion {
        try FileVersion(checkedStatus(directory: directory))
    }

    private func checkedStatus(directory: Bool, allowUnlinked: Bool = false) throws -> stat {
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw RecorderStoreError.io(errno) }
        try Self.validate(st, directory: directory, allowUnlinked: allowUnlinked)
        // An inherited extended ACL can grant access even with mode 0700/0600.
        if let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) {
            acl_free(UnsafeMutableRawPointer(acl))
            throw RecorderStoreError.unsafePath
        }
        guard errno == ENOENT else { throw RecorderStoreError.io(errno) }
        return st
    }

    // Only for a descriptor already opened with all normal checks. After a
    // directory swap the writer unlinks the old file, changing nlink and ctime.
    // The descriptor still pins the bytes. Never accept an extra hard link.
    func checkSnapshot(_ expected: FileVersion) throws {
        let status = try checkedStatus(directory: false, allowUnlinked: true)
        let current = FileVersion(status)
        if current == expected { return }
        guard status.st_nlink == 0, current.device == expected.device, current.inode == expected.inode,
              current.size == expected.size, current.modified == expected.modified,
              current.modifiedNS == expected.modifiedNS else { throw RecorderStoreError.changedOnDisk }
    }

    func sameDirectory(as other: PrivateFile) throws -> Bool {
        let a = try version(directory: true), b = try other.version(directory: true)
        return a.device == b.device && a.inode == b.inode
    }

    func names() throws -> Set<String> {
        // dup shares the directory offset. Open "." for an independent cursor on every scan.
        let cursor = openat(fd, ".", Self.directoryFlags)
        guard cursor >= 0 else { throw RecorderStoreError.io(errno) }
        guard let stream = fdopendir(cursor) else {
            let code = errno
            Darwin.close(cursor)
            throw RecorderStoreError.io(code)
        }
        defer { closedir(stream) }
        var result = Set<String>()
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw RecorderStoreError.io(errno) }
                return result
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                String(validatingUTF8: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self))
            }
            guard let name else { throw RecorderStoreError.unsafePath }
            if name != "." && name != ".." { result.insert(name) }
        }
    }

    func directory(_ name: String, create: Bool = false) throws -> PrivateFile {
        if create && mkdirat(fd, name, 0o700) != 0 { throw RecorderStoreError.io(errno) }
        let dir = try PrivateFile(openat(fd, name, Self.directoryFlags))
        _ = try dir.version(directory: true)
        return dir
    }

    func file(_ name: String, append: Bool = false) throws -> PrivateFile {
        try checkedFile(name, append: append).file
    }

    // Reuse the checked descriptor's version. The scan still opens and checks
    // the entire segment again after reading, including ownership and ACLs.
    fileprivate func checkedFile(_ name: String, append: Bool = false) throws -> (file: PrivateFile, version: FileVersion) {
        var st = stat()
        guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { throw RecorderStoreError.io(errno) }
        try Self.validate(st, directory: false)
        let flags = Self.flags | (append ? O_WRONLY | O_APPEND : O_RDONLY)
        let file = try PrivateFile(openat(fd, name, flags))
        let version = try file.version()
        guard version == FileVersion(st) else { throw RecorderStoreError.changedOnDisk }
        return (file, version)
    }

    #if DEBUG
    // Scoped to this staging directory and its newly created file.
    var testCloneError: Int32?
    var testWriteFailure: (file: String, after: Int, code: Int32)?
    var testSyncFailure: (file: String, code: Int32)?
    #endif

    private func clone(_ source: PrivateFile, as name: String) throws -> Bool {
        let code: Int32 = {
            #if DEBUG
            if let testCloneError { return testCloneError }
            #endif
            return fclonefileat(source.fd, fd, name, 0) == 0 ? 0 : errno
        }()
        if code == 0 { return true }
        // A resource failure must not trigger a second, more expensive copy.
        if [ENOTSUP, EOPNOTSUPP, EXDEV, ENOSYS].contains(code) { return false }
        throw RecorderStoreError.io(code)
    }

    func create(_ name: String, content: Data, cloning source: PrivateFile? = nil,
                prefix: off_t? = nil) throws {
        let file: PrivateFile
        let copy: PrivateFile?
        if let source, prefix == nil, try clone(source, as: name) {
            file = try self.file(name, append: true)
            copy = nil
        } else {
            file = try PrivateFile(openat(fd, name, Self.flags | O_CREAT | O_EXCL | O_WRONLY, 0o600))
            _ = try file.version()
            copy = source
        }
        #if DEBUG
        if testWriteFailure?.file == name { file.testWriteFailure = testWriteFailure }
        #endif
        if let copy {
            let length = try prefix ?? copy.version().size
            try copy.chunks(length: length) { try file.write($0) }
        }
        try file.write(content)
        #if DEBUG
        if let failure = testSyncFailure, failure.file == name { throw RecorderStoreError.io(failure.code) }
        #endif
        try file.sync()
    }

    func read() throws -> Data {
        do { return try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data() }
        catch { throw RecorderStoreError.io(EIO) }
    }

    // Stream exactly the pinned length. A short read is never evidence of a torn
    // final line. The caller also compares file versions before publication.
    func chunks(length: off_t, _ visit: (Data) throws -> Void) throws {
        var offset: off_t = 0
        var data = Data(count: min(Int(length), 64 * 1024))
        while offset < length {
            let n = data.withUnsafeMutableBytes { bytes in
                pread(fd, bytes.baseAddress, min(bytes.count, Int(length - offset)), offset)
            }
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw RecorderStoreError.io(errno) }
            guard n > 0 else { throw RecorderStoreError.changedOnDisk }
            try autoreleasepool { try visit(data.prefix(n)) }
            offset += off_t(n)
        }
    }

    /// Keep a single incomplete line across blocks. Split on LF bytes before
    /// decoding so a boundary inside a UTF-8 sequence or JSON escape is harmless.
    func lines(length: off_t, observe: (Data) -> Void = { _ in }, _ visit: (Data, Bool) -> Void) throws {
        var pending = Data()
        try chunks(length: length) { chunk in
            observe(chunk)
            var start = chunk.startIndex
            chunk.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                for index in bytes.indices where bytes[index] == 10 {
                    let end = chunk.startIndex + index
                    if pending.isEmpty {
                        visit(chunk[start..<end], true)
                    } else {
                        pending.append(chunk[start..<end])
                        visit(pending, true)
                        pending = Data()
                    }
                    start = end + 1
                }
            }
            if start < chunk.endIndex { pending.append(chunk[start...]) }
        }
        if !pending.isEmpty { visit(pending, false) }
    }

    private func writeOnce(_ base: UnsafeRawPointer, count: Int) -> Int {
        #if DEBUG
        if let failure = testWriteFailure {
            if failure.after == 0 {
                testWriteFailure = nil
                errno = failure.code
                return -1
            }
            let n = Darwin.write(fd, base, min(count, failure.after))
            if n > 0 { testWriteFailure?.after -= n }
            return n
        }
        #endif
        return Darwin.write(fd, base, count)
    }

    private func write(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let n = writeOnce(base.advanced(by: offset), count: bytes.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n >= 0 else { throw RecorderStoreError.io(errno) }
                guard n > 0 else { throw RecorderStoreError.io(EIO) }
                offset += n
            }
        }
    }

    func sync() throws {
        guard fsync(fd) == 0 else { throw RecorderStoreError.io(errno) }
    }

    private static let timeAttribute = "local.machistory.segment-time.v1"
    private static func attributesUnavailable(_ code: Int32) -> Bool {
        [ENOTSUP, EOPNOTSUPP, ENOSYS, EPERM, EACCES, EINVAL].contains(code)
    }

    // Only a redundant local check. Archives may travel through filesystems or tools
    // with no xattr support. Never require this to recover an observation or an end.
    func setTimeMarkIfSupported(_ data: Data) throws {
        let result = data.withUnsafeBytes {
            fsetxattr(fd, Self.timeAttribute, $0.baseAddress, $0.count, 0, XATTR_CREATE)
        }
        let code = errno
        if result != 0 && !Self.attributesUnavailable(code) { throw RecorderStoreError.io(code) }
    }

    func readTimeMark() throws -> Data? {
        var bytes = [UInt8](repeating: 0, count: 21) // O/C followed by a 20-byte UTC timestamp
        let count = fgetxattr(fd, Self.timeAttribute, &bytes, bytes.count, 0, 0)
        let code = errno
        if count < 0 && (code == ENOATTR || Self.attributesUnavailable(code)) { return nil }
        guard count >= 0 else { throw RecorderStoreError.io(code) }
        return Data(bytes.prefix(count))
    }
}

struct SegmentFiles {
    let dir, events, metadata: PrivateFile
    let observation: PrivateFile?
    let version: SegmentVersion

    init(_ root: PrivateFile, _ name: String) throws {
        try self.init(directory: root.directory(name))
    }

    init(directory: PrivateFile) throws {
        dir = directory
        let names = try dir.names()
        guard names == Segment.files || names == Segment.allowedFiles else {
            throw RecorderStoreError.inconsistentStore
        }
        let identity = try dir.version(directory: true)
        let payload = try dir.checkedFile(Segment.events)
        let header = try dir.checkedFile(Segment.metadata)
        let marker = names.contains(Segment.observation) ? try dir.checkedFile(Segment.observation) : nil
        events = payload.file
        metadata = header.file
        observation = marker?.file
        version = try SegmentVersion(device: identity.device, inode: identity.inode,
                                     events: payload.version, metadata: header.version,
                                     observation: marker?.version,
                                     timeMark: dir.readTimeMark())
    }
}
