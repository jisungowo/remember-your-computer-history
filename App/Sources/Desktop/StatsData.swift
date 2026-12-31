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

/// Read the complete shared figures. Only round once, after adding up all the intersecting stretches.
struct StatPeriod: Sendable {
    let span: Range<Date>, present: Int, away: Int, unknown: Int, longest: Int, rule: Int
    let apps: [StatUse], sites: [StatUse], omittedApps: Int, omittedSites: Int
    let counts: [String:Int], clips: Int, unreadClips: Int
    let stretches: [(span: Range<Date>, seconds: Int)], omittedStretches: Int
    let gaps: [StatGap], omittedGaps: Int, brief: Int, unreadable: Int
    let unrecorded: Int, unnamed: Int, provisionalFrom: Date?, differentRules: Bool, changed: Bool

    let figures: Figures
    let rules: [(span: Range<Date>, minutes: Int)]
    let changedRanges: [Range<Date>]

    private static func seconds(_ micros: Int64) -> Int { Int((Double(micros) / 1_000_000).rounded()) }
    init(_ value: Figures) {
        figures = value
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
        (omittedApps, omittedSites, omittedStretches, omittedGaps) = (0, 0, 0, 0)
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

    func duration(_ range: Range<Date>) -> Int? {
        let part = range.clamped(to: span)
        if part.isEmpty { return 0 }
        if part == span { return present }
        let limits = Limits(part)
        let bounds = limits.from..<limits.to
        return Self.seconds(figures.stretches.reduce(0) { sum, stretch in
            let clipped = stretch.clamped(to: bounds)
            return sum + clipped.upperBound - clipped.lowerBound
        })
    }
    /// 仅在同一个原因覆盖整个已过去的区间时，用这个原因说明数据不可用。
    func missingThroughout(_ range: Range<Date>) -> StatGap? {
        let measured = range.clamped(to:span)
        guard !measured.isEmpty else { return nil }
        return gaps.first { $0.presence && $0.span.lowerBound <= measured.lowerBound && $0.span.upperBound >= measured.upperBound }
    }
    func use(_ key: String?) -> StatUse? {
        guard let key else { return nil }
        return (apps + sites).first { $0.key == key }
    }
    func focused(_ row: StatUse) -> Int? {
        if let value = use(row.key) { return value.seconds }
        return (row.site ? omittedSites : omittedApps) == 0 ? 0 : nil
    }
}

struct StatsRequest: Equatable {
    let span: Range<Date>
    @MainActor init(_ store: DesktopStore) {
        if store.page != .stats, store.scale == .day {
            span = HistoryDay.start(store.day,0)..<HistoryDay.start(store.day,86400)
        } else { span = store.interval }
    }
}

@MainActor final class StatsSource: ObservableObject {
    @Published private(set) var request: StatsRequest?
    @Published private(set) var period: StatPeriod?
    @Published private(set) var issue: String?
    @Published private(set) var slices = [Range<Date>:StatPeriod]()
    @Published private(set) var failed = Set<Range<Date>>()
    private var cache = [Range<Date>:StatPeriod]()
    private var version = -1

    func invalidate() {
        request = nil
        period = nil
        issue = nil
        cache.removeAll()
        slices.removeAll()
        failed.removeAll()
    }
    func forget(_ gone: (Range<Date>) -> Bool) -> Bool {
        guard let request, gone(request.span) else { return false }
        invalidate()
        return true
    }

    func shown(_ store: DesktopStore) -> StatPeriod? {
        request == StatsRequest(store) ? period : nil
    }

    // 跨范围浏览时，沿用同一批次读到的完整小时或整天。鼠标移动不触发查询。
    func cached(_ span:Range<Date>) -> StatPeriod? { slices[span] ?? cache[span] }

    private func fetch(_ range: Range<Date>) async throws -> StatPeriod {
        if let known = cache[range] { return known }
        try Task.checkCancellation()
        let read = version, loaded = try await DesktopQuery.stats(range)
        try Task.checkCancellation()
        if version == read {
            if cache.count >= 128 { cache.removeAll(keepingCapacity:true) }
            cache[range] = loaded
        }
        return loaded
    }

    /// A newer version of the same figures takes the place of the ones shown
    /// once all of it is there, with the columns that were looked at.
    private func renew(_ next: StatsRequest, _ version: Int) async {
        do {
            try await Task.sleep(for: .milliseconds(100))
            let value = try await DesktopQuery.stats(next.span)
            var parts = [Range<Date>:StatPeriod]()
            while let range = slices.keys.first(where: { parts[$0] == nil }) { parts[range] = try await DesktopQuery.stats(range) }
            guard request == next, !Task.isCancelled else { return }
            self.version = version
            cache = parts.merging([next.span:value]) { $1 }
            period = value; slices = parts; issue = nil
            failed.removeAll()
        } catch {
            guard request == next, !Task.isCancelled else { return }
            // Old figures do not pass for new ones.
            period = nil; issue = error.localizedDescription
        }
    }

    func load(_ next: StatsRequest, version: Int, now: Date) async {
        if next == request && period != nil {
            if version != self.version { await renew(next, version) }
            return
        }
        if version != self.version { cache.removeAll(); self.version = version }
        request = next; issue = nil; period = cache[next.span]
        slices.removeAll(); failed.removeAll()
        guard period == nil, next.span.lowerBound < now, !next.span.isEmpty else { return }
        do {
            try await Task.sleep(for: .milliseconds(100))
            let value = try await fetch(next.span)
            if request == next, !Task.isCancelled { period = value }
        } catch {
            if request == next, !Task.isCancelled { issue = error.localizedDescription }
        }
    }

    /// 默认复用整段结果，只有高亮应用或网站、或整段明细不全时才读各柱。
    func breakdown(_ ranges: [Range<Date>], for key: StatsRequest) async {
        guard !ranges.isEmpty, key == request else { return }
        try? await Task.sleep(for: .milliseconds(170))
        // 并发最多两次，留出查询名额给原始记录与搜索。页面切换时一起取消。
        let pending = ranges.reversed().filter { slices[$0] == nil }
        for i in stride(from:0, to:pending.count, by:2) {
            guard key == request, !Task.isCancelled else { return }
            async let first: Void = slice(pending[i], key)
            if i + 1 < pending.count { await slice(pending[i+1],key) }
            await first
        }
    }

    private func slice(_ range: Range<Date>, _ key: StatsRequest) async {
        do {
            var value: StatPeriod, read: Int
            repeat { read = version; value = try await fetch(range) } while version != read
            guard key == request, !Task.isCancelled else { return }
            slices[range] = value; failed.remove(range)
        } catch {
            if key == request, !Task.isCancelled { failed.insert(range) }
        }
    }
}
