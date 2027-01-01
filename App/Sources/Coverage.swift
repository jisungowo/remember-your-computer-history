import Foundation

/// What was recorded when, by what the recorder wrote about itself every half
/// minute, and by when records were deleted. The summaries and the statistics
/// take it from here.
enum Coverage {
    enum State: Equatable, Sendable {
        /// The routes that did not record, though the others did.
        case recording(missing: Set<String>)
        /// By the user.
        case paused
        /// The computer was asleep, its screen was off or another account had it.
        case resting
        /// Deleted since, by the user or for being old.
        case erased
        case nothing
        /// Whether windows were seen then.
        var isOpen: Bool { if case .recording = self { return true } else { return false } }
    }
    struct Span: Equatable, Sendable { var from: Int64, to: Int64, state: State }

    /// Every half minute, and a little late at times.
    private static let beat: Int64 = 30_000_000, late: Int64 = 10_000_000

    /// All of that time, in order and without holes. `now`: where it goes on
    /// until this moment, the next word of the recorder is still to come.
    static func spans(_ live: URL, _ range: Range<Int64>, now: Int64? = nil) -> [Span] {
        spans(live, range, now: now, check: {})
    }

    static func spans(_ live: URL, _ range: Range<Int64>, now: Int64?,
                      check: () throws -> Void) rethrows -> [Span] {
        guard !range.isEmpty else { return [] }
        var all = [Span]()
        for run in ((try? FileManager.default.contentsOfDirectory(atPath: live.path)) ?? []).sorted() where UUID(uuidString: run) != nil {
            try check()
            let file = live.appendingPathComponent(run + "/health.jsonl"), near = Limits(Limits.date(range.lowerBound - beat * 2) ..< Limits.date(range.upperBound + beat * 2))
            var info = stat()
            guard lstat(file.path, &info) == 0, Int64(info.st_mtimespec.tv_sec) * 1_000_000 >= near.from, let data = Records.map(file) else { continue }
            // Those of that time, with the one before and the one after them: nothing is written during sleep.
            var lines = [(at: Int64, line: Data)]()
            for (index, line) in Rows(data).enumerated() {
                if index.isMultiple(of: 64) { try check() }
                guard let at = autoreleasepool(invoking: { Seen(line)?.from }) else { continue }
                if at < near.from { lines = [(at, line)] } else { lines.append((at, line)) }
                if at >= near.to { break }
            }
            var beats = [(at: Int64, state: State)]()
            for (index, row) in lines.enumerated() {
                if index.isMultiple(of: 64) { try check() }
                if let state = autoreleasepool(invoking: { Records.row(row.line).flatMap(state) }) {
                    beats.append((row.at, state))
                }
            }
            for (index, (at, state)) in beats.enumerated() where state != .nothing {
                // The next word of the same session says that a sleep is over. Without one nobody knows how long it was.
                if state == .resting {
                    let end = index + 1 < beats.count ? beats[index + 1].at : now.map { $0 - at <= beat * 2 ? $0 : at } ?? at
                    if end > at { all.append(Span(from: at, to: end, state: state)) }
                    continue
                }
                // If the next did not come at all, nobody knows what was after.
                let next = index + 1 < beats.count ? beats[index + 1].at : now.map { $0 - at <= beat * 2 ? $0 : .max } ?? .max
                all.append(Span(from: at, to: next < at + beat + (index + 1 < beats.count ? late : beat) ? max(next, at) : at + beat, state: state))
            }
        }
        // The last word before a deleted time says nothing about that time.
        let erased = Erased.read(live)
        all += erased.map { Span(from: $0.lowerBound, to: $0.upperBound, state: .erased) }
        all.sort { ($0.from, $0.to) < ($1.from, $1.to) }
        var edges = Set([range.lowerBound, range.upperBound])
        for span in all { edges.formUnion([span.from, span.to].filter(range.contains)) }
        let marks = edges.sorted()
        var out = [Span](), open = [Span](), next = 0
        for (from, to) in zip(marks, marks.dropFirst()) {
            while next < all.count, all[next].from <= from { open.append(all[next]); next += 1 }
            open.removeAll { $0.to <= from }
            // Whatever says that more was recorded counts before the others.
            let state = open.map(\.state).max { rank($0) < rank($1) } ?? .nothing
            if out.last?.state == state { out[out.count - 1].to = to } else { out.append(Span(from: from, to: to, state: state)) }
        }
        return out
    }

    private static func rank(_ state: State) -> Int {
        switch state { case .erased: return 200; case .recording(let missing): return 100 - missing.count; case .resting: return 2; case .paused: return 1; case .nothing: return 0 }
    }

    private static func state(_ row: [String: Any]) -> State? {
        switch row["state"] as? String {
        case "paused": return (row["reasons"] as? [String])?.contains("user") == false ? .resting : .paused
        case "stopping", "stopped", "error": return .nothing
        case "running", "limited":
            let routes = row["routes"] as? [String: String] ?? [:]
            return .recording(missing: Set(routes.filter { ["off", "noPermission", "unreadable", "failed"].contains($0.value) }.keys))
        default: return nil
        }
    }
}

/// When records were deleted. A deletion of a few seconds leaves no other
/// trace, and what was in front before it need not be so after it.
enum Erased {
    static let file = "erased.json"
    private struct Entry: Codable { let from, to: String }

    static func read(_ live: URL) -> [Range<Int64>] {
        ((try? PrivateFile.read(live.appendingPathComponent(file))).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []).compactMap { entry in
            guard let from = Query.date(entry.from).map(Limits.micros), let to = Query.date(entry.to).map(Limits.micros), from < to else { return nil }
            return from ..< to
        }
    }
    static func add(_ span: Range<Date>, _ live: URL, now: Date) throws {
        // Whole milliseconds, as a moment is written.
        let from = Int64((Double(Limits.micros(max(span.lowerBound, Date(timeIntervalSince1970: 0)))) / 1000).rounded(.down)) * 1000, to = Int64((Double(Limits.micros(min(span.upperBound, now))) / 1000).rounded(.up)) * 1000
        guard from < to else { return }
        let all = Spans.merged(read(live) + [from ..< to]).map { Entry(from: Limits.text($0.lowerBound, .gmt), to: Limits.text($0.upperBound, .gmt)) }
        try PrivateFile.replace(live.appendingPathComponent(file), with: JSONEncoder().encode(all))
    }
}
