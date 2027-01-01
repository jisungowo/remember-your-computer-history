import Darwin
import Foundation
#if DEBUG
@testable import RecorderStore
#else
import RecorderStore
#endif

// Invoke each measurement in a fresh process: --benchmark month open, etc.
// The private fixture is built before timing. The file cache is not flushed.
/// Spec: product.md 承诺和目标
func benchmark(root: URL, arguments: [String]) throws {
    var operations = ["open", "verify", "append"]
    #if DEBUG
    operations.append("copy")
    #endif
    guard arguments.count == 2, operations.contains(arguments[1]) else {
        throw CheckFailure(line: #line)
    }
    let segments: Int, rows: Int, payload: Int
    switch arguments[0] {
    case "day": (segments, rows, payload) = (144, 8, 192)
    case "month": (segments, rows, payload) = (30 * 144, 8, 192)
    case "year": (segments, rows, payload) = (365 * 144, 8, 192)
    // A second distribution: fewer active buckets, many more events per bucket.
    case "busy-month": (segments, rows, payload) = (30 * 26, 140, 192)
    case "busy-year": (segments, rows, payload) = (365 * 26, 140, 192)
    case "small": (segments, rows, payload) = (1, 8, 192)
    case "large": (segments, rows, payload) = (1, 32_768, 4096)
    default: throw CheckFailure(line: #line)
    }
    try makeDir(root)
    let perDay = arguments[0].hasPrefix("busy-") ? 26 : 144
    func bucket(_ index: Int) -> Int { ((index / perDay) * 144 + index % perDay) * 600 }
    let iso = ISO8601DateFormatter()
    let text = String(repeating: "s", count: payload)
    var size = 0
    for n in 0..<segments {
        try autoreleasepool {
            let base = bucket(n)
            let start = iso.string(from: at(Double(base)))
            let end = iso.string(from: at(Double(base + 600)))
            let name = start.replacingOccurrences(of: ":", with: "-")
            let folder = root.appendingPathComponent(name)
            try makeDir(folder)
            let active = ["append", "copy"].contains(arguments[1]) && n == segments - 1
            let header: Object = ["id": name, "startedAt": start, "endedAt": active ? NSNull() : end as Any,
                                  "eventsPath": "/synthetic/\(name)/events.jsonl",
                                  "eventCount": rows, "suppressedEventCount": 0]
            try write(JSONSerialization.data(withJSONObject: header), url(root, name, "metadata.json"))
            let latest = iso.string(from: at(Double(base + min(rows - 1, 599))))
            if active {
                try write(JSONSerialization.data(withJSONObject: ["observedThrough": latest]),
                          url(root, name, "observed-through.json"))
            }
            let mark = Data((active ? "O\(latest)" : "C\(end)").utf8)
            try mark.withUnsafeBytes {
                let result = setxattr(folder.path, "local.machistory.segment-time.v1", $0.baseAddress, $0.count, 0, XATTR_CREATE)
                try expect(result == 0 || errno == ENOTSUP)
            }
            let file = url(root, name)
            try write(Data(), file)
            let output = try FileHandle(forWritingTo: file)
            let suffix = ",\"kind\":\"window.changed\",\"ax\":{\"mode\":\"fullTree\",\"text\":\"\(text)\"}}\n"
            var block = Data()
            for j in 0..<rows {
                let stamp = iso.string(from: at(Double(base + j % 600)))
                block.append(contentsOf: "{\"id\":\(n * rows + j + 1),\"timestamp\":\"\(stamp)\"\(suffix)".utf8)
                if block.count >= 262_144 || j == rows - 1 {
                    try output.write(contentsOf: block)
                    size += block.count
                    block.removeAll(keepingCapacity: true)
                }
            }
            try output.close()
        }
    }
    func rss() -> Double {
        var usage = rusage()
        precondition(getrusage(RUSAGE_SELF, &usage) == 0)
        return Double(usage.ru_maxrss) / 1_048_576
    }
    func elapsed(_ start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }
    let setup = rss()
    print("BENCH \(arguments[0]) \(arguments[1]) segments=\(segments) rows=\(rows * segments) eventsBytes=\(size)" +
          String(format: " setupPeakMiB=%.1f", setup))
    fflush(stdout)
    let start = DispatchTime.now().uptimeNanoseconds
    if arguments[1] == "verify" {
        let report = try SegmentVerifier.verify(root: root)
        print(String(format: "verify ms=%.2f peakMiB=%.1f", elapsed(start), rss()))
        try expect(report.ok)
        return
    }
    let store = try SegmentStore(root: root)
    print(String(format: "open ms=%.2f peakMiB=%.1f", elapsed(start), rss()))
    try expect(store.recoveryNotices.isEmpty)
    let when = at(Double(bucket(segments - 1) + 599))
    var id = Int64(segments * rows)
    if arguments[1] == "open" {
        // Untimed: check that even the last ID was observed.
        try expect(try store.append(kind: "window.changed", at: when, body: [:]) == id + 1)
        return
    }
    let copy = arguments[1] == "copy"
    #if DEBUG
    if copy { store.inject(cloneError: ENOTSUP) }
    #endif
    for bytes in copy ? [4096] : [192, 4096, 1_048_576] {
        let body: [String: JSONValue] = ["ax": .object(["mode": .string("fullTree"),
                                                       "text": .string(String(repeating: "x", count: bytes))])]
        var times = [Double]()
        for _ in 0..<(copy ? 3 : 40) {
            try autoreleasepool {
                let t = DispatchTime.now().uptimeNanoseconds
                let next = try store.append(kind: "window.changed", at: when, body: body)
                times.append(elapsed(t))
                try expect(next == id + 1)
                id = next
            }
        }
        if copy {
            for ms in times { print(String(format: "copy append ms=%.2f", ms)) }
            print(String(format: "copy peakMiB=%.1f", rss()))
        } else {
            times.sort()
            print("append payload=\(bytes) n=40" +
                  String(format: " p50ms=%.3f p95ms=%.3f maxMs=%.3f", times[19], times[37], times[39]))
        }
    }
    try store.close(at: when)
    try clean(root)
}
