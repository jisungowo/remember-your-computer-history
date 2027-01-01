import SwiftUI

/// 所有时长都保留秒，不把不足一分钟的应用抹掉。只在显示长时段时省去秒。
func usageTime(_ sec: Int) -> String {
    if sec < 60 { return Words.statistics.secSec(sec: "\(sec)") }
    let hours = sec / 3600, minutes = sec / 60 % 60
    if hours == 0 { return Words.statistics.minutesMin(minutes: "\(minutes)") }
    return Words.statistics.hoursHr(hours: "\(hours)") + (minutes > 0 ? Words.statistics.minutesMin2(minutes: "\(minutes)") : "")
}

struct StatUse: Identifiable, Sendable {
    let id: String
    let seconds: Int
    var site: Bool
    var key: String { (site ? "site/" : "app/") + id }
    @MainActor var label: String { site ? id : App.name(id) }
}

struct StatGap: Sendable {
    let span: Range<Date>
    let reason: String
    let missing: [String]
    var presence: Bool { reason != "partly_recorded" || missing.contains("presence") }
    var title: String {
        switch reason {
        case "paused_by_the_user": return Words.statistics.recordingPaused
        case "records_deleted": return Words.statistics.recordsDeleted
        case "statistics_deleted_by_the_user": return Words.statistics.statisticsDeleted
        case "stored_statistics_unreadable": return Words.statistics.statisticsUnavailable
        case "partly_recorded":
            if presence { return Words.statistics.activityUnknown }
            if missing == ["interface"] { return Words.statistics.screenContentUnavailable }
            if missing == ["clipboard"] { return Words.statistics.clipboardUnavailable }
            return Words.statistics.someContentUnavailable
        default: return Words.statistics.noRecords2
        }
    }
}

/// The timeline contains disjoint intervals in chronological order. The
/// accumulated duration at the two edges gives the exact time in a column.
private struct DurationIndex: Sendable {
    private var parts = [(span: Range<Int64>, before: Int64)]()
    private var total: Int64 = 0
    private var ordered = true

    mutating func add(_ span: Range<Int64>) {
        guard !span.isEmpty else { return }
        if let last = parts.last, span.lowerBound < last.span.upperBound { ordered = false }
        parts.append((span, total))
        total += span.upperBound - span.lowerBound
    }

    private func through(_ time: Int64) -> Int64 {
        var low = 0, high = parts.count
        while low < high {
            let mid = low + (high - low) / 2
            if parts[mid].span.upperBound <= time { low = mid + 1 } else { high = mid }
        }
        guard low < parts.count else { return total }
        let part = parts[low]
        return part.before + max(0, time - part.span.lowerBound)
    }

    func time(in span: Range<Int64>) -> Int64 {
        // An out-of-order file still has the same semantics as Figures.
        guard ordered else {
            return parts.reduce(0) { sum, part in
                let clipped = part.span.clamped(to: span)
                return sum + (clipped.upperBound - clipped.lowerBound)
            }
        }
        return through(span.upperBound) - through(span.lowerBound)
    }
}

/// Read the complete shared figures. Only round once, after adding up all the intersecting stretches.
struct StatPeriod: Sendable {
    let span: Range<Date>, present: Int, away: Int, unknown: Int, longest: Int, rule: Int
    let apps: [StatUse], sites: [StatUse]
    let counts: [String:Int], clips: Int, unreadClips: Int
    let stretches: [(span: Range<Date>, seconds: Int)]
    let gaps: [StatGap], brief: Int, unreadable: Int
    let unrecorded: Int, unnamed: Int, provisionalFrom: Date?, differentRules: Bool, changed: Bool

    private var active = DurationIndex(), inactive = DurationIndex()
    private var foreground = [String: DurationIndex]()
    let rules: [(span: Range<Date>, minutes: Int)]
    let changedRanges: [Range<Date>]

    private static func seconds(_ micros: Int64) -> Int { Int((Double(micros) / 1_000_000).rounded()) }
    init(_ value: Figures, shown: [Timeline.Shown]) {
        func dates(_ range: Range<Int64>) -> Range<Date> { Limits.date(range.lowerBound)..<Limits.date(range.upperBound) }
        let seconds = Self.seconds
        span = dates(value.span)
        present = seconds(value.present)
        away = seconds(value.away)
        unknown = seconds(value.unknown)
        longest = seconds(value.stretches.map { $0.upperBound - $0.lowerBound }.max() ?? 0)
        rule = value.rule.minutes
        counts = value.counts
        clips = value.clipboard
        unreadClips = value.missed
        stretches = value.stretches.reversed().map { (dates($0), seconds($0.upperBound - $0.lowerBound)) }
        apps = value.apps.map { StatUse(id: $0.app, seconds: seconds($0.time), site: false) }
        sites = value.sites.map { StatUse(id: $0.site, seconds: seconds($0.time), site: true) }
        gaps = value.gaps.reversed().map { StatGap(span: dates($0.span), reason: $0.why.rawValue, missing: $0.missing.sorted()) }
        for stretch in value.stretches { active.add(stretch) }
        for stretch in value.awayStretches { inactive.add(stretch) }
        for item in shown {
            guard case .app(let app, let site) = item.front else { continue }
            foreground["app/" + app, default: DurationIndex()].add(item.span)
            if let site { foreground["site/" + site, default: DurationIndex()].add(item.span) }
        }
        brief = seconds(Spans.total(value.brief))
        unreadable = value.unread
        unrecorded = seconds(value.unrecorded)
        unnamed = seconds(value.unnamed)
        provisionalFrom = value.open.map { Limits.date(max($0, value.span.lowerBound)) }
        rules = value.others.map { (dates($0.span), $0.minutes) }
        changedRanges = value.bare.map(dates)
        differentRules = !rules.isEmpty
        changed = !changedRanges.isEmpty
    }

    func duration(_ range: Range<Date>, focus: StatUse? = nil) -> Int {
        let part = range.clamped(to: span)
        guard !part.isEmpty else { return 0 }
        if focus == nil, part == span { return present }
        let limits = Limits(part)
        let bounds = limits.from..<limits.to
        if let focus { return Self.seconds(foreground[focus.key]?.time(in: bounds) ?? 0) }
        return Self.seconds(active.time(in: bounds))
    }

    /// A pause and a deletion can cover a whole column together.
    /// Even a fraction of a second of known presence or absence counts.
    func unavailable(_ range: Range<Date>) -> Bool {
        let measured = range.clamped(to: span)
        guard !measured.isEmpty else { return false }
        let edges = Limits(measured)
        let part = edges.from..<edges.to
        return active.time(in: part) == 0 && inactive.time(in: part) == 0
    }

    /// 仅在同一个原因覆盖整个已过去的区间时，用这个原因说明数据不可用。
    func missingThroughout(_ range: Range<Date>) -> StatGap? {
        let measured = range.clamped(to:span)
        guard !measured.isEmpty else { return nil }
        return gaps.first { $0.presence && $0.span.lowerBound <= measured.lowerBound && $0.span.upperBound >= measured.upperBound }
    }
    func use(_ key: String?) -> StatUse? {
        guard let key else { return nil }
        return (key.hasPrefix("site/") ? sites : apps).first { $0.key == key }
    }
}

struct StatsRequest: Equatable {
    let span: Range<Date>
    @MainActor init(_ store: DesktopStore) {
        if store.page != .stats, store.scale == .day {
            span = HistoryDay.date(store.day, relativeTo:store.today)..<HistoryDay.date(store.day + 1, relativeTo:store.today)
        } else { span = store.interval }
    }
}

/// A range and all of its columns belong to a single version. Keep a
/// previous result visible during refresh, but never reuse it for a new one.
@MainActor @Observable final class StatsSource {
    private(set) var request: StatsRequest?
    private(set) var period: StatPeriod?
    private(set) var issue: String?
    @ObservationIgnored private var ticket = UUID()
    @ObservationIgnored private var version = -1
    @ObservationIgnored private var cache = [(span: Range<Date>, period: StatPeriod)]()

    func invalidate() {
        ticket = UUID()
        request = nil
        period = nil
        issue = nil
        cache = []
    }

    func forget(_ gone: (Range<Date>) -> Bool) -> Bool {
        cache.removeAll { gone($0.span) }
        guard let request, gone(request.span) else { return false }
        invalidate()
        return true
    }

    func shown(_ store: DesktopStore) -> StatPeriod? {
        request == StatsRequest(store) ? period : nil
    }

    func load(_ next: StatsRequest, version: Int, now: Date,
              read: (Range<Date>) async throws -> StatPeriod = DesktopQuery.stats) async {
        guard !Task.isCancelled else { return }
        let mine = UUID()
        ticket = mine
        if self.version != version {
            cache = []
            self.version = version
        }
        if next != request {
            request = next
            period = nil
        }
        issue = nil
        guard next.span.lowerBound < now, !next.span.isEmpty else { period = nil; return }
        if let known = cache.first(where: { $0.span == next.span }) {
            if period == nil { period = known.period }
            return
        }
        do {
            let value = try await read(next.span)
            guard ticket == mine, !Task.isCancelled else { return }
            // A few nearby visits can share the most recent snapshot.
            if cache.count == 4 { cache.removeFirst() }
            cache.append((next.span, value))
            period = value
        } catch {
            guard ticket == mine, !Task.isCancelled else { return }
            period = nil
            issue = error.localizedDescription
        }
    }
}
