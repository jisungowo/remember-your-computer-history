import Foundation

public indirect enum JSONValue: Equatable, Sendable {
    case string(String), int(Int64), double(Double), bool(Bool), null
    case array([JSONValue]), object([String: JSONValue])

    fileprivate func value(depth: Int = 0) throws -> Any {
        guard depth < 128 else { throw RecorderStoreError.invalidEvent }
        switch self {
        case .string(let s): return s
        case .int(let n): return n
        case .double(let n):
            guard n.isFinite else { throw RecorderStoreError.invalidEvent }
            return n
        case .bool(let b): return b
        case .null: return NSNull()
        case .array(let elements): return try elements.map { try $0.value(depth: depth + 1) }
        case .object(let object): return try object.mapValues { try $0.value(depth: depth + 1) }
        }
    }
}

public protocol EventSink: AnyObject {
    @discardableResult
    func append(kind: String, at time: Date, body: [String: JSONValue]) throws -> Int64
    func recordSuppressed(at time: Date) throws
}

/// Outcome of the requested write, even when maintenance of a different segment failed.
public enum StoreWriteOutcome: Equatable, Sendable {
    case notWritten, written, uncertain
}

/// Errors are deliberately independent of absolute paths, caller-supplied keys and event data.
public enum RecorderStoreError: Error, LocalizedError {
    case writerBusy, closed, invalidEvent, invalidTime, idExhausted
    case unsafePath, inconsistentStore, changedOnDisk, unknownSuppressionCount, io(Int32)
    indirect case writeFailed(outcome: StoreWriteOutcome, eventID: Int64?, cause: RecorderStoreError)

    /// For append/recordSuppressed/close. A normal return means .written. On .uncertain,
    /// reopen and check containsEvent(id:) before retrying an append.
    public var writeOutcome: StoreWriteOutcome {
        if case .writeFailed(let outcome, _, _) = self { return outcome }
        return .notWritten
    }

    /// Candidate ID of the attempted append. Validation and non-event writes have no ID.
    public var eventID: Int64? {
        if case .writeFailed(_, let id, _) = self { return id }
        return nil
    }

    public var errorDescription: String? {
        switch self {
        case .writerBusy: return "The segment directory already has a writer."
        case .closed: return "The segment store is closed."
        case .invalidEvent: return "Invalid event kind, reserved key or JSON value."
        case .invalidTime: return "Timestamp is outside the supported UTC range."
        case .idExhausted: return "The store counter would overflow."
        case .unsafePath: return "Unsafe path, owner, permissions or file type."
        case .inconsistentStore: return "Inconsistent segments. Run the segment verifier."
        case .changedOnDisk: return "The segment directory changed outside this writer."
        case .unknownSuppressionCount: return "Cannot overwrite an unknown historical suppression count."
        case .io(ENOSPC): return "No space left on the storage volume (ENOSPC)."
        case .io(EDQUOT): return "Storage quota exceeded (EDQUOT)."
        case .io(EROFS): return "The storage volume is read-only (EROFS)."
        case .io(ENOTSUP), .io(EOPNOTSUPP), .io(ENOSYS):
            return "The volume does not support a required operation. Atomic directory publication is required."
        case .io(let code): return "Segment I/O failed (errno \(code))."
        case .writeFailed(let outcome, let id, let cause):
            let subject = id.map { "Event \($0)" } ?? "Segment update"
            let detail = cause.errorDescription ?? "Store failure."
            switch outcome {
            case .notWritten: return "\(subject) was not written. \(detail)"
            case .written: return "\(subject) was written. Do not retry. \(detail)"
            case .uncertain: return "\(subject) has an uncertain outcome. Reopen and check before retrying. \(detail)"
            }
        }
    }
}

enum UTC {
    static let length: Int64 = 600
    // Both endpoints must be representable with a four-digit year.
    private static let supported: Range<Int64> = -62_135_596_800 ..< 253_402_300_200
    private static let iso = Date.ISO8601FormatStyle()
    private static let formatter: DateFormatter = {
        let result = DateFormatter()
        result.locale = Locale(identifier: "en_US_POSIX")
        result.calendar = Calendar(identifier: .gregorian)
        result.timeZone = TimeZone(secondsFromGMT: 0)
        result.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        // Foundation's default calendar switches to Julian dates before October 1582.
        result.gregorianStartDate = .distantPast
        return result
    }()

    static func second(_ time: Date) throws -> Int64 {
        // Date stores seconds since 2001. Converting to Unix time first can
        // round the representable instant just before a boundary up to it.
        // Floor first. Both whole-second operands and their sum are exactly
        // representable throughout the supported four-digit year range.
        let whole = time.timeIntervalSinceReferenceDate.rounded(.down)
        guard let value = Int64(exactly: whole + Date.timeIntervalBetween1970AndReferenceDate),
              supported.contains(value) else {
            throw RecorderStoreError.invalidTime
        }
        return value
    }

    static func bucket(_ second: Int64) -> Int64 {
        second - ((second % length + length) % length)
    }

    static func stamp(_ second: Int64) -> String {
        formatter.string(from: Date(timeIntervalSince1970: Double(second)))
    }

    static func parse(_ string: String) -> Int64? {
        guard string.utf8.count == 20 else { return nil }
        // ISO8601FormatStyle is much cheaper per row, but uses the historical
        // calendar cutover. Keep the proleptic Gregorian path for early years.
        // Both parsers can normalize invalid dates, so require an exact round trip.
        let early = string < "1583"
        guard let instant = early ? formatter.date(from: string) : try? iso.parse(string),
              let value = Int64(exactly: instant.timeIntervalSince1970),
              (early ? stamp(value) : iso.format(instant)) == string else { return nil }
        return value
    }

    static func name(_ start: Int64) -> String {
        stamp(start).replacingOccurrences(of: ":", with: "-")
    }

    static func start(_ name: String) -> Int64? {
        var bytes = Array(name.utf8)
        guard bytes.count == 20, bytes[13] == 45, bytes[16] == 45 else { return nil }
        bytes[13] = 58
        bytes[16] = 58
        guard let value = parse(String(decoding: bytes, as: UTF8.self)),
              bucket(value) == value, supported.contains(value) else { return nil }
        return value
    }
}

enum JSON {
    typealias Object = [String: Any]

    static func encode(_ object: Object) throws -> Data {
        do {
            return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
        } catch {
            throw RecorderStoreError.invalidEvent
        }
    }

    static func event(id: Int64, second: Int64, kind: String, body: [String: JSONValue]) throws -> Data {
        guard !kind.isEmpty, body["id"] == nil, body["timestamp"] == nil, body["kind"] == nil else {
            throw RecorderStoreError.invalidEvent
        }
        var object = try body.mapValues { try $0.value() }
        object["id"] = id
        object["timestamp"] = UTC.stamp(second)
        object["kind"] = kind
        var data = try encode(object)
        data.append(0x0a)
        return data
    }

    // 'as? Int64' also accepts true, 1.0 and 1e0 via NSNumber bridging.
    static func integer(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber,
              ["q", "i", "s", "l", "Q", "I"].contains(String(cString: number.objCType)) else { return nil }
        return number as? Int64
    }

    static func object(_ data: Data) -> Object? {
        guard String(data: data, encoding: .utf8) != nil,
              let object = try? JSONSerialization.jsonObject(with: data) as? Object else { return nil }
        // Foundation accepts trailing commas and silently coalesces duplicate keys.
        // Count object members outside strings, including nested objects.
        let valid = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
            var quoted = false, escaped = false, comma = false, members = 0
            for byte in bytes {
                if byte == 0 { return false }
                if escaped { escaped = false; continue }
                if quoted && byte == 92 { escaped = true; continue }
                if byte == 34 { quoted.toggle(); comma = false; continue }
                if quoted || byte == 32 || byte == 9 || byte == 10 || byte == 13 { continue }
                if comma && (byte == 125 || byte == 93) { return false }
                if byte == 58 { members += 1 }
                comma = byte == 44
            }
            return members == memberCount(object)
        }
        return valid ? object : nil
    }

    private static func memberCount(_ value: Any) -> Int {
        if let object = value as? Object {
            return object.values.reduce(object.count) { $0 + memberCount($1) }
        }
        if let array = value as? [Any] {
            return array.reduce(0) { $0 + memberCount($1) }
        }
        return 0
    }
}

struct Segment {
    static let events = "events.jsonl"
    static let metadata = "metadata.json"
    static let observation = "observed-through.json"
    static let files: Set<String> = [events, metadata]
    static let allowedFiles = files.union([observation])

    // Bucketing is based on the directory. Historical startedAt can be the actual
    // recording start, so preserve it separately when updating the same bucket.
    let start: Int64
    var startedAt: Int64
    var end: Int64?
    var count: Int64 = 0
    var suppressed: Int64 = 0
    var hasSuppressionCount = true
    var lastSecond: Int64
    var version: SegmentVersion?

    init(start: Int64) {
        self.start = start
        self.startedAt = start
        self.lastSecond = start
    }

    var name: String { UTC.name(start) }
    var boundary: Int64 { start + UTC.length }

    // Optional independent cross-check for older local stores and manual edits.
    // No attribute is required to carry the time floor to another machine.
    var timeMark: Data {
        Data(((end == nil ? "O" : "C") + UTC.stamp(max(lastSecond, end ?? start))).utf8)
    }

    func encode(path: String) throws -> Data {
        try JSON.encode([
            "id": name, "startedAt": UTC.stamp(startedAt),
            "endedAt": end.map { UTC.stamp($0) as Any } ?? NSNull(),
            "eventsPath": path + "/" + name + "/" + Self.events,
            "eventCount": count, "suppressedEventCount": suppressed
        ])
    }
}
