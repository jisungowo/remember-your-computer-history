import Foundation

/// A time in which every finished window gets a summary without a further
/// word: summaries were on, or the user asked for all of it.
struct SummarySpan: Equatable {
    let from: Date
    /// Nil as long as they are on.
    var to: Date?
    var asked = false

    /// A window counts as part of it if it ended while they were on.
    func holds(_ window: Range<Date>) -> Bool {
        from < window.upperBound && to.map { window.upperBound <= $0 } != false
    }

    /// One in a line.
    static func read(_ text: String) -> [SummarySpan] {
        text.split(separator: "\n").compactMap { line in
            let words = line.split(separator: " ").map(String.init), times = words.prefix(2).map { ISO8601DateFormatter().date(from: $0) }
            guard let first = times.first, let from = first, !times.contains(nil) else { return nil }
            return SummarySpan(from: from, to: times.count == 2 ? times[1] : nil, asked: words.count == 3 && words[2] == "asked")
        }
    }
    static func text(_ spans: [SummarySpan]) -> String {
        spans.map { ([SummaryInput.stamp($0.from)] + ($0.to.map { [SummaryInput.stamp($0)] } ?? []) + ($0.asked ? ["asked"] : [])).joined(separator: " ") + "\n" }.joined()
    }
}

/// A window whose summary the user deleted. It is not written on its own any
/// more. Only the user has it written again.
struct LeftOut: Codable, Equatable {
    let level: SummaryLevel
    let from, to: Date
    func covers(_ level: SummaryLevel, _ window: Range<Date>) -> Bool {
        self.level == level && window.lowerBound < to && window.upperBound > from
    }
}

/// Pure scheduling and inventory reads. This part never invokes a writer,
/// commits a file, changes consent or updates a window.
extension Summaries {
    enum Job: Sendable {
        case short(Date), long(Date, end: Date, [SummaryFile])
        var level: SummaryLevel { if case .short = self { return .short } else { return .long } }
        var start: Date { switch self { case .short(let start), .long(let start, _, _): return start } }
        var window: Range<Date> { if case .long(let start, let end, _) = self { return start ..< end } else { return SummaryLevel.short.window(start) } }
        var key: String { level.rawValue + " " + SummaryInput.stamp(start) }
    }

    /// The last rows of a window can still be on their way.
    nonisolated static let settling = 60.0

    /// All that is over and has to be written, the oldest first, whether or not it is its turn.
    struct Due: Sendable {
        var short = [Date]()
        var long = [Job]()
    }
    /// All decisions in one pass use the same directory snapshot. Keep
    /// actual recorded long windows separate from the local calendar, as the
    /// user may have changed time zones since a note was written.
    private struct Inventory {
        let parts: [SummaryFile]
        let completed: Set<Date>
        let written: Set<Date>
        var missing = [Range<Date>]()
        var late = [Range<Date>]()

        init(_ resources: URL) {
            let files = SummaryFile.list(resources)
            let long = SummaryFile.Longs(files)
            parts = files.filter { $0.level == .short }
            completed = Set(parts.map(\.start))
            written = Set(files.lazy.filter { $0.level == .long }.map(\.start))
            var seen = Set<String>()
            for part in parts {
                let around = long.around(part)
                if let one = around.first {
                    // A late short note not included in any covering long
                    // note calls for a single rewrite of the nearest one.
                    if !around.contains(where: { $0.holds(part) }), seen.insert(one.id).inserted {
                        late.append(one.start ..< one.end)
                    }
                } else if missing.last?.contains(part.start) != true {
                    missing.append(SummaryLevel.long.window(SummaryLevel.long.start(part.start)))
                }
            }
        }
    }

    /// Both the directory and pending quarters are sorted by start time.
    /// Include coincident starts and exclude the exact end of the window.
    private nonisolated static func within<T>(_ items: [T], _ span: Range<Date>, start: (T) -> Date) -> ArraySlice<T> {
        func first(_ date: Date) -> Int {
            var low = 0, high = items.count
            while low < high {
                let middle = low + (high - low) / 2
                if start(items[middle]) < date { low = middle + 1 } else { high = middle }
            }
            return low
        }
        return items[first(span.lowerBound)..<first(span.upperBound)]
    }

    nonisolated static func due(live: URL, resources: URL, spans: [SummarySpan], held: Bool = false, now: Date, leftOut: [LeftOut] = [], empty: Set<Date> = [], activity: SummaryActivity) -> Due {
        due(live:live, inventory:Inventory(resources), spans:spans, held:held, now:now, leftOut:leftOut, empty:empty, activity:activity)
    }

    private nonisolated static func due(live: URL, inventory: Inventory, spans: [SummarySpan], held: Bool, now: Date,
                                        leftOut: [LeftOut], empty: Set<Date>, activity: SummaryActivity) -> Due {
        func over(_ level: SummaryLevel, _ window: Range<Date>) -> Bool { now >= window.upperBound.addingTimeInterval(settling) && !leftOut.contains { $0.covers(level, window) } }
        func wanted(_ level: SummaryLevel, _ window: Range<Date>) -> Bool {
            guard over(level, window) else { return false }
            return spans.contains { ($0.asked || !held) && $0.holds(window) }
        }
        let seen = activity.windows(live, now:now, requested:spans.filter(\.asked)) {
            !inventory.completed.contains($0) && !empty.contains($0) && wanted(.short, SummaryLevel.short.window($0))
        }
        let away = activity.away(live, seen)
        var out = Due(short:seen.filter { !away.contains($0) })
        func job(_ window: Range<Date>) -> Job {
            .long(window.lowerBound, end:window.upperBound, Array(within(inventory.parts, window) { $0.start }))
        }
        for window in inventory.missing where wanted(.long, window) { out.long.append(job(window)) }
        for window in inventory.late where over(.long, window) {
            if !held || spans.contains(where: { $0.asked && $0.holds(window) }) { out.long.append(job(window)) }
        }
        out.long.sort { $0.start < $1.start }
        return out
    }

    /// The latest first, so that what was left behind does not keep what is
    /// new. A long window waits for its short ones, but not for ever.
    nonisolated static func next(_ due: Due, now: Date, waiting: [String: Date]) -> Job? {
        func tried(_ job: Job, by time: Date) -> Bool {
            waiting.isEmpty || (waiting[job.key].map { $0 <= time } ?? true)
        }
        let ready = due.short.last { tried(.short($0), by: now) }
        let whole = due.long.last { job in
            let open = within(due.short, job.window) { $0 }
            // One that is tried again in a moment belongs to it as well.
            return tried(job, by: now) && (open.isEmpty || (now.timeIntervalSince(job.window.upperBound) > 7200 && !open.contains { tried(.short($0), by: now.addingTimeInterval(900)) }))
        }
        return [whole, ready.map(Job.short)].compactMap { $0 }.max { $0.window.upperBound < $1.window.upperBound }
    }

    /// Windows that nobody writes unless the user asks for it.
    struct Missing: Equatable, Sendable {
        /// The whole windows that are in the time that was named, or touch it.
        let from, to: Date
        var short = [Date](), long = [Date]()
        var isEmpty: Bool { short.isEmpty && long.isEmpty }
    }

    nonisolated static func missing(_ from: Date, _ to: Date, live: URL, resources: URL, spans: [SummarySpan], leftOut: [LeftOut], empty: Set<Date> = [], now: Date, activity: SummaryActivity) -> Missing {
        let begin = from < Date(timeIntervalSince1970: 0) ? from : SummaryLevel.short.start(from), last = SummaryLevel.short.start(min(to, now))
        let end = last < min(to, now) ? min(SummaryLevel.short.end(last), SummaryLevel.short.start(now)) : last
        guard begin < end else { return Missing(from: begin, to: max(begin, end)) }
        let asked = SummarySpan(from:begin, to:end, asked:true)
        let inventory = Inventory(resources)
        let all = due(live:live, inventory:inventory, spans:spans + [asked], held:false, now:now,
                      leftOut:leftOut, empty:empty, activity:activity)
        // A long action can be recorded in a later segment. Asking for
        // adjacent time may reveal a quarter that was already allowed but
        // undiscovered. Subtract what the ordinary scan actually found.
        let own = due(live:live, inventory:inventory, spans:spans, held:false, now:now,
                      leftOut:leftOut, empty:empty, activity:activity)
        let automatic = Set(own.short), scheduled = Set(own.long.map(\.start))
        let short = all.short.filter { !automatic.contains($0) && asked.holds(SummaryLevel.short.window($0)) }
        let whole = Set(short.map { SummaryLevel.long.start($0) } + all.long.map(\.start)).filter { start in
            let window = SummaryLevel.long.window(start)
            return !scheduled.contains(start) && !inventory.written.contains(start) && asked.holds(window) &&
                now >= window.upperBound.addingTimeInterval(settling) &&
                !spans.contains { $0.holds(window) } && !leftOut.contains { $0.covers(.long, window) }
        }
        let ends = short.map { SummaryLevel.short.end($0) } + whole.map { SummaryLevel.long.end($0) }
        return Missing(from: begin < Date(timeIntervalSince1970: 0) ? (short + whole).min() ?? begin : begin, to: ends.max() ?? end, short: short, long: whole.sorted())
    }
}
