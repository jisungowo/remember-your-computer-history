import Foundation

/// The figures of a time, as the window, the command and the AIs get them.
struct Figures: Equatable, Sendable {
    struct App: Equatable, Sendable {
        let app: String
        var time: Int64 = 0, counts = [String: Int]()
    }
    struct Site: Equatable, Sendable { let site: String; var time: Int64 = 0 }
    /// Whole minutes, or until now.
    let span: Range<Int64>
    let rule: AwayRule
    var present: Int64 = 0, away: Int64 = 0
    /// Neither, since nothing says so.
    var unknown: Int64 = 0
    /// One without a break, however often the application changed.
    var stretches = [Range<Int64>]()
    let awayStretches: [Range<Int64>]
    /// The one with the most time first.
    var apps = [App](), sites = [Site]()
    /// While somebody was present: something that is not recorded was in front, or nobody knows what.
    var unrecorded: Int64 = 0, unnamed: Int64 = 0
    /// Of all applications together.
    var counts = [String: Int]()
    var clipboard = 0, missed = 0, unrecordedActs = 0
    var gaps = [Timeline.Gap]()
    var open: Int64?
    /// Kept from a time when another rule counted, and not made again since.
    struct Other: Equatable, Sendable { var span: Range<Int64>, minutes: Int }
    var others = [Other]()
    /// Kept, and not all is there any more that they were made from.
    var bare = [Range<Int64>]()
    /// Files of records that could not be read, so that the figures are too low.
    var unread = 0
    /// Moments of a few seconds in which not everything was recorded.
    var brief = [Range<Int64>]()

    init(_ line: Timeline, _ span: Range<Int64>, rule: AwayRule) {
        (self.span, self.rule) = (span, rule)
        // A window that could not be read for a moment happens all the time. That is only summed up.
        func isBrief(_ gap: Timeline.Gap) -> Bool { gap.why == .partly && gap.span.upperBound - gap.span.lowerBound < 10_000_000 }
        awayStretches = line.away
        (stretches, gaps, open) = (line.present, line.gaps.filter { !isBrief($0) }, line.open)
        brief = line.gaps.filter(isBrief).map(\.span)
        (present, away) = (Spans.total(line.present), Spans.total(line.away))
        unknown = span.upperBound - span.lowerBound - present - away
        var apps = [String: App](), sites = [String: Site]()
        for one in line.shown {
            let time = one.span.upperBound - one.span.lowerBound
            switch one.front {
            case .unrecorded: unrecorded += time
            case .app(let app, let site):
                apps[app, default: App(app: app)].time += time
                if let site { sites[site, default: Site(site: site)].time += time }
            }
        }
        unnamed = present - unrecorded - apps.values.reduce(0) { $0 + $1.time }
        for (act, count) in line.acts {
            switch act.name {
            case Statistics.clipboard: clipboard += count
            case Statistics.missed: missed += count
            case Statistics.unrecorded: unrecordedActs += count
            default:
                counts[act.name, default: 0] += count
                if let app = act.app { apps[app, default: App(app: app)].counts[act.name, default: 0] += count }
            }
        }
        self.apps = apps.values.sorted { ($0.time, $0.counts.values.reduce(0, +), $1.app) > ($1.time, $1.counts.values.reduce(0, +), $0.app) }
        self.sites = sites.values.sorted { ($0.time, $1.site) > ($1.time, $0.site) }
    }
}

extension Statistics {
    /// The rule that counts now, from a file of its own, since those who ask
    /// from outside do not see the settings of the app.
    static let ruleFile = "rule.json"
    static func rule(_ folder: URL) -> AwayRule {
        (try? PrivateFile.read(folder.appendingPathComponent(ruleFile))).flatMap { try? JSONDecoder().decode(AwayRule.self, from: $0) }.flatMap { AwayRule.allowed.contains($0.minutes) ? $0 : nil } ?? AwayRule()
    }
    static func set(_ rule: AwayRule, _ folder: URL) throws {
        guard AwayRule.allowed.contains(rule.minutes) else { throw PrivateFile.invalid }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try StatisticsStore.alone { try PrivateFile.replace(folder.appendingPathComponent(ruleFile), with: JSONEncoder().encode(rule)) }
    }

    /// Whole minutes, so that the same time gives the same figures however it
    /// is asked for, and nothing after now.
    static func whole(_ from: Date, _ to: Date, now: Date) -> Range<Int64>? {
        let minute = Timeline.minute, now = Limits.micros(now), from = Int64((Double(Limits.micros(from)) / Double(minute)).rounded(.down)) * minute
        let to = min(Int64((Double(min(Limits.micros(to), now)) / Double(minute)).rounded(.up)) * minute, now)
        return from < to ? from ..< to : nil
    }

    /// The beginning of the first session.
    static func beginning(_ live: URL) -> Int64? { beginning(live, check: {}) }
    private static func beginning(_ live: URL, check: () throws -> Void) rethrows -> Int64? {
        let folders = (try? FileManager.default.contentsOfDirectory(atPath: live.path)) ?? []
        var first: Int64?
        for folder in folders where UUID(uuidString: folder) != nil {
            try check()
            if let run = Query.run(in: live.appendingPathComponent(folder)) {
                first = min(first ?? .max, Limits.micros(run.started))
            }
        }
        return first
    }

    /// Any time, up to now: what is kept of it, and the rest from the
    /// records, a day at a time and several at once.
    static func figures(_ live: URL, _ folder: URL, _ span: Range<Int64>, now: Date) -> Figures {
        report(live, folder, span, now: now, check: {}).figures
    }

    /// The chart needs the exact foreground intervals behind the totals,
    /// not a new disk query for each column. The other readers drop them.
    static func report(_ live: URL, _ folder: URL, _ span: Range<Int64>, now: Date,
                       check: @Sendable () throws -> Void) rethrows -> (figures: Figures, shown: [Timeline.Shown]) {
        try check()
        let rule = rule(folder), now = Limits.micros(now), store = StatisticsStore(folder: folder)
        func unavailable() -> (Figures, [Timeline.Shown]) {
            let unknown = Timeline(gaps: [.init(span: span, why: .unreadable)])
            return (Figures(unknown, span, rule: rule), [])
        }
        guard let inventory = try? store.inventory(check: check) else {
            try check()
            return unavailable()
        }
        // Nothing was recorded before the first session, however far back that is.
        let first = try beginning(live, check: check) ?? .max / 2
        let begin = min(max(span.lowerBound, StatisticsStore.start(min(first, inventory.first?.day.lowerBound ?? .max))), span.upperBound)
        var parts = [(span: Range<Int64>, line: Timeline)](), others = [Figures.Other](), bare = [Range<Int64>]()
        if span.lowerBound < begin { parts.append((span.lowerBound ..< begin, Timeline(gaps: [.init(span: span.lowerBound ..< begin, why: .nothing)]))) }
        func blank(_ span: Range<Int64>, _ why: Timeline.Why) { parts.append((span, Timeline(gaps: [.init(span: span, why: why)]))) }
        // One file that cannot be read is said to be so, and is no reason to miss the others.
        var kept = [Range<Int64>]()
        let requested = begin..<span.upperBound
        let files = Dictionary(grouping: inventory.filter { $0.day.overlaps(requested) }, by: \.day)
        var checked = [StatisticsStore.Quarter]()
        for (date, entries) in files.sorted(by: { $0.key.lowerBound < $1.key.lowerBound }) {
            try check()
            let day = date.clamped(to: requested)
            do {
                let (all, strange) = try store.contents(day, in: entries, check: check)
                for one in all {
                    let part = one.span.clamped(to: day)
                    kept.append(part)
                    guard let line = one.line else { blank(part, one.state == .deleted ? .deleted : .unreadable); continue }
                    parts.append((part, line.part(part)))
                    checked.append(one)
                    guard one.minutes != rule.minutes else { continue }
                    if let last = others.last, last.minutes == one.minutes, last.span.upperBound == part.lowerBound { others[others.count - 1].span = last.span.lowerBound ..< part.upperBound } else { others.append(.init(span: part, minutes: one.minutes)) }
                }
                // What is not kept there can be something that the user deleted.
                for one in strange {
                    let hidden = Spans.without([one.clamped(to: day)], Spans.merged(all.map { $0.span.clamped(to: day) }))
                    kept += hidden
                    for part in hidden { blank(part, .unreadable) }
                }
            } catch {
                kept.append(day)
                blank(day, .unreadable)
            }
        }
        // Checking the basis reads the session sidecars. Do that once
        // across the entire request, including its first and last quarters.
        try check()
        let complete = try whole(checked, live, check: check)
        for one in checked where !complete.contains(one.start) { bare.append(one.span.clamped(to: requested)) }
        let rest = days(Spans.without([begin ..< span.upperBound].filter { !$0.isEmpty }, Spans.merged(kept)))
        var done = [Made?](repeating: nil, count: rest.count)
        done.withUnsafeMutableBufferPointer { done in
            nonisolated(unsafe) let done = done
            // Bound simultaneous file scans, including for a long range.
            let workers = min(rest.count, 4)
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                for i in stride(from: worker, to: rest.count, by: workers) {
                    let recent = now - rest[i].upperBound < rule.micros + settling
                    do { done[i] = try made(live, rest[i], rule: rule, now: recent ? now : nil, check: check) }
                    catch { return }
                }
            }
        }
        // GCD workers stop independently. Never publish a partial total.
        try check()
        guard done.allSatisfy({ $0 != nil }) else { return unavailable() }
        parts += zip(rest, done).compactMap { span, made in made.map { (span, $0.line) } }
        var line = Timeline()
        for part in parts.sorted(by: { $0.span.lowerBound < $1.span.lowerBound }) {
            try check()
            line.add(part.line)
        }
        var out = Figures(line, span, rule: rule)
        (out.others, out.bare, out.unread) = (others, Spans.merged(bare), done.compactMap { $0?.unread }.reduce(Set()) { $0.union($1) }.count)
        return (out, line.shown)
    }
}

extension Query {
    /// Next to the summaries.
    var statistics: URL { summaries.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Statistics") }

    /// Today, if nothing else is asked for.
    func figures(_ ask: Ask, limit: Int) throws -> [String: Any] {
        guard (1...100).contains(limit) else { throw Problem("invalid_limit") }
        let now = now()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        guard ask.since != nil || ask.before == nil else { throw Problem("since_is_missing") }
        guard let span = Statistics.whole(ask.since ?? calendar.startOfDay(for: now), ask.before ?? now, now: now) else { throw Problem("since_is_in_the_future") }
        return answer(Statistics.figures(root, statistics, span, now: now), limit, now: now)
    }

    func answer(_ all: Figures, _ limit: Int, now: Date) -> [String: Any] {
        func seconds(_ micros: Int64) -> Int { Int((Double(micros) / 1_000_000).rounded()) }
        func edges(_ span: Range<Int64>) -> [String: Any] { ["from": time(span.lowerBound, whole: true), "to": time(span.upperBound, whole: true), "seconds": seconds(span.upperBound - span.lowerBound)] }
        /// The first or the last of them, and how many more there are.
        func some<T>(_ list: [T], latest: Bool = false, _ tell: (T) -> [String: Any]) -> [String: Any] {
            let part = latest ? Array(list.suffix(limit).reversed()) : Array(list.prefix(limit))
            return ["omitted": list.count - part.count, "results": part.map(tell)]
        }
        var out: [String: Any] = ["now": time(Limits.micros(now), whole: true), "zone": zone.identifier, "from": time(all.span.lowerBound, whole: true), "to": time(all.span.upperBound, whole: true),
                                  "seconds": seconds(all.span.upperBound - all.span.lowerBound), "whole_minutes": "from and to are what was counted: the time that was asked for, widened to whole minutes and not beyond now."]
        out["estimate"] = ["what": "All seconds, at_computer and applications. counts are counted, not estimated.", "rule": all.rule.text, "away_after_minutes": all.rule.minutes] as [String: Any]
        if !all.others.isEmpty { out["by_another_rule"] = some(all.others, latest: true) { edges($0.span).merging(["away_after_minutes": $0.minutes]) { own, _ in own } } }
        if !all.bare.isEmpty { out["records_changed_since"] = some(all.bare, latest: true, edges).merging(["what": "Kept statistics of times whose raw records were deleted since, all or in part. The figures are as they were made then, and cannot be checked against the records any more."]) { own, _ in own } }
        if all.unread > 0 { out["issues"] = ["unreadable_files": all.unread, "what": "Some records could not be read, so the figures are too low."] as [String: Any] }
        // The last moments can still turn out to be time away.
        out["provisional_from"] = all.open.map { time(max($0, all.span.lowerBound), whole: true) }
        out["at_computer"] = ["present_seconds": seconds(all.present), "away_seconds": seconds(all.away), "unknown_seconds": seconds(all.unknown),
                              "stretches": some(all.stretches, latest: true, edges).merging(["count": all.stretches.count, "longest_seconds": seconds(all.stretches.map { $0.upperBound - $0.lowerBound }.max() ?? 0)]) { own, _ in own }] as [String: Any]
        out["applications"] = some(all.apps) { ["app": $0.app, "seconds": seconds($0.time), "counts": $0.counts] }
        out["websites"] = some(all.sites) { ["site": $0.site, "seconds": seconds($0.time)] }
        out["not_recorded_in_front"] = ["seconds": seconds(all.unrecorded), "acts": all.unrecordedActs, "what": "Applications, websites and private windows that are not recorded, together. Which one it was is not known. acts are clicks, drags and scrolls that went there, by the difference of a counter that is read twice a minute. Keys are not among them."] as [String: Any]
        if seconds(all.unnamed) > 0 { out["unknown_in_front_seconds"] = seconds(all.unnamed) }
        out["counts"] = all.counts
        out["clipboard_changes"] = ["count": all.clipboard, "not_read": all.missed]
        if !all.brief.isEmpty { out["brief_gaps"] = ["count": all.brief.count, "seconds": seconds(Spans.total(all.brief)), "what": "Moments of less than ten seconds in which not everything was recorded, such as a window that did not answer. They are not listed one by one."] as [String: Any] }
        out["gaps"] = some(all.gaps, latest: true) { gap in edges(gap.span).merging(["why": gap.why.rawValue]) { own, _ in own }.merging(gap.missing.isEmpty ? [:] : ["not_recorded": gap.missing.sorted()]) { own, _ in own } }
        return out
    }
}
