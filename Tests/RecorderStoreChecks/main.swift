import Foundation
import Darwin
import struct os.OSAllocatedUnfairLock
#if DEBUG
@testable import RecorderStore
#else
import RecorderStore
#endif

// A separate, disposable tree per check. No user files, capture APIs or test framework.
let epoch = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01T00:00:00Z
let first = "2026-01-01T00-00-00Z"
let second = "2026-01-01T00-10-00Z"
let marker = "SYNTHETIC-PRIVATE-MARKER"
let six: Set<String> = ["id", "startedAt", "endedAt", "eventsPath", "eventCount", "suppressedEventCount"]
typealias Object = [String: Any]
private let totals = OSAllocatedUnfairLock(initialState: (passed: 0, failed: 0))

/// Helper
func resultCode() -> Int32 { totals.withLock { $0.failed == 0 ? 0 : 1 } }

struct CheckFailure: Error { let line: UInt }
/// Helper
func expect(_ condition: @autoclosure () throws -> Bool, line: UInt = #line) throws {
    if try !condition() { throw CheckFailure(line: line) }
}

/// Helper
func rejects(_ operation: () throws -> Void, line: UInt = #line) throws {
    do { try operation() }
    catch is RecorderStoreError { return }
    throw CheckFailure(line: line)
}

/// Helper
func check(_ title: String, _ test: (URL) throws -> Void) {
    do {
        var template = Array("/tmp/test-S-check.XXXXXX".utf8CString)
        guard mkdtemp(&template) != nil else { throw CheckFailure(line: #line) }
        let dir = URL(fileURLWithPath: String(cString: template), isDirectory: true)
        let result = Result { try test(dir.appendingPathComponent("segments")) }
        try FileManager.default.removeItem(at: dir)
        try result.get()
        totals.withLock { $0.passed += 1 }
        print("PASS \(title)")
    } catch {
        totals.withLock { $0.failed += 1 }
        let detail = (error as? CheckFailure).map { "line \($0.line)" } ?? String(describing: type(of: error))
        print("FAIL \(title) (\(detail))")
    }
}

/// Helper
func at(_ seconds: Double) -> Date { epoch.addingTimeInterval(seconds) }
/// Helper
func url(_ root: URL, _ name: String = first, _ file: String = "events.jsonl") -> URL {
    root.appendingPathComponent(name).appendingPathComponent(file)
}
/// Helper
func bytes(_ file: URL) throws -> Data { try Data(contentsOf: file) }
/// Helper
func object(_ data: Data) throws -> Object {
    guard let object = try JSONSerialization.jsonObject(with: data) as? Object else {
        throw CheckFailure(line: #line)
    }
    return object
}
/// Helper
func meta(_ root: URL, _ name: String = first) throws -> Object {
    try object(bytes(url(root, name, "metadata.json")))
}
/// Helper
func rows(_ root: URL, _ name: String = first) throws -> [Object] {
    let data = try bytes(url(root, name))
    try expect(data.isEmpty || data.last == 10)
    return try data.split(separator: 10).map { try object(Data($0)) }
}
/// Helper
func entries(_ dir: URL) throws -> Set<String> {
    Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
}
/// Helper
func write(_ data: Data, _ file: URL) throws {
    try data.write(to: file)
    try expect(chmod(file.path, 0o600) == 0)
}
/// Helper
func makeDir(_ directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
}
/// Helper
func seed(_ root: URL, count: Int = 1) throws {
    let store = try SegmentStore(root: root)
    for n in 0..<count {
        try store.append(kind: "window.changed", at: at(Double(n)), body: ["window": .object(["title": .string(marker)])])
    }
    try store.close(at: at(8))
}
/// Mechanism: what the verifier says.
func problems(_ root: URL, _ reasons: String...) throws {
    let result = try SegmentVerifier.verify(root: root)
    try expect(!result.ok)
    let message = result.problems.joined(separator: "\n")
    try expect(!message.contains(marker) && !message.contains(root.path) && !message.contains("/tmp/"))
    for reason in reasons { try expect(message.contains(reason)) }
}
/// Mechanism: what the verifier says.
func clean(_ root: URL) throws {
    let result = try SegmentVerifier.verify(root: root)
    try expect(result.ok && result.problems.isEmpty)
}
/// Mechanism: what the verifier says.
func warnings(_ root: URL, _ reasons: String...) throws {
    let result = try SegmentVerifier.verify(root: root)
    try expect(result.ok && result.problems.isEmpty)
    let message = result.warnings.joined(separator: "\n")
    try expect(!message.contains(marker) && !message.contains(root.path) && !message.contains("/tmp/"))
    for reason in reasons { try expect(message.contains(reason)) }
}

// Write bytes to fresh files so no file IDs, dates, ACLs or extended attributes
// are carried across to the second synthetic archive.
/// Helper
func copyOrdinaryFiles(_ source: URL, to copy: URL) throws {
    try makeDir(copy)
    for name in try entries(source) {
        let original = source.appendingPathComponent(name)
        let target = copy.appendingPathComponent(name)
        try makeDir(target)
        for file in try entries(original) {
            try write(bytes(original.appendingPathComponent(file)), target.appendingPathComponent(file))
        }
        try expect(getxattr(target.path, "local.machistory.segment-time.v1", nil, 0, 0, XATTR_NOFOLLOW) < 0 && errno == ENOATTR)
    }
}

/// Helper
func historical(_ root: URL, extra: Object) throws {
    try makeDir(root)
    try makeDir(root.appendingPathComponent(first))
    var header: Object = [
        "id": first, "startedAt": "2026-01-01T00:02:00Z",
        "eventsPath": "/other-machine/\(marker)/segments/\(first)/events.jsonl"
    ]
    for (key, value) in extra { header[key] = value }
    let row: Object = ["kind": "window.changed", "id": 42, "timestamp": "2026-01-01T00:02:05Z"]
    try write(JSONSerialization.data(withJSONObject: header), url(root, first, "metadata.json"))
    try write(JSONSerialization.data(withJSONObject: row) + Data([10]), url(root))
}

/// Spec: storage.md 怎样存
func mode(_ file: URL, _ expected: mode_t) throws {
    var st = stat()
    try expect(lstat(file.path, &st) == 0)
    try expect(st.st_uid == getuid() && st.st_mode & 0o7777 == expected)
}

let options = Array(CommandLine.arguments.dropFirst())
if options.first == "--live-writer" {
    let args = CommandLine.arguments
    guard args.count == 4, let count = Int(args[2]), let fixture = LiveFixture(rawValue: args[3]) else { exit(1) }
    do { try liveWriter(count, fixture: fixture) }
    catch { exit(1) }
    exit(0)
}

if options == ["--live-race"] {
    check("two-process live read control") { try liveRace($0, count: 1000) }
    exit(resultCode())
}

if options == ["--live-snapshots"] || options == ["--live-snapshots", "--large"] {
    check("two-process live snapshots") {
        try liveSnapshots($0, count: 1000, report: true, large: CommandLine.arguments.contains("--large"))
    }
    exit(resultCode())
}

if options == ["--live-buckets"] {
    check("two-process interleaved late arrivals") { try liveBuckets($0, count: 1000, report: true) }
    exit(resultCode())
}

if options.first == "--benchmark" {
    check("synthetic storage benchmark") { try benchmark(root: $0, arguments: Array(CommandLine.arguments.dropFirst(2))) }
    exit(resultCode())
}

guard options.isEmpty else {
    print("Unknown storage check or extra arguments. Omit the arguments to run the full suite.")
    exit(2)
}

// Mechanism: files of ten minutes and the seconds at their edges.
check("01 UTC floor and [start, end) at negative, zero and positive boundaries") { root in
    let store = try SegmentStore(root: root)
    let fixtures: [(Double, String, String)] = [
        (-62_135_596_800, "0001-01-01T00-00-00Z", "0001-01-01T00:00:00Z"),
        (-12_219_292_801, "1582-10-14T23-50-00Z", "1582-10-14T23:59:59Z"),
        (-600.25, "1969-12-31T23-40-00Z", "1969-12-31T23:49:59Z"),
        (-600, "1969-12-31T23-50-00Z", "1969-12-31T23:50:00Z"),
        (-1, "1969-12-31T23-50-00Z", "1969-12-31T23:59:59Z"),
        (-0.01, "1969-12-31T23-50-00Z", "1969-12-31T23:59:59Z"),
        (0, "1970-01-01T00-00-00Z", "1970-01-01T00:00:00Z"),
        (599.999, "1970-01-01T00-00-00Z", "1970-01-01T00:09:59Z"),
        (600, "1970-01-01T00-10-00Z", "1970-01-01T00:10:00Z")
    ]
    for (instant, name, stamp) in fixtures {
        try store.append(kind: "window.changed", at: Date(timeIntervalSince1970: instant), body: [:])
        try expect(rows(root, name).last?["timestamp"] as? String == stamp)
    }
    try store.close(at: Date(timeIntervalSince1970: 1_200))
    try expect(entries(root) == Set(fixtures.map { $0.1 }))
    try clean(root)
}

// Spec: capture.md 共同字段
// Spec: architecture.md 承诺
check("02 same-second order, nested JSON, reserved keys and monotonic IDs after reopen") { root in
    let store = try SegmentStore(root: root)
    for key in ["id", "kind", "timestamp"] {
        try rejects { try store.append(kind: "window.changed", at: at(0), body: [key: .int(1)]) }
    }
    try rejects { try store.append(kind: "", at: at(0), body: [:]) }
    try rejects { try store.append(kind: "a", at: at(0), body: ["x": .double(.nan)]) }
    try rejects { try store.recordSuppressed(at: Date(timeIntervalSince1970: .infinity)) }
    try expect(entries(root).isEmpty)
    let value = "a\n中文\"\\:,}🧪"
    for n in 1...3 {
        let id = try store.append(kind: "window.changed", at: at(1 - Double(n) / 10), body: [
            "window": .object(["title": .string(value), "windowID": .int(Int64(n))]),
            "test": .array([.double(1.25), .bool(true), .null, .int(Int64.max)])
        ])
        try expect(id == Int64(n))
    }
    try store.close(at: at(4))
    try rejects { try store.recordSuppressed(at: at(4)) }
    try rejects { try store.append(kind: "a", at: at(4), body: [:]) }
    let reopened = try SegmentStore(root: root)
    try expect(try reopened.append(kind: "session.ended", at: at(5), body: [:]) == 4)
    try reopened.close(at: at(6))
    let records = try rows(root)
    try expect(records.compactMap { $0["id"] as? Int } == [1, 2, 3, 4])
    for (index, row) in records.prefix(3).enumerated() {
        let window = row["window"] as? Object
        try expect(window?["windowID"] as? Int == index + 1 && window?["title"] as? String == value)
        try expect(row["timestamp"] as? String == "2026-01-01T00:00:00Z")
        let array = row["test"] as? [Any]
        try expect(array?.count == 4 && array?[0] as? Double == 1.25 && array?[1] as? Bool == true)
        try expect(array?[2] is NSNull && array?[3] as? Int64 == Int64.max)
    }
    try clean(root)
}

check("02 exhausted Int64 IDs and counters fail without changing the pair") { root in
    try seed(root)
    var record = try rows(root)[0]
    record["id"] = Int64.max
    var header = try meta(root)
    header["suppressedEventCount"] = Int64.max
    let events = try JSONSerialization.data(withJSONObject: record) + Data([10])
    let metadata = try JSONSerialization.data(withJSONObject: header)
    try write(events, url(root))
    try write(metadata, url(root, first, "metadata.json"))
    let store = try SegmentStore(root: root)
    try rejects { try store.append(kind: "window.changed", at: at(9), body: [:]) }
    try rejects { try store.recordSuppressed(at: at(9)) }
    try store.close(at: at(10))
    try expect(bytes(url(root)) == events && bytes(url(root, first, "metadata.json")) == metadata)
    try clean(root)
}

// Spec: capture.md 共同字段
check("03 late rows go to the original bucket, including a previously missing bucket") { root in
    let store = try SegmentStore(root: root)
    for t in [3, 1_201, 601, 2] { try store.append(kind: "window.changed", at: at(Double(t)), body: [:]) }
    try store.recordSuppressed(at: at(5))
    try store.close(at: at(1_205))
    try expect(rows(root).compactMap { $0["id"] as? Int } == [1, 4])
    try expect(rows(root, second).first?["id"] as? Int == 3)
    try expect(meta(root, second)["endedAt"] as? String == "2026-01-01T00:20:00Z")
    try expect(meta(root)["suppressedEventCount"] as? Int == 1)
    let reopened = try SegmentStore(root: root)
    try expect(try reopened.append(kind: "window.changed", at: at(3), body: [:]) == 5)
    try reopened.close(at: at(9))
    try expect(meta(root, "2026-01-01T00-20-00Z")["endedAt"] as? String == "2026-01-01T00:20:05Z")
    try clean(root)
}

// Spec: capture.md 没记到或只记到一部分
// Spec: architecture.md 承诺
check("04 torn bytes survive repair, valid prefix and metadata remain readable") { root in
    try seed(root, count: 2)
    let file = url(root)
    let prefix = try bytes(file)
    let original = prefix + Data("{\"id\":3,\"kind\":\"".utf8) + Data([0xff, 0x00])
    let oldMeta = try bytes(url(root, first, "metadata.json"))
    try write(original, file)
    try problems(root, "damaged tail")
    try expect(bytes(file) == original)
    let reopened = try SegmentStore(root: root)
    try expect(bytes(file) == prefix)
    let retained = try entries(root).filter { $0.hasPrefix(".mac-history-repair.") }
    try expect(retained.count == 1)
    try expect(reopened.recoveryNotices.contains { $0.contains("damaged tail") })
    for name in retained {
        try expect(reopened.recoveryNotices.contains { $0.contains(name) })
        try expect(bytes(url(root, name)) == original)
        try expect(bytes(url(root, name, "metadata.json")) == oldMeta)
        try mode(root.appendingPathComponent(name), 0o700)
        try mode(url(root, name), 0o600)
    }
    try reopened.append(kind: "session.started", at: at(10), body: [:])
    try reopened.close(at: at(11))
    try expect(meta(root)["eventCount"] as? Int == 3 && rows(root).count == 3)
    try problems(root, "retained tail repair")
}

check("04 damaged committed final row is retained and its ID is never reused") { root in
    try seed(root, count: 3)
    let file = url(root)
    let data = try bytes(file)
    let prefix = data.split(separator: 10).prefix(2).reduce(Data()) { $0 + $1 + Data([10]) }
    let damaged = prefix + Data("BROKEN-\(marker)\n".utf8)
    try write(damaged, file)
    try problems(root, "damaged tail", "eventCount mismatch")
    try SegmentStore(root: root).close(at: at(20))
    try expect(bytes(file) == prefix && meta(root)["eventCount"] as? Int == 2)
    let store = try SegmentStore(root: root)
    try expect(try store.append(kind: "window.changed", at: at(21), body: [:]) > 3)
    try store.close(at: at(22))
    for name in try entries(root) where name.hasPrefix(".mac-history-repair.") {
        try expect(bytes(url(root, name)) == damaged)
    }
    try problems(root, "retained tail repair")
}

check("04 a complete final JSON object missing only LF is kept") { root in
    try seed(root, count: 2)
    let file = url(root)
    let original = try bytes(file)
    try write(original.dropLast(), file)
    try problems(root, "missing final newline")
    try SegmentStore(root: root).close(at: at(9))
    try expect(bytes(file) == original && rows(root).count == 2)
    try problems(root, "retained tail repair")
}

// Mechanism: one writer at a time.
check("05 a second writer is explicitly refused, then admitted after close") { root in
    let writer = try SegmentStore(root: root)
    do {
        _ = try SegmentStore(root: root.resolvingSymlinksInPath())
        throw CheckFailure(line: #line)
    } catch RecorderStoreError.writerBusy {}
    try writer.close(at: at(0))
    try writer.close(at: at(1))
    try seed(root)
    try clean(root)
}

check("05 concurrent calls on one writer produce a single increasing sequence") { root in
    let store = try SegmentStore(root: root)
    DispatchQueue.concurrentPerform(iterations: 32) { index in
        _ = try? store.append(kind: "window.changed", at: at(1), body: ["n": .int(Int64(index))])
    }
    try store.close(at: at(3))
    let all = try rows(root)
    try expect(all.compactMap { $0["id"] as? Int } == Array(1...32))
    try expect(Set(all.compactMap { $0["n"] as? Int }) == Set(0..<32))
    try clean(root)
}

// Mechanism: refusing files that others could read or replace.
check("06 private directories and files, broad modes refused without chmod") { root in
    try seed(root)
    let dir = root.appendingPathComponent(first)
    try expect(entries(root) == [first])
    try expect(entries(dir) == ["events.jsonl", "metadata.json"])
    for item in [root, dir, url(root), url(root, first, "metadata.json")] {
        let expected: mode_t = item == root || item == dir ? 0o700 : 0o600
        try mode(item, expected)
        try expect(chmod(item.path, expected | 0o044) == 0)
        try rejects { _ = try SegmentStore(root: root) }
        try mode(item, expected | 0o044)
        try expect(chmod(item.path, expected) == 0)
    }
    try clean(root)
}

#if DEBUG
check("06 synthetic stat with a different owner is refused by the root validation predicate") { _ in
    var info = stat()
    info.st_mode = S_IFDIR | 0o700
    info.st_uid = getuid()
    try PrivateFile.validate(info, directory: true)
    info.st_uid = getuid() &+ 1
    try rejects { try PrivateFile.validate(info, directory: true) }
}
#endif

check("06 a 0700 directory with an extended read ACL is refused") { root in
    try makeDir(root)
    var acl = acl_init(1)
    defer { if let acl { acl_free(UnsafeMutableRawPointer(acl)) } }
    var entry: acl_entry_t?
    guard acl_create_entry(&acl, &entry) == 0, let entry, let value = acl else {
        throw CheckFailure(line: #line)
    }
    var syntheticPrincipal = UUID().uuid
    try expect(acl_set_tag_type(entry, ACL_EXTENDED_ALLOW) == 0)
    try expect(acl_set_qualifier(entry, &syntheticPrincipal) == 0)
    try expect(acl_set_permset_mask_np(entry, UInt64(ACL_READ_DATA.rawValue)) == 0)
    try expect(acl_set_file(root.path, ACL_TYPE_EXTENDED, value) == 0)
    try mode(root, 0o700)
    try rejects { _ = try SegmentStore(root: root) }
    try expect(entries(root).isEmpty)
}

check("06 symlink roots, ancestors, segments, payloads and hard links are refused") { root in
    try seed(root)
    let link = root.deletingLastPathComponent().appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
    try rejects { _ = try SegmentStore(root: link) }
    try rejects { _ = try SegmentStore(root: link.appendingPathComponent("child")) }
    try expect(entries(root) == [first])
    try FileManager.default.removeItem(at: link)
    for item in [root.appendingPathComponent(first), url(root), url(root, first, "metadata.json")] {
        try FileManager.default.moveItem(at: item, to: link)
        try FileManager.default.createSymbolicLink(at: item, withDestinationURL: link)
        try rejects { _ = try SegmentStore(root: root) }
        try problems(root, "unsafe")
        try FileManager.default.removeItem(at: item)
        try FileManager.default.moveItem(at: link, to: item)
    }
    try FileManager.default.linkItem(at: url(root), to: link)
    try rejects { _ = try SegmentStore(root: root) }
    try FileManager.default.removeItem(at: link)
    try clean(root)
}

// Mechanism: refusing a folder that somebody else changed.
check("07 unknown root and segment entries block writes, preserving every byte") { root in
    try seed(root)
    let file = url(root)
    let original = try bytes(file)
    for dir in [root, root.appendingPathComponent(first)] {
        let other = dir.appendingPathComponent(marker)
        try write(Data(marker.utf8), other)
        try rejects { _ = try SegmentStore(root: root) }
        try problems(root, "unexpected")
        try expect(bytes(other) == Data(marker.utf8) && bytes(file) == original)
        try FileManager.default.removeItem(at: other)
    }
    let occupied = root.appendingPathComponent(second)
    try makeDir(occupied)
    try write(Data(marker.utf8), url(root, second))
    try rejects { _ = try SegmentStore(root: root) }
    try expect(bytes(url(root, second)) == Data(marker.utf8) && bytes(file) == original)
}

check("07 external changes after opening block replacement and new-segment collisions") { root in
    try seed(root)
    for file in [url(root), url(root, first, "metadata.json"), root.appendingPathComponent(second)] {
        let store = try SegmentStore(root: root)
        let original = try FileManager.default.fileExists(atPath: file.path) ? bytes(file) : nil
        try write(Data(marker.utf8), file)
        try rejects { try store.append(kind: "window.changed", at: at(original == nil ? 601 : 4), body: [:]) }
        try expect(bytes(file) == Data(marker.utf8))
        if let original { try write(original, file) } else { try FileManager.default.removeItem(at: file) }
    }
    try clean(root)
}

check("07 preflight rejects a conflicting segment before repairing any tail") { root in
    try seed(root)
    let old = try bytes(url(root)) + Data("{".utf8)
    try write(old, url(root))
    try makeDir(root.appendingPathComponent(second))
    try write(Data(marker.utf8), url(root, second, "metadata.json"))
    try problems(root, "damaged tail", "unexpected")
    try rejects { _ = try SegmentStore(root: root) }
    try expect(entries(root) == [first, second] && bytes(url(root)) == old)
    try expect(bytes(url(root, second, "metadata.json")) == Data(marker.utf8))
}

check("07 temporary directory aliases agree, ambiguous input paths are refused") { root in
    try seed(root)
    let other = URL(fileURLWithPath: "/private" + root.deletingLastPathComponent().path + "//./segments")
    var record = try meta(root)
    record["eventsPath"] = url(root).path
    try write(JSONSerialization.data(withJSONObject: record), url(root, first, "metadata.json"))
    let store = try SegmentStore(root: other)
    try store.append(kind: "window.changed", at: at(10), body: [:])
    try store.close(at: at(11))
    try clean(root)
    for suffix in ["%00", "%2Fchild", "?q=value", "#part", "/../other"] {
        guard let unsafe = URL(string: root.absoluteString + suffix) else { throw CheckFailure(line: #line) }
        try rejects { _ = try SegmentStore(root: unsafe) }
    }
    try expect(entries(root.deletingLastPathComponent()) == ["segments"])
}

// Spec: capture.md 排除
// Spec: product.md 承诺和目标
check("08 exactly six fields, real counts, suppression-only segment and all stop states") { root in
    var writer: SegmentStore? = try SegmentStore(root: root)
    try writer?.recordSuppressed(at: at(4))
    try writer?.recordSuppressed(at: at(5))
    let early = try meta(root)
    try expect(Set(early.keys) == six && early["endedAt"] is NSNull)
    try expect(early["eventCount"] as? Int == 0 && early["suppressedEventCount"] as? Int == 2)
    try expect(bytes(url(root)).isEmpty)
    try expect(early["id"] as? String == first && early["startedAt"] as? String == "2026-01-01T00:00:00Z")
    // URL.resolvingSymlinksInPath() can still return the /tmp alias on macOS.
    guard let resolved = realpath(url(root).path, nil) else { throw CheckFailure(line: #line) }
    defer { free(resolved) }
    try expect(early["eventsPath"] as? String == String(cString: resolved))
    writer = nil
    try expect(meta(root)["endedAt"] is NSNull)
    try clean(root)
    let next = try SegmentStore(root: root)
    try next.recordSuppressed(at: at(10))
    try next.append(kind: "session.started", at: at(600), body: [:])
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:10:00Z")
    try expect(meta(root)["suppressedEventCount"] as? Int == 3 && rows(root).isEmpty)
    try expect(meta(root, second)["endedAt"] is NSNull)
    try next.recordSuppressed(at: at(610))
    try next.close(at: at(620.99))
    let closed = try meta(root, second)
    try expect(Set(closed.keys) == six && closed["endedAt"] as? String == "2026-01-01T00:10:20Z")
    try expect(closed["eventCount"] as? Int == 1 && rows(root, second).count == 1)
    try expect(closed["suppressedEventCount"] as? Int == 1)
    try clean(root)
}

check("08 explicit stop is clamped to the last observation and segment boundary") { root in
    let store = try SegmentStore(root: root)
    try store.append(kind: "window.changed", at: at(15), body: [:])
    try store.recordSuppressed(at: at(21))
    try store.close(at: at(-60))
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:00:21Z")
    let next = try SegmentStore(root: root)
    try next.recordSuppressed(at: at(22))
    try next.close(at: at(4_000))
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:10:00Z")
    try clean(root)
}

// Mechanism: what the verifier refuses.
check("09 mismatched counts, types, paths, extra keys and invalid ends reject reopening") { root in
    try seed(root)
    let file = url(root, first, "metadata.json")
    let original = try meta(root)
    let invalid: [(String, Any)] = [
        ("eventCount", 0), ("eventCount", true), ("suppressedEventCount", -1),
        ("eventsPath", marker), ("endedAt", "2026-01-01T00:10:01Z"), ("id", marker), (marker, marker)
    ]
    for (key, value) in invalid {
        var changed = original
        changed[key] = value
        let data = try JSONSerialization.data(withJSONObject: changed)
        try write(data, file)
        try problems(root, key == "eventCount" && value as? Int == 0 ? "eventCount mismatch" : "invalid")
        try rejects { _ = try SegmentStore(root: root) }
        try expect(bytes(file) == data)
    }
}

check("09 malformed interior, out-of-range timestamp, ID regression and duplicate are all reported") { root in
    try seed(root, count: 3)
    let file = url(root)
    var events = try rows(root)
    events[0]["id"] = 9
    events[1]["timestamp"] = "2026-01-01T00:10:00Z"
    events[2]["id"] = 2
    var data = Data("not-json-\(marker)\n".utf8)
    for event in events { data += try JSONSerialization.data(withJSONObject: event) + Data([10]) }
    try write(data, file)
    try problems(root, "bad line", "outside segment", "id regression", "duplicate id")
    try rejects { _ = try SegmentStore(root: root) }
    try expect(bytes(file) == data)
}

check("09 cross-segment duplicate IDs are rejected independently of late arrival") { root in
    let writer = try SegmentStore(root: root)
    for t in [0.0, 600.0] { try writer.append(kind: "window.changed", at: at(t), body: [:]) }
    try writer.close(at: at(610))
    var last = try rows(root, second)[0]
    last["id"] = 1
    try write(JSONSerialization.data(withJSONObject: last) + Data([10]), url(root, second))
    try problems(root, "duplicate id")
    try rejects { _ = try SegmentStore(root: root) }
}

check("09 duplicate keys, trailing commas, booleans and fractional IDs are not accepted") { root in
    try seed(root)
    let file = url(root)
    for fragment in ["\"id\":1,\"id\":2", "\"id\":true", "\"id\":1.0", "\"id\":1,"] {
        let data = Data("{\"kind\":\"\(marker)\",\"timestamp\":\"2026-01-01T00:00:00Z\",\(fragment)}\n".utf8)
        try write(data, file)
        try problems(root, "line")
        try rejects { _ = try SegmentStore(root: root) }
        try expect(bytes(file) == data)
    }
}

// Spec: architecture.md 承诺
// Mechanism: the steps of publishing a file.
check("10 reopen without close after each write, suppression and rollover") { root in
    for index in 0..<12 {
        let time = at(Double(index * 150))
        var store: SegmentStore? = try SegmentStore(root: root)
        if index % 2 == 0 {
            try expect(try store?.append(kind: "window.changed", at: time, body: [:]) == Int64(index / 2 + 1))
        } else {
            try store?.recordSuppressed(at: time)
        }
        store = nil
        try clean(root)
    }
    let reopened = try SegmentStore(root: root)
    try reopened.close(at: at(1_800))
    for name in try entries(root) {
        try expect(rows(root, name).count == 2 && meta(root, name)["suppressedEventCount"] as? Int == 2)
    }
    try clean(root)
}

check("10 interrupted staging before or after publication is reported and never deleted") { root in
    try seed(root)
    let original = try bytes(url(root))
    let originalMetadata = try bytes(url(root, first, "metadata.json"))
    let committed = try SegmentStore(root: root)
    try committed.append(kind: "session.ended", at: at(12), body: [:])
    try committed.close(at: at(13))
    // Model each possible set of leftover files after mkdir, either write, swap or cleanup.
    func stage(_ id: Int, events: Data? = nil, metadata: Data? = nil) throws -> String {
        let name = ".mac-history-update.\(first).\(id).\(UUID().uuidString)"
        try makeDir(root.appendingPathComponent(name))
        if let events { try write(events, url(root, name)) }
        if let metadata { try write(metadata, url(root, name, "metadata.json")) }
        return name
    }
    let empty = try stage(3)
    let partial = try stage(4, events: Data(marker.utf8))
    let preparing = try stage(5, events: bytes(url(root)), metadata: Data("{".utf8))
    let after = try stage(2, events: original, metadata: originalMetadata)
    let cleanup = try stage(2, metadata: originalMetadata)
    try problems(root, "interrupted update")
    let store = try SegmentStore(root: root)
    try expect(store.recoveryNotices.count == 5)
    try expect(rows(root).count == 2 && meta(root)["eventCount"] as? Int == 2)
    try expect(try store.append(kind: "window.changed", at: at(22), body: [:]) == 6)
    try store.close(at: at(24))
    try expect(entries(root.appendingPathComponent(empty)).isEmpty)
    try expect(bytes(url(root, partial)) == Data(marker.utf8))
    try expect(bytes(url(root, preparing, "metadata.json")) == Data("{".utf8))
    try expect(bytes(url(root, after)) == original)
    try expect(bytes(url(root, cleanup, "metadata.json")) == originalMetadata)
    try expect(rows(root).count == 3 && meta(root)["eventCount"] as? Int == 3)
    try problems(root, "interrupted update")
}

check("10 large UTF-8 line remains byte-identical through cloning, suppression and reopen") { root in
    let text = String(repeating: "\t42 AXTextArea 中文 \\\" : ,} 🧪\n", count: 8192)
    let store = try SegmentStore(root: root)
    try store.append(kind: "window.changed", at: at(1),
                     body: ["ax": .object(["mode": .string("fullTree"), "text": .string(text)])])
    let initial = try bytes(url(root))
    try expect(initial.count > 262_144)
    try store.recordSuppressed(at: at(2))
    try store.close(at: at(5))
    let reopened = try SegmentStore(root: root)
    try expect(reopened.recoveryNotices.isEmpty)
    try reopened.append(kind: "session.ended", at: at(8), body: [:])
    try reopened.close(at: at(9))
    try expect(bytes(url(root)).starts(with: initial))
    try expect((rows(root)[0]["ax"] as? Object)?["text"] as? String == text)
    try clean(root)
}

// Mechanism: when an open segment is said to end.
check("11 published end at 599 survives suppression at 590, late row at 2, restart and close at 10") { root in
    let store = try SegmentStore(root: root)
    try store.recordSuppressed(at: at(590))
    try store.close(at: at(599))
    let end = "2026-01-01T00:09:59Z"
    try expect(meta(root)["endedAt"] as? String == end)
    var writer: SegmentStore? = try SegmentStore(root: root)
    try writer?.append(kind: "window.changed", at: at(2), body: [:])
    writer = nil
    try expect(meta(root)["endedAt"] as? String == end)
    try SegmentStore(root: root).close(at: at(10))
    var header = try meta(root)
    try expect(header["endedAt"] as? String == end && Set(header.keys) == six)
    try expect(header["suppressedEventCount"] as? Int == 1 && rows(root).count == 1)
    try clean(root)
    // Both replacement dates still cover the only visible event. The second also
    // covers the suppression. Only the independent time mark can catch both rollbacks.
    for replacement: Any in ["2026-01-01T00:00:10Z", "2026-01-01T00:09:55Z", NSNull()] {
        header["endedAt"] = replacement
        try write(JSONSerialization.data(withJSONObject: header), url(root, first, "metadata.json"))
        try problems(root, "time mark")
        try rejects { _ = try SegmentStore(root: root) }
    }
}

check("11 unclosed suppression floor survives two restarts and earlier observations") { root in
    var writer: SegmentStore? = try SegmentStore(root: root)
    try writer?.recordSuppressed(at: at(590))
    writer = nil
    try expect(meta(root)["endedAt"] is NSNull && bytes(url(root)).isEmpty)
    writer = try SegmentStore(root: root)
    try writer?.append(kind: "window.changed", at: at(2), body: [:])
    try writer?.recordSuppressed(at: at(1))
    writer = nil
    try expect(meta(root)["endedAt"] is NSNull)
    try clean(root)
    try SegmentStore(root: root).close(at: at(10))
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:09:50Z")
    try expect(meta(root)["suppressedEventCount"] as? Int == 2)
    try clean(root)
}

check("11 only later activity reopens a closed bucket and older buckets retain their end") { root in
    try seed(root)
    var writer: SegmentStore? = try SegmentStore(root: root)
    try writer?.recordSuppressed(at: at(8))
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:00:08Z")
    try writer?.recordSuppressed(at: at(280))
    try expect(meta(root)["endedAt"] is NSNull)
    writer = nil
    try SegmentStore(root: root).close(at: at(15))
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:04:40Z")
    let next = try SegmentStore(root: root)
    try next.append(kind: "window.changed", at: at(601), body: [:])
    try next.recordSuppressed(at: at(2))
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:04:40Z")
    try next.recordSuppressed(at: at(580))
    try next.close(at: at(602))
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:09:40Z")
    try clean(root)
}

check("11 tail repair preserves the latest observation even if that row is torn") { root in
    var writer: SegmentStore? = try SegmentStore(root: root)
    try writer?.append(kind: "window.changed", at: at(560), body: [:])
    writer = nil
    try write(Data("{".utf8), url(root))
    try SegmentStore(root: root).close(at: at(10))
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:09:20Z")
    try expect(bytes(url(root)).isEmpty)
    try problems(root, "retained tail repair")
}

check("11 suppression with no surviving time evidence warns but allows continued writing") { root in
    var writer: SegmentStore? = try SegmentStore(root: root)
    try writer?.recordSuppressed(at: at(350))
    writer = nil
    let dir = root.appendingPathComponent(first)
    try expect(removexattr(dir.path, "local.machistory.segment-time.v1", XATTR_NOFOLLOW) == 0)
    try FileManager.default.removeItem(at: url(root, first, "observed-through.json"))
    try warnings(root, "latest suppression time unavailable")
    try expect(meta(root)["endedAt"] is NSNull)
    let next = try SegmentStore(root: root)
    try expect(!next.openingWarnings.isEmpty && next.recoveryNotices.isEmpty)
    try next.recordSuppressed(at: at(401))
    try next.close(at: at(10))
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:06:41Z")
    try expect(meta(root)["suppressedEventCount"] as? Int == 2)
    try clean(root)
}

check("11 a closed pair without a time mark uses its visible end and says so") { root in
    try seed(root)
    let dir = root.appendingPathComponent(first)
    try expect(removexattr(dir.path, "local.machistory.segment-time.v1", XATTR_NOFOLLOW) == 0)
    try warnings(root, "historical end based on metadata alone")
    let writer = try SegmentStore(root: root)
    try expect(!writer.openingWarnings.isEmpty && writer.recoveryNotices.isEmpty)
    try writer.append(kind: "window.changed", at: at(2), body: [:])
    try writer.close(at: at(3))
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:00:08Z")
    try clean(root)
}

check("11 a time mark changed outside the writer blocks publication and verification") { root in
    try seed(root)
    let original = try bytes(url(root, first, "metadata.json"))
    let writer = try SegmentStore(root: root)
    let dir = root.appendingPathComponent(first)
    let altered = Data("C2026-01-01T00:00:07Z".utf8)
    let result = altered.withUnsafeBytes {
        setxattr(dir.path, "local.machistory.segment-time.v1", $0.baseAddress, $0.count, 0, XATTR_REPLACE | XATTR_NOFOLLOW)
    }
    try expect(result == 0)
    let failure = try writeFailure { try writer.recordSuppressed(at: at(15)) }
    try expect(failure.writeOutcome == .notWritten)
    try expect(bytes(url(root, first, "metadata.json")) == original)
    try problems(root, "time mark")
    try rejects { _ = try SegmentStore(root: root) }
}

/// Helper
func writeFailure(_ operation: () throws -> Void, line: UInt = #line) throws -> RecorderStoreError {
    do { try operation() } catch let failure as RecorderStoreError { return failure }
    throw CheckFailure(line: line)
}

// Mechanism: what a writer learns about a write that failed.
check("12 invalid input is not written and ID queries refuse changed or closed storage") { root in
    let writer = try SegmentStore(root: root)
    let failure = try writeFailure { try writer.append(kind: "", at: at(1), body: [:]) }
    try expect(failure.writeOutcome == .notWritten && failure.eventID == nil)
    let id = try writer.append(kind: "session.started", at: at(1), body: [:])
    try expect(id == 1 && writer.containsEvent(id: id))
    try writer.close(at: at(10))
    try rejects { _ = try writer.containsEvent(id: id) }
    let reopened = try SegmentStore(root: root)
    try expect(reopened.containsEvent(id: id))
    try expect(!reopened.containsEvent(id: id + 1))
    try write(Data("{".utf8), url(root))
    try rejects { _ = try reopened.containsEvent(id: id) }
}

#if DEBUG
check("12 EIO before exchange is not written, a reserved ID never counts as a row") { root in
    try seed(root)
    let writer = try SegmentStore(root: root)
    writer.testFailure = .beforeRename
    let failure = try writeFailure { try writer.append(kind: "window.changed", at: at(10), body: [:]) }
    try expect(failure.writeOutcome == .notWritten && failure.eventID == 2)
    let reopened = try SegmentStore(root: root)
    try expect(!reopened.containsEvent(id: 2))
    try expect(try reopened.append(kind: "window.changed", at: at(10), body: [:]) == 3)
    try expect(!reopened.containsEvent(id: 2) && reopened.containsEvent(id: 3))
    try reopened.close(at: at(11))
    try expect(rows(root).compactMap { $0["id"] as? Int } == [1, 3])
}

check("12 post-exchange fsync EIO is uncertain, lookup prevents retry without body deduplication") { root in
    try seed(root)
    let body: [String: JSONValue] = ["window": .object(["title": .string(marker)])]
    let writer = try SegmentStore(root: root)
    writer.testFailure = .rootSync
    let failure = try writeFailure { try writer.append(kind: "window.changed", at: at(10), body: body) }
    guard case .writeFailed(.uncertain, let id?, .io(EIO)) = failure else { throw CheckFailure(line: #line) }
    try expect(failure.writeOutcome == .uncertain && failure.eventID == 2 && id == 2)
    try expect(!failure.localizedDescription.contains(marker))
    try rejects { _ = try writer.containsEvent(id: id) }
    let reopened = try SegmentStore(root: root)
    if try !reopened.containsEvent(id: id) {
        try reopened.append(kind: "window.changed", at: at(10), body: body)
    }
    try expect(rows(root).compactMap { $0["id"] as? Int } == [1, 2])
    // A deliberate, byte-identical action in the same second is a distinct event.
    try expect(try reopened.append(kind: "window.changed", at: at(10), body: body) == 3)
    try reopened.close(at: at(11))
    try expect(rows(root).compactMap { $0["id"] as? Int } == [1, 2, 3])
    try problems(root, "interrupted update")
}

check("12 uncertain exchange reverted on disk, only a confirmed absence permits retry") { root in
    try seed(root)
    let writer = try SegmentStore(root: root)
    writer.testFailure = .rootSync
    let failure = try writeFailure { try writer.append(kind: "window.changed", at: at(10), body: [:]) }
    guard failure.writeOutcome == .uncertain, let id = failure.eventID,
          let stage = try entries(root).first(where: { $0.hasPrefix(".mac-history-update.") }) else {
        throw CheckFailure(line: #line)
    }
    // Simulate loss of the unsynced swap. The candidate row is still readable in
    // the staged pair but is absent from the restored canonical directory.
    let canonical = root.appendingPathComponent(first)
    let staged = root.appendingPathComponent(stage)
    try expect(renamex_np(canonical.path, staged.path, UInt32(RENAME_SWAP)) == 0)
    try expect(rows(root, stage).last?["id"] as? Int64 == id)
    let reopened = try SegmentStore(root: root)
    try expect(!reopened.containsEvent(id: id))
    let retry = try reopened.append(kind: "window.changed", at: at(10), body: [:])
    try expect(retry > id && reopened.containsEvent(id: retry) && !reopened.containsEvent(id: id))
    try reopened.close(at: at(11))
    try expect(rows(root).compactMap { $0["id"] as? Int64 } == [1, retry])
}

check("12 cleanup EIO after sync is written and the assigned ID is recoverable") { root in
    try seed(root)
    let writer = try SegmentStore(root: root)
    writer.testFailure = .cleanup
    let failure = try writeFailure { try writer.append(kind: "window.changed", at: at(10), body: [:]) }
    try expect(failure.writeOutcome == .written && failure.eventID == 2)
    let reopened = try SegmentStore(root: root)
    try expect(reopened.containsEvent(id: 2) && rows(root).count == 2)
    try reopened.close(at: at(11))
}

check("12 first publication can be resolved without a displaced directory") { root in
    let writer = try SegmentStore(root: root)
    writer.testFailure = .rootSync
    let failure = try writeFailure { try writer.append(kind: "session.started", at: at(1), body: [:]) }
    try expect(failure.writeOutcome == .uncertain && failure.eventID == 1)
    let reopened = try SegmentStore(root: root)
    try expect(reopened.containsEvent(id: 1) && reopened.recoveryNotices.isEmpty)
    try reopened.close(at: at(2))
    try clean(root)
}

check("12 a rollover failure never reports the next event as published") { root in
    let writer = try SegmentStore(root: root)
    try writer.append(kind: "session.started", at: at(1), body: [:])
    writer.testFailure = .rootSync
    let failure = try writeFailure { try writer.append(kind: "window.changed", at: at(600), body: [:]) }
    try expect(failure.writeOutcome == .notWritten && failure.eventID == nil)
    let reopened = try SegmentStore(root: root)
    try expect(reopened.containsEvent(id: 1) && !reopened.containsEvent(id: 2))
    try expect(try reopened.append(kind: "window.changed", at: at(600), body: [:]) == 2)
    try reopened.close(at: at(605))
    try expect(rows(root, second).count == 1)
}

check("12 suppression and close failures carry an outcome without an event ID") { root in
    let writer = try SegmentStore(root: root)
    writer.testFailure = .rootSync
    let firstError = try writeFailure { try writer.recordSuppressed(at: at(590)) }
    try expect(firstError.writeOutcome == .uncertain && firstError.eventID == nil)
    let reopened = try SegmentStore(root: root)
    reopened.testFailure = .cleanup
    let stopError = try writeFailure { try reopened.close(at: at(10)) }
    try expect(stopError.writeOutcome == .written && stopError.eventID == nil)
    try expect(meta(root)["suppressedEventCount"] as? Int == 1 && bytes(url(root)).isEmpty)
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:09:50Z")
}
#endif

// Mechanism: a store that was moved or copied.
check("13 moved archive verifies and resumes using the sibling file even if the old path exists") { root in
    let writer = try SegmentStore(root: root)
    try writer.append(kind: "session.started", at: at(1), body: [:])
    try writer.append(kind: "window.changed", at: at(605), body: [:])
    try writer.close(at: at(610))
    let moved = root.deletingLastPathComponent().appendingPathComponent("moved archive")
    try FileManager.default.moveItem(at: root, to: moved)
    // Make the old absolute location misleading. No read or write should follow it.
    try makeDir(root)
    try makeDir(root.appendingPathComponent(first))
    try write(Data(marker.utf8), url(root))
    let oldHeader = try bytes(url(moved, first, "metadata.json"))
    try clean(moved)
    let next = try SegmentStore(root: moved)
    try expect(next.containsEvent(id: 2))
    try expect(try next.append(kind: "window.changed", at: at(620), body: [:]) == 3)
    try next.close(at: at(625))
    try expect(bytes(url(moved, first, "metadata.json")) == oldHeader)
    try expect(rows(moved, second).compactMap { $0["id"] as? Int } == [2, 3])
    try expect(bytes(url(root)) == Data(marker.utf8))
    try clean(moved)
}

check("13 two ordinary-file copies preserve closed and open suppression floors without xattrs") { root in
    let writer = try SegmentStore(root: root)
    try writer.recordSuppressed(at: at(590))
    try writer.close(at: at(599))
    var active: SegmentStore? = try SegmentStore(root: root)
    try active?.append(kind: "window.changed", at: at(2), body: [:])
    try active?.recordSuppressed(at: at(1_190))
    active = nil
    try expect(entries(root.appendingPathComponent(first)) == ["metadata.json", "events.jsonl"])
    try mode(url(root, second, "observed-through.json"), 0o600)
    let copy = root.deletingLastPathComponent().appendingPathComponent("copy")
    try copyOrdinaryFiles(root, to: copy)
    try clean(copy)
    active = try SegmentStore(root: copy)
    try expect(try active?.append(kind: "window.changed", at: at(3), body: [:]) == 2)
    try active?.recordSuppressed(at: at(601))
    active = nil
    let restored = root.deletingLastPathComponent().appendingPathComponent("restored")
    try copyOrdinaryFiles(copy, to: restored)
    try clean(restored)
    try SegmentStore(root: restored).close(at: at(610))
    try expect(meta(restored)["endedAt"] as? String == "2026-01-01T00:09:59Z")
    try expect(meta(restored, second)["endedAt"] as? String == "2026-01-01T00:19:50Z")
    try expect(meta(restored, second)["suppressedEventCount"] as? Int == 2)
    for name in [first, second] {
        try expect(entries(restored.appendingPathComponent(name)) == ["metadata.json", "events.jsonl"])
        try expect(Set(meta(restored, name).keys) == six)
    }
    try expect(meta(root, second)["endedAt"] is NSNull && rows(root).count == 1)
    try clean(restored)
}

check("13 an open segment that only has its xattr keeps its floor when copied to ordinary files") { root in
    var writer: SegmentStore? = try SegmentStore(root: root)
    try writer?.recordSuppressed(at: at(550))
    writer = nil
    try FileManager.default.removeItem(at: url(root, first, "observed-through.json"))
    try clean(root)
    writer = try SegmentStore(root: root)
    try writer?.append(kind: "window.changed", at: at(1), body: [:])
    writer = nil
    let copy = root.deletingLastPathComponent().appendingPathComponent("portable")
    try copyOrdinaryFiles(root, to: copy)
    try SegmentStore(root: copy).close(at: at(2))
    try expect(meta(copy)["endedAt"] as? String == "2026-01-01T00:09:10Z")
    try clean(copy)
}

check("13 observation file is protected against links, broad modes and external changes") { root in
    var writer: SegmentStore? = try SegmentStore(root: root)
    try writer?.append(kind: "window.changed", at: at(300), body: [:])
    writer = nil
    let file = url(root, first, "observed-through.json")
    let elsewhere = root.deletingLastPathComponent().appendingPathComponent("elsewhere")
    try expect(chmod(file.path, 0o640) == 0)
    try rejects { _ = try SegmentStore(root: root) }
    try expect(chmod(file.path, 0o600) == 0)
    try FileManager.default.moveItem(at: file, to: elsewhere)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: elsewhere)
    try problems(root, "unsafe")
    try rejects { _ = try SegmentStore(root: root) }
    try FileManager.default.removeItem(at: file)
    try FileManager.default.moveItem(at: elsewhere, to: file)
    let reopened = try SegmentStore(root: root)
    let altered = try JSONSerialization.data(withJSONObject: ["observedThrough": "2026-01-01T00:00:01Z"])
    try write(altered, file)
    try rejects { try reopened.recordSuppressed(at: at(400)) }
    try expect(bytes(file) == altered)
    try problems(root, "conflicting observation time")
    try rejects { _ = try SegmentStore(root: root) }
}

// Spec: runtime.md 更新
check("14 historical six-field metadata with foreign path and mid-bucket start verify read-only and resume") { root in
    try historical(root, extra: ["endedAt": "2026-01-01T00:08:00Z", "eventCount": 1, "suppressedEventCount": 2])
    let header = try bytes(url(root, first, "metadata.json"))
    let original = try bytes(url(root))
    try warnings(root, "historical end based on metadata alone")
    try expect(bytes(url(root, first, "metadata.json")) == header && bytes(url(root)) == original)
    let writer = try SegmentStore(root: root)
    try expect(try writer.append(kind: "window.changed", at: at(10), body: [:]) == 43)
    try writer.close(at: at(80))
    let changed = try meta(root)
    try expect(changed["startedAt"] as? String == "2026-01-01T00:02:00Z")
    try expect(changed["endedAt"] as? String == "2026-01-01T00:08:00Z")
    try expect(changed["suppressedEventCount"] as? Int == 2 && changed["eventCount"] as? Int == 2)
    try expect(bytes(url(root)).starts(with: original))
    try clean(root)
}

check("14 historical unfinalized three-field metadata reports unknowns and stays intact on rollover") { root in
    try historical(root, extra: [:])
    let header = try bytes(url(root, first, "metadata.json"))
    let original = try bytes(url(root))
    try warnings(root, "eventCount unreported", "suppressedEventCount unknown", "endedAt not reported")
    let writer = try SegmentStore(root: root)
    try expect(writer.containsEvent(id: 42))
    do {
        try writer.recordSuppressed(at: at(180))
        throw CheckFailure(line: #line)
    } catch RecorderStoreError.unknownSuppressionCount {}
    try expect(try writer.append(kind: "window.changed", at: at(601), body: [:]) == 43)
    try writer.close(at: at(610))
    try expect(bytes(url(root, first, "metadata.json")) == header && bytes(url(root)) == original)
    try warnings(root, "suppressedEventCount unknown")
}

check("14 an omitted end with known counts can be finalized using the latest row") { root in
    try historical(root, extra: ["eventCount": 1, "suppressedEventCount": 0])
    try warnings(root, "endedAt not reported")
    try SegmentStore(root: root).close(at: at(1))
    try expect(meta(root)["endedAt"] as? String == "2026-01-01T00:02:05Z")
    try expect(Set(meta(root).keys) == six)
    try clean(root)
}

check("14 unknown evidence never hides a real row-count or end-time contradiction") { root in
    try historical(root, extra: ["eventCount": 4])
    let result = try SegmentVerifier.verify(root: root)
    try expect(!result.ok && result.warnings.contains { $0.contains("suppressedEventCount unknown") })
    try problems(root, "eventCount mismatch")
    try rejects { _ = try SegmentStore(root: root) }
    var changed = try meta(root)
    changed["eventCount"] = 1
    changed["endedAt"] = "2026-01-01T00:01:00Z"
    try write(JSONSerialization.data(withJSONObject: changed), url(root, first, "metadata.json"))
    try problems(root, "invalid endedAt")
    try rejects { _ = try SegmentStore(root: root) }
}

scanChecks()
#if DEBUG
resourceChecks()
#endif
snapshotChecks()
boundaryChecks()
replayChecks()
let (passed, failed) = totals.withLock { $0 }
print("recorder-store-checks \(passed) passed, \(failed) failed")
if failed != 0 { exit(1) }
