import Foundation
import RecorderStore

/// The windows that summaries are written for, in the time of this Mac.
/// Whatever asks for one takes it from here.
enum SummaryLevel: String, CaseIterable, Codable {
    case short = "15min", long = "6h"

    /// Only the checks put another one here.
    nonisolated(unsafe) static var zone = TimeZone.autoupdatingCurrent

    /// The beginning of the window that a moment is in.
    func start(_ time: Date, in zone: TimeZone = Self.zone) -> Date {
        // Every zone there is differs by whole quarters of an hour.
        guard self == .long else {
            return Date(timeIntervalSince1970: (time.timeIntervalSince1970 / 900).rounded(.down) * 900)
        }
        return Self.quarters(of: time, zone).last { $0 <= time } ?? time
    }
    /// The end of the window that begins there. A quarter of a day is longer
    /// or shorter when the clocks change.
    func end(_ start: Date, in zone: TimeZone = Self.zone) -> Date {
        guard self == .long else { return start.addingTimeInterval(900) }
        // One of another zone.
        guard self.start(start, in: zone) == start else { return start.addingTimeInterval(21_600) }
        return Self.quarters(of: start, zone).first { $0 > start } ?? start.addingTimeInterval(21_600)
    }
    func window(_ start: Date) -> Range<Date> { start ..< end(start) }

    /// Midnight, six, twelve and eighteen o'clock, and the next midnight.
    private static func quarters(of time: Date, _ zone: TimeZone) -> [Date] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let day = calendar.startOfDay(for: time), next = calendar.date(byAdding: .day, value: 1, to: day).map(calendar.startOfDay)
        var parts = calendar.dateComponents([.year, .month, .day], from: day)
        return [day] + [6, 12, 18].compactMap { parts.hour = $0; return calendar.date(from: parts) } + [next ?? day.addingTimeInterval(86_400)]
    }
}

/// The raw records of one window. A row belongs to the one in which it began
/// to be observed, wherever it is stored: a file covers other times than a
/// window does, and a row can be written late.
enum SummaryRecords {
    /// Files that can hold rows of that time, with the session they are in.
    /// One that was not changed since, or begun only after it, holds none.
    static func files(_ live: URL, _ window: Range<Date>, _ activity: SummaryActivity = SummaryActivity()) throws -> [URL] {
        let files = FileManager.default
        guard files.fileExists(atPath: live.path) else { return [] }
        return try files.contentsOfDirectory(atPath: live.path).sorted().filter { UUID(uuidString: $0) != nil }.flatMap { run -> [URL] in
            let folder = live.appendingPathComponent(run), segments = folder.appendingPathComponent("segments")
            guard isGiven(folder) else { return [] }
            let names = try exists(segments) ? files.contentsOfDirectory(atPath: segments.path).sorted() : []
            let found = names.compactMap { name -> URL? in
                guard let start = Erase.segmentStart(name), start.addingTimeInterval(600) > window.lowerBound, start < window.upperBound.addingTimeInterval(longest) else { return nil }
                let file = segments.appendingPathComponent(name + "/events.jsonl")
                return start < window.upperBound.addingTimeInterval(late) || activity.windows(file).contains(SummaryLevel.short.start(window.lowerBound)) ? file : nil
            }
            let clips = folder.appendingPathComponent("clipboard.jsonl")
            var info = stat()
            let old = lstat(clips.path, &info) == 0 && Double(info.st_mtimespec.tv_sec) + 1 < window.lowerBound.timeIntervalSince1970
            let new = names.lazy.compactMap(Erase.segmentStart).first.map { $0.addingTimeInterval(-600) >= window.upperBound } == true
            return try (found + (old || new ? [] : [clips])).filter(exists)
        }
    }

    /// Whether whoever writes gets anything of a session: only what a query would give out as well.
    static func isGiven(_ folder: URL) -> Bool { Query.run(in: folder)?.isDaily == true }

    /// A row is written a little after it was observed. One that lasts, such
    /// as a drag, is written once it is over, which is a day at most.
    private static let late = 600.0
    static let longest = 87_000.0
    /// Throws where that cannot be told.
    private static func exists(_ file: URL) throws -> Bool {
        var info = stat()
        if lstat(file.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw PrivateFile.invalid }
        return false
    }

    /// The windows in which something was seen, done or copied. That a session
    /// begins or ends is none of these, nor is the state of the computer,
    /// which has a file of its own.
    static func active(_ file: URL) throws -> Set<Date> {
        guard let data = Records.map(file) else { throw PrivateFile.invalid }
        let marker = Data(#""kind":"session."#.utf8)
        var found = Set<Date>()
        for line in Rows(data) where line.range(of: marker) == nil {
            if let seen = Seen(line) { found.insert(SummaryLevel.short.start(Limits.date(seen.from))) }
        }
        return found
    }

    /// Copies of what these files hold of the window, and of nothing else, in
    /// the same folders below another one. What a query would not give out, or
    /// only masked, is the same here. Also when each row was observed.
    static func copy(_ files: [URL], _ window: Range<Date>, from live: URL, to place: URL) throws -> (files: [URL], rows: [Seen]) {
        try? FileManager.default.removeItem(at: place)
        var runs = [String: Live.Run?](), rows = [Seen]()
        let copies = try files.compactMap { file -> URL? in
            guard let data = Records.map(file), file.path.hasPrefix(live.path + "/") else { throw PrivateFile.invalid }
            let name = String(file.path.dropFirst(live.path.count + 1)), session = String(name.prefix { $0 != "/" })
            let known = runs[session] ?? Query.run(in: live.appendingPathComponent(session))
            runs[session] = .some(known)
            guard let run = known, run.isDaily else { return nil }
            let part = Erase.part(of: data, window) { told($0, run) }
            guard !part.rows.isEmpty else { return nil }
            rows += part.seen
            let copy = place.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try PrivateFile.create(part.rows, at: copy)
            return copy
        }
        return (copies, rows)
    }

    /// As it was written, unless something in it should have been masked.
    private static func told(_ line: Data, _ run: Live.Run) -> Data? {
        guard line.last == 10, let row = Record(line), !row.isProtected, row.isCovered(run) else { return nil }
        var changed = false
        func clean(_ value: Any) -> Any {
            switch value {
            case let text as String:
                let new = Redaction.clean(text)
                if new != text { changed = true }
                return new
            case let items as [Any]: return items.map(clean)
            case let fields as [String: Any]: return fields.mapValues(clean)
            default: return value
            }
        }
        let new = clean(row.body)
        guard changed else { return line }
        return (try? JSONSerialization.data(withJSONObject: new, options: [.sortedKeys, .withoutEscapingSlashes])).map { $0 + Data([10]) }
    }

    // MARK: What is missing

    struct Gap: Equatable { var from: Date, to: Date, why: String }

    /// When less was recorded than usual, in the words that the writer gets.
    /// A few seconds, as between two versions, are left out.
    static func gaps(_ live: URL, _ window: Range<Date>) -> [Gap] {
        var out = [Gap]()
        for span in Coverage.spans(live, Limits.micros(window.lowerBound) ..< Limits.micros(window.upperBound)) {
            let why = why(span.state) ?? "", from = Limits.date(span.from), to = Limits.date(span.to)
            if out.last?.why == why { out[out.count - 1].to = to } else { out.append(Gap(from: from, to: to, why: why)) }
        }
        return out.filter { !$0.why.isEmpty && $0.to.timeIntervalSince($0.from) >= 10 }
    }

    private static func why(_ state: Coverage.State) -> String? {
        switch state {
        case .paused: return "the user had paused recording"
        case .resting: return "the computer was asleep, its screen was off or somebody else used it"
        case .nothing, .erased: return "nothing was recorded, or it was deleted"
        case .recording(let missing):
            let names = [("interface", "what windows show"), ("mouse", "clicks and scrolling"), ("typing", "typing"), ("clipboard", "the clipboard")].filter { missing.contains($0.0) }.map(\.1)
            return names.isEmpty ? nil : "not recorded: " + names.joined(separator: ", ")
        }
    }
}

/// Which windows have activity, by file. One is read again only when it has
/// changed, and not at all as long as nobody asks for a window it is near.
final class SummaryActivity: @unchecked Sendable {
    private let lock = NSLock()
    private var known = [String: (size: Int64, changed: timespec, windows: Set<Date>)]()
    /// Whether nobody was at the computer in a window that is over.
    private var empty = [Date: Bool]()

    /// Those of these windows in which nobody was at the computer from end to
    /// end, as the statistics tell it: by what they keep of that time, and else
    /// by the rule that counts now. A screen can change without anybody there.
    /// What is not known is no absence.
    func away(_ live: URL, _ starts: [Date]) -> Set<Date> {
        let new = lock.withLock { starts.filter { empty[$0] == nil } }.sorted()
        if let first = new.first, let last = new.last {
            let store = StatisticsStore(folder: live.deletingLastPathComponent().appendingPathComponent("Statistics")), rule = Statistics.rule(store.folder)
            var told = [Date: Bool]()
            for one in (try? store.quarters(Limits.micros(first) ..< Limits.micros(last) + StatisticsStore.quarter)) ?? [] { if let line = one.line { told[Limits.date(one.start)] = Self.isAway(line, one.span) } }
            // The rest a day at most at a time, so that no window is read by itself.
            for day in Dictionary(grouping: new.filter { told[$0] == nil }, by: { StatisticsStore.floor(Limits.micros($0), StatisticsStore.day) }).values {
                let spans = day.map { Limits.micros($0) ..< Limits.micros($0) + StatisticsStore.quarter }, line = Statistics.timeline(live, spans[0].lowerBound ..< spans[spans.count - 1].upperBound, rule: rule)
                for (start, span) in zip(day, spans) { told[start] = Self.isAway(line, span) }
            }
            lock.withLock { for start in new { empty[start] = told[start] ?? false } }
        }
        return lock.withLock { Set(starts.filter { empty[$0] == true }) }
    }
    /// A few seconds of which nothing is known, as between two versions, do not count.
    private static func isAway(_ line: Timeline, _ span: Range<Int64>) -> Bool {
        Spans.both(line.present, [span]).isEmpty && Spans.total(Spans.without([span], line.away)) < 10_000_000
    }

    /// Nothing for a file that cannot be read. It is asked again.
    func windows(_ file: URL) -> Set<Date> {
        var info = stat()
        guard lstat(file.path, &info) == 0 else { return [] }
        if let old = lock.withLock({ known[file.path] }), old.size == info.st_size, old.changed.tv_sec == info.st_mtimespec.tv_sec, old.changed.tv_nsec == info.st_mtimespec.tv_nsec { return old.windows }
        guard let found = try? SummaryRecords.active(file) else { return [] }
        lock.withLock { known[file.path] = (info.st_size, info.st_mtimespec, found) }
        return found
    }

    /// The ones that `wanted` accepts, the oldest first. Look for long
    /// actions in recent files and for a manual request of any age.
    func windows(_ live: URL, now: Date, requested: [SummarySpan], wanted: (Date) -> Bool) -> [Date] {
        let files = FileManager.default
        var found = Set<Date>(), known = [Date: Bool]()
        func asks(_ time: Date) -> Bool {
            let start = SummaryLevel.short.start(time)
            if let old = known[start] { return old }
            known[start] = wanted(start)
            return known[start]!
        }
        for run in (try? files.contentsOfDirectory(atPath: live.path)) ?? [] where UUID(uuidString: run) != nil {
            let folder = live.appendingPathComponent(run)
            guard SummaryRecords.isGiven(folder) else { continue }
            for name in (try? files.contentsOfDirectory(atPath: folder.path + "/segments")) ?? [] {
                guard let start = Erase.segmentStart(name) else { continue }
                // A manual request may end long before this segment was
                // written. Check the same horizon as files(_:_:_:) even
                // when the preview narrowed the request to one quarter.
                let recent = start > now.addingTimeInterval(-172_800)
                let first = start.addingTimeInterval(-SummaryRecords.longest)
                let last = start.addingTimeInterval(600)
                let nearby = [-600.0, 0, 599].contains { asks(start.addingTimeInterval($0)) }
                if !nearby {
                    guard recent || requested.contains(where: { $0.from < last && ($0.to ?? .distantFuture) > first }),
                          stride(from: first, to: last, by: 900).contains(where: asks) else { continue }
                }
                found.formUnion(windows(folder.appendingPathComponent("segments/\(name)/events.jsonl")))
            }
            found.formUnion(windows(folder.appendingPathComponent("clipboard.jsonl")))
        }
        return found.filter(wanted).sorted()
    }
}
