import Foundation
import RecorderStore

/// When somebody counts as away. It is a guess, and every figure that rests
/// on it says so and names this rule.
struct AwayRule: Codable, Equatable, Hashable, Sendable {
    /// Without any input for longer than that, the time beyond it is time away.
    var minutes = 3
    /// The readings of the timer come once a minute, so less would be made up.
    static let allowed = 2...60
    var micros: Int64 { Int64(minutes) * 60_000_000 }

    /// For an AI.
    var text: String {
        "Somebody counts as present from every input (a key, a click, scrolling, moving the pointer) until \(minutes) minutes after it, and as away beyond that, or while the Mac is locked, asleep, its screen is off or another account has it. Reading or watching for longer without any input counts as away. The timer behind this cannot tell a person from a program, so what an AI or another program does on this Mac can count as presence; it is left out only where it can be told apart. That a locked, dark or switched Mac means away is an estimate that nobody uses this account then. An application has the time that its window was in front while somebody was present."
    }
}

/// Ranges of time, in order and apart from each other.
enum Spans {
    typealias Span = Range<Int64>
    static func merged(_ all: [Span]) -> [Span] {
        var out = [Span]()
        for one in all.filter({ !$0.isEmpty }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = out.last, one.lowerBound <= last.upperBound { out[out.count - 1] = last.lowerBound ..< max(last.upperBound, one.upperBound) } else { out.append(one) }
        }
        return out
    }
    /// Concatenate chronological quarters without copying and sorting
    /// all previous days again. A malformed order still uses the full merge.
    static func append(_ next: [Span], to out: inout [Span]) {
        for (i, one) in next.enumerated() where !one.isEmpty {
            guard let last = out.last, one.lowerBound <= last.upperBound else { out.append(one); continue }
            guard one.lowerBound >= last.lowerBound else {
                out = merged(out + next[i...])
                return
            }
            out[out.count - 1] = last.lowerBound..<max(last.upperBound, one.upperBound)
        }
    }
    static func both(_ a: [Span], _ b: [Span]) -> [Span] {
        var out = [Span](), i = 0, j = 0
        while i < a.count, j < b.count {
            let from = max(a[i].lowerBound, b[j].lowerBound), to = min(a[i].upperBound, b[j].upperBound)
            if from < to { out.append(from ..< to) }
            if a[i].upperBound < b[j].upperBound { i += 1 } else { j += 1 }
        }
        return out
    }
    static func without(_ a: [Span], _ b: [Span]) -> [Span] {
        var out = [Span](), j = 0
        for one in a {
            var from = one.lowerBound
            while j < b.count, b[j].upperBound <= from { j += 1 }
            var k = j
            while k < b.count, b[k].lowerBound < one.upperBound {
                if b[k].lowerBound > from { out.append(from ..< b[k].lowerBound) }
                from = max(from, b[k].upperBound)
                k += 1
            }
            if from < one.upperBound { out.append(from ..< one.upperBound) }
        }
        return out
    }
    static func total(_ all: [Span]) -> Int64 { all.reduce(0) { $0 + $1.upperBound - $1.lowerBound } }
}

/// What the records say about a time in figures, without what was in them.
struct Timeline: Equatable, Sendable {
    enum Front: Hashable, Sendable {
        case app(String, site: String?)
        /// An application, a website or a private window that is not recorded. Nobody knows which.
        case unrecorded
    }
    struct Shown: Equatable, Sendable { var span: Range<Int64>, front: Front }
    enum Why: String, Sendable { case paused = "paused_by_the_user", erased = "records_deleted", nothing = "nothing_recorded", partly = "partly_recorded", deleted = "statistics_deleted_by_the_user", unreadable = "stored_statistics_unreadable" }
    struct Gap: Equatable, Sendable {
        var span: Range<Int64>
        let why: Why
        /// Which routes did not record, and `presence` where nothing says whether somebody was there.
        var missing = Set<String>()
    }
    /// How often something was done in one minute.
    struct Act: Hashable, Sendable {
        let minute: Int64
        /// Nil for what belongs to no application.
        let app: String?
        let name: String
    }
    var present = [Range<Int64>](), away = [Range<Int64>]()
    /// While somebody was present.
    var shown = [Shown]()
    var gaps = [Gap]()
    var acts = [Act: Int]()
    /// From when on this can still change, where it goes on until now:
    /// somebody was there a moment ago, so nobody knows yet whether they have
    /// left, or nothing was read since.
    var open: Int64?

    static let minute: Int64 = 60_000_000

    /// Nothing is known of it but that there is nothing.
    var isEmpty: Bool { present.isEmpty && away.isEmpty && shown.isEmpty && acts.isEmpty && gaps.allSatisfy { [.nothing, .erased].contains($0.why) } }

    func part(_ span: Range<Int64>) -> Timeline {
        Timeline(present: Spans.both(present, [span]), away: Spans.both(away, [span]),
                 shown: shown.compactMap { one in one.span.overlaps(span) ? Shown(span: one.span.clamped(to: span), front: one.front) : nil },
                 gaps: gaps.compactMap { one in one.span.overlaps(span) ? Gap(span: one.span.clamped(to: span), why: one.why, missing: one.missing) : nil },
                 acts: acts.filter { span.contains($0.key.minute) }, open: open)
    }
    /// One that follows on this one.
    mutating func add(_ next: Timeline) {
        Spans.append(next.present, to: &present)
        Spans.append(next.away, to: &away)
        for one in next.shown {
            if let last = shown.last, last.front == one.front, last.span.upperBound == one.span.lowerBound { shown[shown.count - 1].span = last.span.lowerBound ..< one.span.upperBound } else { shown.append(one) }
        }
        for one in next.gaps {
            if let last = gaps.last, last.why == one.why, last.missing == one.missing, last.span.upperBound == one.span.lowerBound { gaps[gaps.count - 1].span = last.span.lowerBound ..< one.span.upperBound } else { gaps.append(one) }
        }
        acts.merge(next.acts, uniquingKeysWith: +)
        open = next.open
    }
}

/// Figures from the raw records, by code alone. Nothing is asked of an AI.
enum Statistics {
    /// Told apart, so that nobody takes one for the other: a copy is the
    /// command, and what the clipboard did has a name of its own.
    static let clipboard = "clipboard", missed = "clipboard_missed", unrecorded = "unrecorded", posted = "sent_by_programs", pasted = "paste_by_programs"

    /// What came of a time, and what it was made from.
    struct Made: Sendable {
        var line = Timeline()
        /// Files that are there and could not be read. The figures are too low then.
        var unread = Set<String>()
        fileprivate var segments = [Segment]()
        /// When each row of the small files was seen, in order.
        fileprivate var rows = [Int64]()
        /// When a window came to the front, and when nobody saw what was there.
        fileprivate var windows = [Int64](), barriers = [Int64]()

        /// What a quarter of an hour in it rests on, back to when the window
        /// came to the front that was there last when it began.
        func basis(_ span: Range<Int64>, _ rule: AwayRule) -> Basis {
            var since = span.lowerBound - rule.micros
            if let window = windows.last(where: { $0 < span.lowerBound }), !barriers.contains(where: { $0 > window && $0 <= span.lowerBound }) { since = min(since, window) }
            // As it is written, in whole milliseconds.
            since = StatisticsStore.floor(since, 1000)
            var out = Basis(since: since, files: [:], rows: 0)
            for one in segments where one.start < span.upperBound && one.start + Statistics.segment > since { out.files[one.name] = one.size }
            out.rows = Statistics.count(rows, out.around(span))
            return out
        }
    }
    fileprivate struct Segment: Sendable { let name: String, start: Int64, size: Int }

    /// The files of ten minutes by their size, which nothing but a deletion
    /// changes once they are over, and how many rows the small files had.
    struct Basis: Equatable, Sendable {
        var since: Int64 = 0, files = [String: Int](), rows = 0
        func around(_ span: Range<Int64>) -> Range<Int64> { min(since, span.lowerBound) ..< span.upperBound + 120_000_000 }
        /// Whether all of it is still there. `now` as `sidecars` gives them.
        func holds(_ live: URL, _ span: Range<Int64>, _ now: [Int64]) -> Bool {
            files.allSatisfy { name, size in
                let parts = name.split(separator: "/")
                return parts.count == 2 && Statistics.size(live.appendingPathComponent("\(parts[0])/segments/\(parts[1])/events.jsonl")) == size
            } && Statistics.count(now, around(span)) >= rows
        }
    }
    /// Of those quarters of an hour, the ones that all is still there of.
    static func whole(_ quarters: [StatisticsStore.Quarter], _ live: URL) -> Set<Int64> {
        whole(quarters, live, check: {})
    }
    static func whole(_ quarters: [StatisticsStore.Quarter], _ live: URL, check: () throws -> Void) rethrows -> Set<Int64> {
        let kept = quarters.filter { $0.line != nil }
        guard let first = kept.map({ $0.basis.around($0.span).lowerBound }).min(), let last = kept.map({ $0.basis.around($0.span).upperBound }).max() else { return [] }
        let rows = try sidecars(live, first ..< last, check: check)
        var complete = Set<Int64>()
        for part in kept {
            try check()
            if part.basis.holds(live, part.span, rows) { complete.insert(part.start) }
        }
        return complete
    }
    fileprivate static let segment: Int64 = 600_000_000
    fileprivate static func size(_ file: URL) -> Int? { var info = stat(); return lstat(file.path, &info) == 0 ? Int(info.st_size) : nil }
    fileprivate static func count(_ sorted: [Int64], _ span: Range<Int64>) -> Int {
        func index(_ time: Int64) -> Int {
            var low = 0, high = sorted.count
            while low < high { let middle = (low + high) / 2; if sorted[middle] < time { low = middle + 1 } else { high = middle } }
            return low
        }
        return index(span.upperBound) - index(span.lowerBound)
    }
    private static let small = ["clipboard.jsonl", "system.jsonl", "health.jsonl"]
    /// When every row of the small files was seen, in order.
    static func sidecars(_ live: URL, _ span: Range<Int64>, check: () throws -> Void) rethrows -> [Int64] {
        var out = [Int64]()
        for run in runs(live) {
            for name in small {
                try check()
                guard let data = Records.map(live.appendingPathComponent(run + "/" + name)) else { continue }
                for (i, line) in Rows(data).enumerated() {
                    if i.isMultiple(of: 64) { try check() }
                    autoreleasepool { if let seen = Seen(line), span.contains(seen.from) { out.append(seen.from) } }
                }
            }
        }
        return out.sorted()
    }
    static func runs(_ live: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: live.path)) ?? []).filter { UUID(uuidString: $0) != nil }.sorted() }

    private enum Entry {
        /// A window came to the front, or its page became another one.
        case window(String, Int64?, String?), page(String, Int64?, String)
        /// Something that is not recorded, or nobody knows what.
        case hidden, unknown
        var isWindow: Bool { if case .window = self { return true } else { return false } }
    }

    /// What there is about a time, before anything is concluded from it.
    private struct Facts {
        var entries = [(at: Int64, order: Int, entry: Entry, segment: String)]()
        var inputs = [Range<Int64>](), watched = [Range<Int64>](), locked = [Range<Int64>]()
        var acts = [Timeline.Act: Int]()
        /// The last time that the timer was read.
        var reading: Int64?
    }

    /// In a row that is written late, or a timer that is read later, is
    /// something about the time before.
    private static let after: Int64 = 720_000_000
    /// The timer is read once a minute.
    private static let reading: Int64 = 60_000_000, readings: Int64 = 150_000_000
    /// A row is written once it is over, which only a drag can keep off for long.
    private static let longest: Int64 = 87_000_000_000
    /// The dialogs, the search and the input methods that come over a window. The one behind them stays in front.
    private static let establishing: Set<String> = ["window.changed", "app.activated", "local.interface_snapshot", "local.interface_returned"]
    private static let hands: Set<String> = ["mouse", "shortcuts", "typing"]

    static func timeline(_ live: URL, _ range: Range<Int64>, rule: AwayRule, now: Int64? = nil) -> Timeline { made(live, range, rule: rule, now: now, check: {}).line }

    /// The same for every time, however it is cut: whatever is taken over from
    /// before is looked for as far back as it goes. `now`: the time ends about now.
    static func made(_ live: URL, _ range: Range<Int64>, rule: AwayRule, now: Int64? = nil,
                     check: () throws -> Void) rethrows -> Made {
        var made = Made(), facts = Facts(), out = Timeline()
        guard !range.isEmpty else { return made }
        try check()
        for run in runs(live) {
            try check()
            try read(live, run, range, rule, now, &facts, &made, check: check)
        }
        // Also from when the window came to the front that was there at the beginning.
        let since = facts.entries.map(\.at).filter { $0 < range.lowerBound }.min() ?? range.lowerBound
        let covered = try Coverage.spans(live, since ..< range.upperBound, now: now, check: check)

        var going = [Range<Int64>](), resting = [Range<Int64>](), blind = [Range<Int64>](), untold = [Range<Int64>]()
        func gap(_ span: Range<Int64>, _ why: Timeline.Why, _ missing: Set<String> = []) { if !span.isEmpty { out.gaps.append(.init(span: span, why: why, missing: missing)) } }
        for one in covered {
            // Whatever was in front before a time that nobody saw need not be there after it.
            if one.state.isOpen { if case .recording(let missing) = one.state, missing.contains("applications") { made.barriers.append(one.from) } } else { made.barriers.append(one.from) }
            let span = (one.from ..< one.to).clamped(to: range)
            guard !span.isEmpty else { continue }
            switch one.state {
            case .recording(let missing):
                going.append(span)
                if missing.contains("applications") { blind.append(span) }
                // Nobody is said to be away where their hands could not be seen.
                if !missing.isDisjoint(with: hands) { untold.append(span) }
                if !missing.isEmpty { gap(span, .partly, missing) }
            case .resting: resting.append(span)
            case .paused: gap(span, .paused)
            case .erased: gap(span, .erased)
            case .nothing: gap(span, .nothing)
            }
        }
        try check()
        going = Spans.merged(going)
        let locked = Spans.both(Spans.merged(facts.locked), going), active = Spans.merged(facts.inputs.map { $0.lowerBound ..< max($0.upperBound, $0.lowerBound) + rule.micros })
        out.present = Spans.without(Spans.both(active, going), locked)
        // Only where the timer said that there was no input. Else it is not known.
        out.away = Spans.merged(resting + locked + Spans.without(Spans.without(Spans.both(Spans.merged(facts.watched), going), active), Spans.merged(untold)))
        for span in Spans.without(Spans.without(Spans.without(going, out.present), out.away), Spans.merged(untold)) { gap(span, .partly, ["presence"]) }
        out.gaps.sort { ($0.span.lowerBound, $0.span.upperBound) < ($1.span.lowerBound, $1.span.upperBound) }

        out.acts = facts.acts
        let entries = (facts.entries + made.barriers.map { ($0, -3, .unknown, "") }).sorted { ($0.at, $0.order) < ($1.at, $1.order) }, seen = Spans.without(out.present, Spans.merged(blind))
        var current: (app: String, window: Int64?)?, front: Timeline.Front?, last: String?
        for (index, one) in entries.enumerated() {
            if index.isMultiple(of: 256) { try check() }
            switch one.entry {
            case .window(let app, let window, let site):
                // Between two that are recorded, whatever came in between.
                if let last, last != app, range.contains(one.at) { out.acts[.init(minute: one.at / Timeline.minute * Timeline.minute, app: app, name: "app_switch"), default: 0] += 1 }
                (current, front, last) = ((app, window), .app(app, site: site), app)
                made.windows.append(one.at)
            case .page(let app, let window, let site):
                if let current, current == (app, window) { front = .app(app, site: site) }
            case .hidden: (current, front) = (nil, .unrecorded)
            case .unknown: (current, front, last) = (nil, nil, nil)
            }
            guard let front else { continue }
            let span = max(one.at, range.lowerBound) ..< max(one.at, range.lowerBound, min(index + 1 < entries.count ? entries[index + 1].at : .max, range.upperBound))
            for part in Spans.both([span], seen) {
                if let before = out.shown.last, before.front == front, before.span.upperBound == part.lowerBound { out.shown[out.shown.count - 1].span = before.span.lowerBound ..< part.upperBound } else { out.shown.append(.init(span: part, front: front)) }
            }
        }
        // Until the timer is read again, and as long as the rule cannot tell yet, the end can change.
        if let now, case .recording? = covered.last?.state, let reading = facts.reading {
            let input = facts.inputs.map(\.upperBound).filter { $0 <= now }.max() ?? 0, open = now - input < rule.micros ? input : reading
            if open < range.upperBound { out.open = open }
        }
        made.line = out
        made.rows.sort()
        return made
    }

    // MARK: Reading

    /// Without what a credential would show once the address is decoded.
    private static func site(_ url: Any?) -> String? {
        guard let text = url as? String, let parts = URLComponents(string: text), ["http", "https"].contains(parts.scheme?.lowercased()), let host = parts.host?.lowercased(), !host.isEmpty else { return nil }
        let plain = host.removingPercentEncoding ?? host, clean = Redaction.clean(plain)
        return clean.hasPrefix("www.") ? String(clean.dropFirst(4)) : clean
    }

    private static func read(_ live: URL, _ name: String, _ range: Range<Int64>, _ rule: AwayRule, _ now: Int64?, _ facts: inout Facts, _ made: inout Made,
                             check: () throws -> Void) rethrows {
        let folder = live.appendingPathComponent(name)
        func rows(_ file: String, _ look: (Data, Seen) -> Void) throws {
            try check()
            let place = folder.appendingPathComponent(file)
            guard let data = Records.map(place) else {
                var info = stat()
                if lstat(place.path, &info) == 0 || errno != ENOENT { made.unread.insert(name + "/" + file) }
                return
            }
            for (i, line) in Rows(data).enumerated() {
                if i.isMultiple(of: 64) { try check() }
                if line.last == 10 { autoreleasepool { if let seen = Seen(line) { look(line, seen) } } }
            }
        }
        guard let run = Query.run(in: folder) else { return }
        // One that ended before, or began after it, has nothing to say.
        guard run.isDaily, Limits.micros(run.started) < range.upperBound + after else { return }
        var info = stat()
        guard lstat(folder.path + "/health.jsonl", &info) != 0 || Int64(info.st_mtimespec.tv_sec) * 1_000_000 + after > range.lowerBound else { return }
        let near = range.lowerBound - rule.micros ..< range.upperBound + after
        func act(_ at: Int64, _ app: String?, _ name: String, _ count: Int = 1) {
            guard count > 0, range.contains(at) else { return }
            facts.acts[.init(minute: at / Timeline.minute * Timeline.minute, app: app, name: name), default: 0] += count
        }

        // The windows and what was done in them.
        func events(_ segment: String) throws {
            let file = "segments/\(segment)/events.jsonl", id = name + "/" + segment
            made.segments.append(.init(name: id, start: Erase.segmentStart(segment).map(Limits.micros) ?? 0, size: size(folder.appendingPathComponent(file)) ?? 0))
            try rows(file) { line, seen in
                guard let row = Record(line, seen: seen), row.isMarker || row.isCovered(run) else { return }
                func note(_ entry: Entry) { facts.entries.append((seen.from, facts.entries.count, entry, id)) }
                let window = row.body["window"] as? [String: Any], number = (window?["windowID"] as? NSNumber)?.int64Value, site = row.isProtected ? nil : site(window?["url"])
                if row.isMarker { note(.unknown) }
                else if ["local.front_ended", "app.deactivated"].contains(row.kind) { note(.hidden) }
                else if let app = row.app, establishing.contains(row.kind) { note(.window(app, number, site)) }
                else if let app = row.app, let site, !row.kind.hasPrefix("mouse.") { note(.page(app, number, site)) }
                hand(row)
            }
        }
        func hand(_ row: Record) {
            guard row.kind.hasPrefix("mouse.") || row.kind.hasPrefix("keyboard.") else { return }
            let program = ((row.body["input"] as? [String: Any])?["sourceProcess"] as? NSNumber)?.int64Value ?? 0
            if program == 0 { facts.inputs.append(row.seen.from ..< row.seen.to) } else { act(row.seen.from, row.app, posted) }
            // A tool that puts in text by pasting it is no paste of the user.
            let name = program != 0 && row.action == "paste" ? pasted : ["input": "typing", "submit": "return"][row.action] ?? row.action
            act(row.seen.from, row.app, name)
            if name == "typing" { act(row.seen.from, row.app, "typed_characters", (row.texts.first { $0.name == "input" }?.text ?? "").count) }
        }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path + "/segments")) ?? []).compactMap { one in Erase.segmentStart(one).map { (one, Limits.micros($0)) } }.sorted { $0.1 < $1.1 }
        for (one, start) in names where start + segment > near.lowerBound && start < near.upperBound { try events(one) }
        // What was in front when it began can have come there long before.
        for (one, _) in names.filter({ $0.1 + segment <= near.lowerBound }).reversed() {
            if facts.entries.contains(where: { $0.at < range.lowerBound && $0.entry.isWindow && $0.segment.hasPrefix(name) }) { break }
            try events(one)
        }
        let drag = Data(#""mouse.drag""#.utf8)
        for (one, start) in names where start >= near.upperBound && start < range.upperBound + longest {
            try rows("segments/\(one)/events.jsonl") { line, seen in if range.contains(seen.from), line.range(of: drag) != nil, let row = Record(line, seen: seen), row.isCovered(run) { hand(row) } }
        }
        // Nothing is taken over from the session before, whatever became of that.
        facts.entries.append((Limits.micros(run.started), -2, .unknown, ""))

        try rows("clipboard.jsonl") { line, seen in
            if seen.from < near.upperBound { made.rows.append(seen.from) }
            guard range.contains(seen.from), let row = Record(line, seen: seen) else { return }
            // Whatever was in front then is not said: it need not be one that is recorded.
            act(seen.from, nil, clipboard)
            act(seen.from, nil, missed, (row.body["missed"] as? NSNumber)?.intValue ?? 0)
        }

        // How many acts went to something that is not recorded, by the word of
        // the recorder. It lies between two words, and is lost with one of them.
        var before: (at: Int64, count: Int)?, latest: Int64 = 0
        try rows("health.jsonl") { line, seen in
            latest = max(latest, seen.from)
            if seen.from < near.upperBound { made.rows.append(seen.from) }
            guard seen.from >= range.lowerBound - after, seen.from < near.upperBound, let row = Records.row(line) else { return }
            let count = ((row["capture"] as? [String: Any])?["outOfScope"] as? NSNumber)?.intValue ?? 0
            if let before, seen.from - before.at <= 40_000_000 { act(before.at, nil, unrecorded, count - before.count) }
            before = (seen.from, count)
        }

        // The timer and the state of the computer. A lock can have begun long
        // before, and is over with the session that told about it.
        var all = [(at: Int64, last: Int64)](), since: Int64?
        let state = Data(#""system.state""#.utf8)
        try rows("system.jsonl") { line, seen in
            if seen.from < near.upperBound { made.rows.append(seen.from) }
            guard near.contains(seen.from) || line.range(of: state) != nil, let row = Records.row(line) else { return }
            if let locked = (row["state"] as? [String: Any])?["locked"] as? String {
                if locked == "yes" { since = since ?? seen.from } else if let from = since { facts.locked.append(from ..< max(from, seen.from)); since = nil }
            } else if let idle = row["idle"] as? [String: Any], let seconds = ["hid", "session"].lazy.compactMap({ ((idle[$0] as? [String: Any])?["any"] as? NSNumber)?.doubleValue }).first {
                all.append((seen.from, seen.from - Int64(min(max(seconds, 0), 1e8) * 1_000_000)))
            }
        }
        if let since { facts.locked.append(since ..< max(since, now.map { $0 - latest <= reading ? $0 : latest + reading / 2 } ?? latest + reading / 2)) }
        for (index, one) in all.enumerated() {
            facts.inputs.append(one.last ..< one.last)
            if now.map({ one.at <= $0 }) != false { facts.reading = max(facts.reading ?? 0, one.at) }
            let next = index + 1 < all.count ? all[index + 1].at : now ?? .max
            facts.watched.append(one.last ..< (next - one.at <= readings ? max(next, one.at) : one.at + reading))
        }
    }
}
