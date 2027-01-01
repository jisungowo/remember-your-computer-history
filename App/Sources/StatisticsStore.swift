import Foundation
import Observation

/// The figures of quarters of an hour that are over, kept in a file for each
/// day (UTC). They stay when the records go. What is made from them is the
/// same as from the records, since both are the same ranges and counts.
struct StatisticsStore: Sendable {
    let folder: URL
    static let quarter: Int64 = 900_000_000, day: Int64 = 86_400_000_000

    enum State: Equatable, Sendable {
        case kept(Timeline)
        /// By the user. They are not made again by themselves.
        case deleted
        /// The line says when it is about, and no more that can be understood.
        case damaged
    }
    struct Quarter: Equatable, Sendable {
        let start: Int64
        /// The rule they were made with.
        let minutes: Int
        var state: State
        var basis = Statistics.Basis()
        /// How the acts were counted. From 2 on, pastes of programs are apart.
        var counting = 2
        var span: Range<Int64> { start ..< start + StatisticsStore.quarter }
        var line: Timeline? { if case .kept(let line) = state { return line } else { return nil } }
    }
    struct Unreadable: Error { let file: URL }
    private struct Day { var quarters = [Quarter](), strange = [Data]() }

    static func start(_ time: Int64) -> Int64 { floor(time, quarter) }
    static func floor(_ time: Int64, _ unit: Int64) -> Int64 { time / unit * unit - (time % unit < 0 ? unit : 0) }
    private static func name(_ start: Int64) -> String { String(Limits.text(start, .gmt).prefix(10)) + ".jsonl" }
    private func file(_ start: Int64) -> URL { folder.appendingPathComponent(Self.name(start)) }
    /// The day that a file is about.
    private static func start(of file: URL) -> Int64? { Query.date(String(file.lastPathComponent.dropLast(6)) + "T00:00:00Z").map(Limits.micros) }

    /// One listing for a request. A later request (especially the check
    /// immediately before a write) always obtains a fresh directory listing.
    struct Entry {
        let file: URL, day: Range<Int64>
    }
    func inventory(check: () throws -> Void = {}) throws -> [Entry] {
        // Until the first write there is no folder. In any other failure
        // we cannot know which quarters contain a deletion marker.
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: folder.path) }
        catch {
            var info = stat()
            if lstat(folder.path, &info) != 0 && errno == ENOENT { return [] }
            throw Unreadable(file: folder)
        }
        return try names.filter { $0.hasSuffix(".jsonl") }.sorted().compactMap { name in
            try check()
            let file = folder.appendingPathComponent(name)
            guard let start = Self.start(of: file) else { return nil }
            return Entry(file: file, day: start..<start + Self.day)
        }
    }
    var files: [URL] { (try? inventory().map(\.file)) ?? [] }

    /// Read deletion markers, damaged lines and valid quarters from the
    /// same bytes. An unplaceable line might cover the entire UTC day.
    func contents(_ span: Range<Int64>, in entries: [Entry]? = nil, check: () throws -> Void = {}) throws -> (quarters: [Quarter], strange: [Range<Int64>]) {
        var quarters = [Quarter](), strange = [Range<Int64>]()
        for entry in try entries ?? inventory() where entry.day.overlaps(span) {
            let day = try read(entry.file, check: check)
            quarters += day.quarters.filter { $0.span.overlaps(span) }
            if !day.strange.isEmpty { strange.append(entry.day) }
        }
        return (quarters.sorted { $0.start < $1.start }, strange)
    }

    func quarters(_ span: Range<Int64>) throws -> [Quarter] { try contents(span).quarters }

    private func read(_ file: URL, check: () throws -> Void = {}) throws -> Day {
        guard let data = try? PrivateFile.read(file) else { throw Unreadable(file: file) }
        var out = Day()
        for line in Rows(data) {
            try check()
            autoreleasepool {
                let row = Records.row(line)
                if let one = row.flatMap(Self.quarter) { out.quarters.append(one) } else { out.strange.append(line) }
            }
        }
        return out
    }

    /// Two at once would each write what the other has not.
    private static let lock = NSLock()
    static func alone<T>(_ work: () throws -> T) rethrows -> T { try lock.withLock(work) }
    /// Something it was made from is another by now.
    struct Stale: Error {}

    /// In the place of those that are there for the same time, or only where
    /// there is none. What cannot be understood stays, but on days that are
    /// `cleared`. `gone` are taken away without a trace.
    func put(_ new: [Quarter], replacing: Bool = true, gone: Set<Int64> = [], cleared: [Range<Int64>] = []) throws {
        try Self.alone { try write(new, replacing: replacing, gone: gone, cleared: cleared) }
    }
    /// The caller holds the lock.
    fileprivate func write(_ new: [Quarter], replacing: Bool = true, gone: Set<Int64> = [], cleared: [Range<Int64>] = []) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let groups = Dictionary(grouping: new, by: { Self.floor($0.start, Self.day) })
        for day in Set(groups.keys).union(gone.map { Self.floor($0, Self.day) }).union(cleared.map(\.lowerBound)) {
            let file = file(day), there = FileManager.default.fileExists(atPath: file.path), old = there ? try read(file) : Day()
            let all = Dictionary((old.quarters.filter { !gone.contains($0.start) } + (groups[day] ?? [])).map { ($0.start, $0) }) { old, new in replacing ? new : old }.values.sorted { $0.start < $1.start }
            let strange = cleared.contains { $0.lowerBound == day } ? [] : old.strange
            guard !all.isEmpty || !strange.isEmpty else { if there { try FileManager.default.removeItem(at: file) }; continue }
            let lines = try all.map { try JSONSerialization.data(withJSONObject: Self.json($0), options: [.sortedKeys, .withoutEscapingSlashes]) + Data([10]) }
            try PrivateFile.replace(file, with: (strange.map { $0.last == 10 ? $0 : $0 + Data([10]) } + lines).reduce(Data(), +))
        }
    }

    // MARK: A line

    static func json(_ one: Quarter) -> [String: Any] {
        var out: [String: Any] = ["start": SummaryInput.stamp(Limits.date(one.start)), "away_after_minutes": one.minutes]
        guard let line = one.line else { out[one.state == .deleted ? "deleted" : "damaged"] = true; return out }
        /// Seconds from the beginning.
        func at(_ time: Int64) -> Double { Double(time - one.start) / 1_000_000 }
        func pairs(_ all: [Range<Int64>]) -> [[Double]] { all.map { [at($0.lowerBound), at($0.upperBound)] } }
        out["basis"] = ["since": Limits.text(one.basis.since, .gmt), "files": one.basis.files, "rows": one.basis.rows] as [String: Any]
        out["counting"] = one.counting
        out["present"] = pairs(line.present)
        out["away"] = pairs(line.away)
        out["in_front"] = line.shown.map { shown -> [String: Any] in
            var item: [String: Any] = ["from": at(shown.span.lowerBound), "to": at(shown.span.upperBound)]
            if case .app(let app, let site) = shown.front { item["app"] = app; item["site"] = site } else { item["recorded"] = false }
            return item
        }
        out["gaps"] = line.gaps.map { gap -> [String: Any] in
            ["from": at(gap.span.lowerBound), "to": at(gap.span.upperBound), "why": gap.why.rawValue].merging(gap.missing.isEmpty ? [:] : ["not_recorded": gap.missing.sorted()]) { own, _ in own }
        }
        struct Key: Hashable { let minute: Int64, app: String? }
        out["counts"] = Dictionary(grouping: line.acts, by: { Key(minute: $0.key.minute, app: $0.key.app) }).sorted { ($0.key.minute, $0.key.app ?? "") < ($1.key.minute, $1.key.app ?? "") }.map { key, acts -> [String: Any] in
            var item: [String: Any] = ["minute": (key.minute - one.start) / Timeline.minute, "acts": Dictionary(uniqueKeysWithValues: acts.map { ($0.key.name, $0.value) })]
            item["app"] = key.app
            return item
        }
        return out
    }

    /// Nil where it does not even say what time it is about.
    private static func quarter(_ row: [String: Any]) -> Quarter? {
        guard let begin = (row["start"] as? String).flatMap(Query.date).map(Limits.micros), begin == start(begin) else { return nil }
        func damaged() -> Quarter { Quarter(start: begin, minutes: 0, state: .damaged) }
        guard let minutes = row["away_after_minutes"] as? Int else { return damaged() }
        let basis = row["basis"] as? [String: Any]
        let since = (basis?["since"] as? String).flatMap(Query.date).map(Limits.micros)
        let files = basis?["files"] as? [String: Int], rows = basis?["rows"] as? Int
        let state: State
        if row["deleted"] as? Bool == true {
            // A deletion marker deliberately has no counts or source files.
            state = .deleted
        } else {
            guard since != nil, files != nil, rows != nil, let line = timeline(row, begin) else { return damaged() }
            state = .kept(line)
        }
        return Quarter(start: begin, minutes: minutes, state: state,
                       basis: .init(since: since ?? 0, files: files ?? [:], rows: rows ?? 0),
                       counting: row["counting"] as? Int ?? 1)
    }

    private static func timeline(_ row: [String: Any], _ begin: Int64) -> Timeline? {
        func span(_ from: Any?, _ to: Any?) -> Range<Int64>? {
            guard let from = Sent.number(from), let to = Sent.number(to), (0...900).contains(from), (from...900).contains(to) else { return nil }
            return begin + Int64((from * 1_000_000).rounded()) ..< begin + Int64((to * 1_000_000).rounded())
        }
        /// All of them or nothing.
        func every<A, B>(_ list: Any?, _ read: (A) -> B?) -> [B]? {
            guard let list = list as? [A] else { return nil }
            let out = list.compactMap(read)
            return out.count == list.count ? out : nil
        }
        func pair(_ one: [Any]) -> Range<Int64>? { one.count == 2 ? span(one[0], one[1]) : nil }
        guard let present = every(row["present"], pair), let away = every(row["away"], pair),
              let shown = every(row["in_front"], { (item: [String: Any]) -> Timeline.Shown? in
                  guard let span = span(item["from"], item["to"]) else { return nil }
                  if let app = item["app"] as? String { return .init(span: span, front: .app(app, site: item["site"] as? String)) }
                  return item["recorded"] as? Bool == false ? .init(span: span, front: .unrecorded) : nil
              }),
              let gaps = every(row["gaps"], { (item: [String: Any]) -> Timeline.Gap? in
                  guard let span = span(item["from"], item["to"]), let why = (item["why"] as? String).flatMap(Timeline.Why.init) else { return nil }
                  return .init(span: span, why: why, missing: Set(item["not_recorded"] as? [String] ?? []))
              }),
              let counts = row["counts"] as? [[String: Any]] else { return nil }
        var line = Timeline(present: present, away: away, shown: shown, gaps: gaps)
        for item in counts {
            guard let minute = item["minute"] as? Int64, (0..<15).contains(minute), let acts = item["acts"] as? [String: Int] else { return nil }
            for (name, count) in acts { line.acts[.init(minute: begin + minute * Timeline.minute, app: item["app"] as? String, name: name)] = count }
        }
        return line
    }
}

extension Statistics {
    /// The last rows, and the timer that tells about the minute before, can
    /// still be on their way. And a file of ten minutes has to be over.
    static let settling: Int64 = 180_000_000
    /// Up to where everything is over by now.
    static func over(_ now: Int64) -> Int64 {
        let closed = StatisticsStore.floor(now - settling, 600_000_000)
        return StatisticsStore.start(closed)
    }

    /// Quarters of an hour that there is anything of, as whole ranges: also
    /// where only a row is left and nothing says that it was recorded then.
    static func recorded(_ live: URL, _ span: Range<Int64>) -> [Range<Int64>] {
        guard let begin = beginning(live), begin < span.upperBound else { return [] }
        let span = StatisticsStore.start(max(begin, span.lowerBound)) ..< span.upperBound
        var all = Coverage.spans(live, span).filter { ![.nothing, .erased].contains($0.state) }.map { $0.from ..< $0.to }
        for run in runs(live) {
            all += ((try? FileManager.default.contentsOfDirectory(atPath: live.path + "/" + run + "/segments")) ?? []).compactMap { Erase.segmentStart($0).map(Limits.micros) }.map { $0 ..< $0 + 600_000_000 }.filter { $0.overlaps(span) }
        }
        all += sidecars(live, span, check: {}).map { $0 ..< $0 + 1 }
        return Spans.merged(all.map { StatisticsStore.start($0.lowerBound) ..< StatisticsStore.start($0.upperBound - 1) + StatisticsStore.quarter })
    }

    /// Those that are over, have records and are not kept yet, the oldest first.
    static func pending(_ live: URL, _ store: StatisticsStore, _ span: Range<Int64>, now: Int64) throws -> [Range<Int64>] {
        let last = min(StatisticsStore.start(span.upperBound), over(now))
        guard span.lowerBound < last else { return [] }
        let whole = recorded(live, span.lowerBound ..< last).map { $0.clamped(to: Int64.min ..< last) }.filter { !$0.isEmpty }
        return Spans.without(whole, Spans.merged(try store.quarters(span.lowerBound ..< last).map(\.span)))
    }

    /// Makes them and keeps them, a day at most at a time. What was not read
    /// in full, or has no safe place, is not kept, and that is thrown at the end.
    static func keep(_ live: URL, _ store: StatisticsStore, _ spans: [Range<Int64>]) throws {
        var problem: Error?
        for part in days(spans) {
            do {
                try autoreleasepool {
                    guard try store.contents(part).strange.isEmpty else { throw StatisticsStore.Unreadable(file: store.folder) }
                    try store.put(quarters(live, part, rule: rule(store.folder)), replacing: false)
                }
            } catch { problem = problem ?? error }
        }
        if let problem { throw problem }
    }

    /// Counts those once more that were kept when a paste of a program still
    /// passed for one of the user, by the rule they have, where all is there
    /// that they were made from. What somebody deleted or changed meanwhile
    /// stays as it is now. Throws where some are left that can be tried again.
    /// Only the checks do something in `meanwhile`.
    static func recount(_ live: URL, _ store: StatisticsStore, meanwhile: () throws -> Void = {}) throws {
        let old = try store.quarters(.min / 4 ..< .max / 4).filter { one in
            guard one.counting < 2, let acts = one.line?.acts.keys else { return false }
            return acts.contains { $0.name == "paste" } && acts.contains { $0.name == posted }
        }
        let complete = whole(old, live)
        var problem: Error?
        for (minutes, all) in Dictionary(grouping: old.filter { complete.contains($0.start) }, by: \.minutes) {
            let before = Dictionary(all.map { ($0.start, $0) }) { a, _ in a }
            for part in days(Spans.merged(all.map(\.span))) {
                do {
                    try autoreleasepool {
                        let made = try quarters(live, part, rule: AwayRule(minutes: minutes)).filter { before[$0.start] != nil }
                        try meanwhile()
                        try StatisticsStore.alone {
                            let now = Dictionary(try store.quarters(part).map { ($0.start, $0) }) { a, _ in a }
                            let same = made.filter { now[$0.start] == before[$0.start] }, sound = whole(same, live)
                            try store.write(same.filter { sound.contains($0.start) })
                            if sound.count < same.count { throw StatisticsStore.Stale() }
                        }
                    }
                } catch { problem = problem ?? error }
            }
        }
        if let problem { throw problem }
    }

    /// Throws where not all of the records could be read.
    static func quarters(_ live: URL, _ span: Range<Int64>, rule: AwayRule) throws -> [StatisticsStore.Quarter] {
        let made = made(live, span, rule: rule, check: {})
        if let file = made.unread.first { throw StatisticsStore.Unreadable(file: live.appendingPathComponent(file)) }
        return stride(from: span.lowerBound, to: span.upperBound, by: Int64.Stride(StatisticsStore.quarter)).compactMap { start in
            let span = start ..< start + StatisticsStore.quarter, line = made.line.part(span)
            guard !line.isEmpty else { return nil }
            return .init(start: start, minutes: rule.minutes, state: .kept(line), basis: made.basis(span, rule))
        }
    }

    static func days(_ spans: [Range<Int64>]) -> [Range<Int64>] {
        let day = StatisticsStore.day
        return spans.flatMap { span in stride(from: span.lowerBound, to: span.upperBound, by: Int64.Stride(day)).map { $0 ..< min($0 + day, span.upperBound) } }
    }

    // MARK: Deleting, and making them again

    enum Action: String, Sendable {
        case delete
        /// Those that go by another rule, by the one that counts now, as long as all is there that they were made from.
        case rule
        /// Everything as the records are now. Where there are none left, there are no statistics after that either.
        case records
    }
    /// What the user agrees to, in whole quarters of an hour that touch a time.
    struct Change: Equatable, Sendable {
        let action: Action, span: Range<Int64>
        /// The rule that they would be made with.
        let minutes: Int
        /// Deleted, or replaced by others.
        var goes = 0
        /// Of these, those that would be made from fewer records than before.
        var fewer = 0
        /// Kept now, and nothing after that, since there are no records of it.
        var vanish = 0
        /// Deleted by the user before, and back after that.
        var returns = 0
        /// Not changed: what they were made from is not all there any more, or they cannot be understood.
        var stays = 0
        /// Days with a line that nobody can place, which stays since the time does not cover all of the day.
        var strange = 0
        /// Of all that would be written, so that nothing else is.
        var mark = ""
        var isEmpty: Bool { goes + vanish + returns == 0 && mark.isEmpty }

        /// For an AI, which tells the user.
        var told: String {
            let from = SummaryInput.stamp(Limits.date(span.lowerBound)), to = SummaryInput.stamp(Limits.date(span.upperBound)), what: String
            switch action {
            case .delete: what = "the statistics of \(goes) quarters of an hour go for good. Raw records and summaries stay. They are not made again by themselves, only by recompute_statistics with by records, as far as there are records then."
            case .rule: what = "\(goes) quarters of an hour that go by another rule are replaced by what the same records give with \(minutes) minutes as the rule." + (stays > 0 ? " \(stays) keep their figures and their old rule, since the records they were made from are not all there any more, or they cannot be read." : "")
            case .records: what = "\(goes) quarters of an hour are replaced by what the raw records give now, with \(minutes) minutes as the rule" + (fewer > 0 ? ", \(fewer) of them from fewer records than before" : "") + "." + (vanish > 0 ? " \(vanish) disappear, since there are no records of them any more." : "") + (returns > 0 ? " \(returns) that the user deleted come back." : "")
            }
            return "From \(from) to \(to), in whole quarters of an hour, " + what + (action == .delete ? "" : " The old figures cannot be brought back.") + (strange > 0 ? " On \(strange) days there is a damaged line that nobody can place. It stays unless the whole day (UTC) is named." : "")
        }
    }
    /// With what there is to write for it. Nothing is written before all is made.
    struct Plan: Sendable {
        var change: Change
        fileprivate var puts = [StatisticsStore.Quarter](), gone = Set<Int64>(), cleared = [Range<Int64>]()
        /// What was there when it was made.
        fileprivate var seen = [StatisticsStore.Quarter](), strange = [Range<Int64>]()
        /// Looks once more whether all is as it was, and writes, with nobody in between.
        func carryOut(_ store: StatisticsStore, _ live: URL) throws {
            try StatisticsStore.alone {
                let current = try store.contents(change.span)
                guard current.quarters == seen, current.strange == strange else { throw StatisticsStore.Stale() }
                if change.action != .delete {
                    guard Statistics.rule(store.folder).minutes == change.minutes, Statistics.whole(puts, live).count == puts.count else { throw StatisticsStore.Stale() }
                }
                try store.write(puts, gone: gone, cleared: cleared)
            }
        }
    }

    static func plan(_ action: Action, _ live: URL, _ store: StatisticsStore, _ asked: Range<Int64>, now: Int64) throws -> Plan {
        let inventory = try store.inventory()
        let rule = rule(store.folder), first = min(beginning(live) ?? .max, inventory.first?.day.lowerBound ?? .max, asked.upperBound - 1)
        let from = StatisticsStore.start(max(asked.lowerBound, first)), end = StatisticsStore.start(now - 1) + StatisticsStore.quarter
        let span = from ..< max(from, StatisticsStore.start(min(asked.upperBound, now) - 1) + StatisticsStore.quarter)
        var out = Plan(change: Change(action: action, span: span, minutes: rule.minutes))
        (out.seen, out.strange) = try store.contents(span, in: inventory)
        for day in out.strange {
            // Nobody knows what such a line is about but the day.
            if action != .rule, span.lowerBound <= max(day.lowerBound, first), span.upperBound >= min(day.upperBound, end) { out.cleared.append(day) } else { out.change.strange += 1 }
        }
        let open = action == .delete ? try pending(live, store, span, now: now) : []
        for part in days([span]) {
            try autoreleasepool {
                let there = Dictionary(out.seen.filter { part.contains($0.start) }.map { ($0.start, $0) }) { a, _ in a }
                switch action {
                case .delete:
                    let starts = there.values.filter { $0.state != .deleted }.map(\.start) + open.filter { $0.overlaps(part) }.flatMap { stride(from: $0.lowerBound, to: $0.upperBound, by: Int64.Stride(StatisticsStore.quarter)) }.filter { part.contains($0) }
                    out.change.goes += starts.count
                    out.puts += starts.sorted().map { .init(start: $0, minutes: rule.minutes, state: .deleted) }
                case .rule:
                    let old = there.values.filter { $0.state != .deleted && $0.minutes != rule.minutes }.sorted { $0.start < $1.start }
                    guard !old.isEmpty else { return }
                    let complete = Statistics.whole(old, live), whole = old.filter { complete.contains($0.start) }
                    let made = Dictionary(uniqueKeysWithValues: try days(Spans.merged(whole.map(\.span))).flatMap { try quarters(live, $0, rule: rule) }.map { ($0.start, $0) })
                    for one in whole { if let next = made[one.start] { out.puts.append(next); out.change.goes += 1 } }
                    out.change.stays += old.count - whole.filter { made[$0.start] != nil }.count
                case .records:
                    // Those that are over. What still goes on is made by itself.
                    let made = Dictionary(uniqueKeysWithValues: try Spans.both(recorded(live, part), [part.clamped(to: Int64.min ..< max(Int64.min + 1, over(now)))].filter { !$0.isEmpty }).flatMap { try quarters(live, $0, rule: rule) }.map { ($0.start, $0) })
                    let complete = Statistics.whole(Array(there.values), live)
                    for (start, old) in there.sorted(by: { $0.key < $1.key }) {
                        guard let next = made[start] else {
                            if old.state != .deleted { out.gone.insert(start); out.change.vanish += 1 }
                            continue
                        }
                        guard next != old else { continue }
                        out.puts.append(next)
                        if old.state == .deleted { out.change.returns += 1; continue }
                        out.change.goes += 1
                        if old.line != nil, !complete.contains(start) { out.change.fewer += 1 }
                    }
                }
            }
        }
        if !(out.puts.isEmpty && out.gone.isEmpty && out.cleared.isEmpty) {
            let lines = try out.puts.map { try JSONSerialization.data(withJSONObject: StatisticsStore.json($0), options: .sortedKeys) }
            out.change.mark = Records.digest(lines.reduce(Data(), +) + Data((out.gone.sorted().map { "\($0)" } + out.cleared.map { "\($0)" }).joined(separator: " ").utf8))
        }
        return out
    }
}

/// Keeps what is over, about once a minute and a little at a time, for as
/// long as the app runs. Nobody is asked and nothing is sent.
@MainActor @Observable
final class StatisticsKeeper {
    let live: URL, store: StatisticsStore
    /// Only the app that writes the records keeps figures of them.
    var allowed: () -> Bool = { true }
    /// Only the checks move this clock.
    var clock: () -> Date = { Date() }
    /// Everything before that is kept. Found out anew after a start.
    private(set) var through: Int64?
    /// Not all could be kept. It is tried again, and no records are deleted for being old until then.
    private(set) var isStuck = false
    private(set) var task: Task<Void, Never>?
    private var timer: Timer?
    /// Until what was counted in the old way is done. It is tried again with the next quarter, and nothing waits for it.
    private(set) var isRecounted = false

    init(live: URL, folder: URL) { (self.live, store) = (live, StatisticsStore(folder: folder)) }

    func begin() {
        let clock = Timer(timeInterval: 60, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        timer = clock
        RunLoop.main.add(clock, forMode: .common)
        tick()
    }

    func tick() {
        guard task == nil, allowed() else { return }
        let live = live, store = store, now = Limits.micros(clock()), from = through ?? .min / 4, recounted = isRecounted
        let to = Statistics.over(now)
        guard from < to else { return }
        task = Task { [weak self] in
            let (counted, done) = await Task.detached(priority: .background) { () -> (Bool, Bool) in
                autoreleasepool {
                    func works(_ work: () throws -> Void) -> Bool { do { try work(); return true } catch { return false } }
                    return (recounted || works { try Statistics.recount(live, store) },
                            works { try Statistics.keep(live, store, Statistics.pending(live, store, from ..< to, now: now)) })
                }
            }.value
            guard let self else { return }
            isRecounted = counted
            if done { through = to }
            if isStuck == done { isStuck = !done }
            task = nil
        }
    }

    func isDone(before time: Int64) -> Bool { through.map { $0 >= StatisticsStore.start(time) } ?? false }
}
