import CryptoKit
import Foundation

/// How the files of a session are read, for whoever reads them: the queries,
/// the window and the deletion.
enum Records {
    static func map(_ file: URL) -> Data? {
        // The same refusals as for every other private file.
        guard (try? PrivateFile.handle(file).close()) != nil else { return nil }
        return try? Data(contentsOf: file, options: .alwaysMapped)
    }

    /// A folder of its own, not a link to one somewhere else.
    static func isFolder(_ place: URL) -> Bool {
        var info = stat()
        return lstat(place.path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
    }

    static func each<T>(_ files: [URL], _ look: (Int, Data) -> T) -> [T?] {
        var found = [T?](repeating: nil, count: files.count)
        found.withUnsafeMutableBufferPointer { found in
            nonisolated(unsafe) let found = found, look = look
            DispatchQueue.concurrentPerform(iterations: files.count) { index in found[index] = map(files[index]).map { look(index, $0) } }
        }
        return found
    }

    static func row(_ line: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] }

    // Row references are computed for every visible hit. Format each possible
    // byte once, keeping the exact lowercase, zero-padded representation.
    private static let hex = (0...255).map { String(format: "%02x", $0) }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { hex[Int($0)] }.joined() }
}

/// Every line with its own end, so that joining them gives the same bytes.
struct Rows: Sequence, IteratorProtocol {
    private var rest: Data
    init(_ data: Data) { rest = data }
    mutating func next() -> Data? {
        guard !rest.isEmpty else { return nil }
        let length = rest.withUnsafeBytes { raw in memchr(raw.baseAddress!, 10, raw.count).map { UnsafeRawPointer($0) - raw.baseAddress! + 1 } ?? raw.count }
        let end = rest.startIndex + length
        defer { rest = rest[end...] }
        return rest[..<end]
    }
}

/// In microseconds since 1970, as records can be told apart.
struct Limits: Sendable {
    let from, to: Int64
    init(_ span: Range<Date>) { (from, to) = (Self.micros(span.lowerBound), Self.micros(span.upperBound)) }
    static func micros(_ date: Date) -> Int64 { Int64((min(max(date.timeIntervalSince1970, -1e11), 1e12) * 1_000_000).rounded()) }
    static func date(_ micros: Int64) -> Date { Date(timeIntervalSince1970: Double(micros) / 1_000_000) }

    // UTC seconds written by this app, from 1970 through four-digit years.
    // ISO8601FormatStyle avoids creating a formatter for every timestamp.
    static func utc(_ time: Date) -> String? {
        let seconds = time.timeIntervalSince1970
        guard (0..<253_402_300_800).contains(seconds), seconds.rounded() == seconds else { return nil }
        return time.formatted(.iso8601)
    }

    /// The very same moment for whoever reads it back. Milliseconds are enough
    /// for most of them.
    static func text(_ micros: Int64, _ zone: TimeZone, whole: Bool = false) -> String {
        let part = ((micros % 1_000_000) + 1_000_000) % 1_000_000
        let time = date(micros - part), text: String
        if zone == .gmt, let stamp = utc(time) {
            text = stamp
        } else {
            let format = ISO8601DateFormatter()
            format.timeZone = zone
            text = format.string(from: time)
        }
        guard !whole else { return text }
        let digits = part % 1000 == 0 ? String(format: ".%03d", part / 1000) : String(format: ".%06d", part)
        return text.prefix(19) + digits + text.dropFirst(19)
    }
}

/// From when to when a row was observed. Read from the text of its line,
/// since every row of every session is looked at.
struct Seen {
    var from: Int64, to: Int64

    /// The last reading of a row belongs to it.
    func meets(_ limits: Limits) -> Bool { from < limits.to && to >= limits.from }
    func reachesOut(_ limits: Limits) -> Bool { from < limits.from || to >= limits.to }

    /// The names cannot occur inside a text, where quotes are escaped.
    private static let observed = Array(#""observed":{"#.utf8), at = Array(#""at":""#.utf8), tick = Array(#""tick":"#.utf8), until = Array(#""until":"#.utf8)
    private static let stamps = [Array(#""timestamp":""#.utf8), Array(#""updatedAt":""#.utf8)]

    init?(_ line: Data) {
        let quick = line.withUnsafeBytes { raw -> Seen? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let all = UnsafeBufferPointer(start: base, count: raw.count)
            if let start = Self.find(Self.observed, all) {
                let rest = all[start...], part = UnsafeBufferPointer(rebasing: rest.prefix { $0 != 125 })
                guard let from = Self.find(Self.at, part).flatMap({ Self.time(part, $0) }) else { return nil }
                guard let until = Self.find(Self.until, part).flatMap({ Self.number(part, $0) }),
                      let tick = Self.find(Self.tick, part).flatMap({ Self.number(part, $0) }) else { return Seen(from: from, to: from) }
                return Seen(from: from, to: from + min(max(until - tick, 0), 86_400_000_000))
            }
            return Self.stamps.lazy.compactMap { Self.find($0, all) }.first.flatMap { Self.time(all, $0) }.map { Seen(from: $0, to: $0) }
        }
        // Written with other spaces, or not a row at all.
        guard let seen = quick ?? Self.slow(line) else { return nil }
        self = seen
    }

    /// The reading that goes with it. Not every row has one.
    static func tick(_ line: Data) -> Int64? {
        line.withUnsafeBytes { raw in
            let all = raw.bindMemory(to: UInt8.self)
            guard let start = find(observed, all) else {
                // Written with other spaces, or it has none.
                guard find(Array(#""observed""#.utf8), all) != nil else { return nil }
                return Records.row(line).flatMap { ($0["observed"] as? [String: Any])?["tick"] as? Int64 }
            }
            let part = UnsafeBufferPointer(rebasing: all[start...].prefix { $0 != 125 })
            return find(tick, part).flatMap { number(part, $0) }
        }
    }

    private init(from: Int64, to: Int64) { (self.from, self.to) = (from, to) }

    private static func slow(_ line: Data) -> Seen? {
        guard let row = Records.row(line) else { return nil }
        func time(_ value: Any?) -> Int64? { (value as? String).flatMap { text in Array(text.utf8).withUnsafeBufferPointer { Self.time($0, 0) } } }
        guard let seen = row["observed"] as? [String: Any], let from = time(seen["at"]) else { return (time(row["timestamp"]) ?? time(row["updatedAt"])).map { Seen(from: $0, to: $0) } }
        let length = (seen["until"] as? Int).flatMap { until in (seen["tick"] as? Int).map { until - $0 } } ?? 0
        return Seen(from: from, to: from + Int64(min(max(length, 0), 86_400_000_000)))
    }

    /// Where the text goes on after that name. It is near the end of a row,
    /// behind the long texts.
    private static func find(_ name: [UInt8], _ text: UnsafeBufferPointer<UInt8>) -> Int? {
        guard let base = text.baseAddress else { return nil }
        let tail = min(text.count, 1024)
        guard let hit = memmem(base + (text.count - tail), tail, name, name.count) ?? memmem(base, text.count, name, name.count) else { return nil }
        return hit.assumingMemoryBound(to: UInt8.self) - UnsafeMutablePointer(mutating: base) + name.count
    }

    private static func number(_ text: UnsafeBufferPointer<UInt8>, _ start: Int) -> Int64? {
        Int64(String(decoding: text[start...].prefix { (48...57).contains($0) }, as: UTF8.self))
    }

    /// `2026-01-01T10:01:01Z`, with or without three digits of a second.
    private static func time(_ text: UnsafeBufferPointer<UInt8>, _ start: Int) -> Int64? {
        guard text.count >= start + 20 else { return nil }
        func number(_ at: Int, _ count: Int) -> Int64? {
            var value: Int64 = 0
            for index in start + at ..< start + at + count {
                guard (48...57).contains(text[index]) else { return nil }
                value = value * 10 + Int64(text[index] - 48)
            }
            return value
        }
        guard text[start + 4] == 45, text[start + 7] == 45, text[start + 10] == 84, text[start + 13] == 58, text[start + 16] == 58,
              let year = number(0, 4), let month = number(5, 2), (1...12).contains(month), let day = number(8, 2), (1...31).contains(day),
              let hour = number(11, 2), hour < 24, let minute = number(14, 2), minute < 60, let second = number(17, 2), second < 61 else { return nil }
        var fraction: Int64 = 0
        if text[start + 19] == 46 {
            guard text.count >= start + 24, text[start + 23] == 90, let value = number(20, 3) else { return nil }
            fraction = value
        } else if text[start + 19] != 90 { return nil }
        // Days since 1970 in a calendar whose years begin in March.
        let shifted = month <= 2 ? year - 1 : year, era = shifted / 400, inEra = shifted - era * 400
        let inYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let days = era * 146_097 + inEra * 365 + inEra / 4 - inEra / 100 + inYear - 719_468
        return ((days * 86_400 + hour * 3600 + minute * 60 + second) * 1000 + fraction) * 1000
    }
}
