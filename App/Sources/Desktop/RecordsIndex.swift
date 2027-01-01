import Foundation

/// One observation-ordered snapshot for a list, its filters and its pages.
/// Keep offsets into the mapped files, not a copy of the texts. Rows sharing
/// a timestamp, even across sessions, have different positions in the snapshot.
struct DesktopRows {
    let query: Query
    private let ask: Query.Ask
    private let scans: [Query.Scan]
    private(set) var rows: [Query.Hit]
    let issues: Bool

    init(_ query: Query, interval: Range<Date>?, term: String? = nil, domain: Domain = .all,
         includeSystem: Bool = false, session: String? = nil,
         apps: Set<String> = [], kinds: Set<String> = []) throws {
        self.query = query
        let ask = Query.Ask(session: session, action: domain == .clips ? "clipboard" : nil,
                            since: interval?.lowerBound, before: interval?.upperBound, term: term)
        self.ask = ask
        let result = try query.scan(ask, clipboardFilesOnly: domain == .clips, includeSystem: includeSystem || kinds.contains("system"), indexTimes: true, folding: domain == .clips)
        try Task.checkCancellation()
        // Free maps of files with no results. The indices of the others
        // must stay the same for Query.describe.
        scans = result.scans.map { scan in
            Query.Scan(session: scan.session, index: scan.index, data: scan.hits.isEmpty ? Data() : scan.data)
        }
        rows = result.hits.reversed().filter { hit in
            (domain != .raw || hit.action != "clipboard") &&
            (apps.isEmpty || apps.contains(hit.app ?? "unknown")) &&
            (kinds.isEmpty || kinds.contains(hit.action))
        }
        issues = result.issues.json != nil
    }

    func subset(_ hits: [Query.Hit]) -> Self {
        var part = self
        part.rows = hits
        return part
    }

    func session(_ hit: Query.Hit) -> String { scans[hit.file].session.id }

    func item(_ hit: Query.Hit) -> Hit? {
        Hit(query.describe(hit, in: scans, ask: ask, preview: true))
    }

    /// The number is a hint. Only a verified digest in the same session
    /// can identify a record after the surrounding list has changed.
    func index(of ref: String) -> Int? {
        guard let number = ref.split(separator: ":").last.flatMap({ Int($0) }) else { return nil }
        return rows.firstIndex { row in
            row.number == number && ref.hasPrefix(session(row) + "/") && item(row)?.id == ref
        }
    }

    func page(from offset: Int = 0, limit: Int = 100, target: String? = nil) throws -> RecordBatch {
        var start = min(offset, rows.count)
        if let target {
            guard let found = index(of: target) else { throw DesktopQuery.Failure.error("reference_missing_or_changed") }
            start = max(0, found - limit / 3)
        }
        let end = min(start + limit, rows.count)
        var hits = [Hit]()
        for row in rows[start..<end] {
            try Task.checkCancellation()
            if let hit = autoreleasepool(invoking: { item(row) }) { hits.append(hit) }
        }
        return RecordBatch(hits: hits, omitted: rows.count - end, issues: issues || hits.count != end - start,
                           focused: target != nil, total: rows.count,
                           next: end < rows.count ? Cursor(rows: self, offset: end) : nil)
    }

    struct Cursor {
        let rows: DesktopRows
        let offset: Int
        func next() throws -> RecordBatch { try rows.page(from: offset) }
    }
}

/// Compute strip counts along with the lists. Use actual calendar days so
/// that the same cached period can still be displayed across midnight.
struct RecordBins {
    private var quarters = [Int: Int]()
    private var days = [Date: Int]()

    mutating func add(_ date: Date, count: Int = 1) {
        quarters[HistoryDay.seconds(date) / 900, default: 0] += count
        days[HistoryDay.calendar.startOfDay(for: date), default: 0] += count
    }

    func counts(daily: Bool) -> [Int: Int] {
        daily ? quarters : Dictionary(days.map { (HistoryDay.offset($0.key), $0.value) }, uniquingKeysWith: +)
    }
}

/// Use the same session recovery, privacy checks, redaction, reference
/// identities and time order as an ordinary record query.
struct ClipIndex {
    struct Options: Equatable {
        let scope: RecordScope
        let automatic, unavailable, combine: Bool
        init(_ scope: RecordScope, _ state: RecordsState) {
            self.scope = scope
            automatic = state.includeTemporary
            unavailable = state.includeUnavailable
            combine = state.combine
        }
    }
    private struct Key: Hashable {
        let day: Date, kind: String, truncated: Bool, digest: String
        init?(_ hit: Hit) {
            guard hit.reusable, !hit.digest.isEmpty else { return nil }
            day = HistoryDay.calendar.startOfDay(for: hit.date)
            kind = hit.kind
            truncated = hit.truncated
            digest = hit.digest
        }
    }

    let options: Options
    let groups: [RecordGroup]
    let bins: RecordBins

    init(_ page: RecordBatch, options: Options) throws {
        self.options = options
        let target = options.scope.target
        var groups = [RecordGroup](), indexes = [Key: Int]()
        for hit in Self.settled(page.hits) {
            try Task.checkCancellation()
            if hit.id != target {
                if !options.automatic && hit.automatic { continue }
                if !options.unavailable && !hit.reusable { continue }
            }
            if options.combine, let key = Key(hit) {
                if let i = indexes[key] {
                    groups[i].rows.append(hit)
                    let current = groups[i].hit
                    if hit.id == target || current.id != target && current.possibleRestore && !hit.possibleRestore {
                        groups[i].hit = hit
                    }
                    continue
                }
                indexes[key] = groups.count
            }
            groups.append(RecordGroup(hit: hit, rows: [hit]))
        }
        var bins = RecordBins()
        for group in groups {
            try Task.checkCancellation()
            bins.add(group.hit.date)
        }
        self.groups = groups
        self.bins = bins
    }

    /// A value put back by a tool belongs below the temporary value.
    static func settled(_ hits: [Hit]) -> [Hit] {
        var hits = hits, i = 0
        while i + 1 < hits.count {
            if hits[i].possibleRestore { hits.swapAt(i, i + 1); i += 2 } else { i += 1 }
        }
        return hits
    }

    static func load(_ options: Options, existing: RecordBatch?) async throws -> (RecordBatch, ClipIndex) {
        try await DesktopQuery.read { query in
            let scope = options.scope
            var page = try existing ?? read(query, scope.interval, target: scope.target)
            if let target = scope.target, !page.hits.contains(where: { $0.id == target }) {
                let linked = try RecordDetail.read(query, target).hit
                if linked.isClipboard { page.hits.append(linked); page.hits.sort { $0.date > $1.date } }
            }
            return (page, try ClipIndex(page, options: options))
        }
    }

    static func read(_ query: Query, _ interval: Range<Date>, target: String? = nil) throws -> RecordBatch {
        let rows = try DesktopRows(query, interval: interval, domain: .clips)
        var list = [Hit](), issue = rows.issues
        for row in rows.rows.reversed() {
            try Task.checkCancellation()
            guard var hit = autoreleasepool(invoking: { rows.item(row) }) else { issue = true; continue }
            hit.possibleRestore = row.possibleRestore
            if interval.contains(hit.date) || hit.id == target { list.append(hit) }
        }
        return RecordBatch(hits: list.reversed(), issues: issue, focused: target != nil, total: list.count)
    }
}

struct ActivityGroup: Identifiable {
    let interval: Range<Date>, app: String, session: String
    let rows: DesktopRows, title: String, kinds: Set<String>
    var startsDay = false, startsPeriod = false
    var count: Int { rows.rows.count }
    var id: String { "activity-\(session)-\(interval.lowerBound.timeIntervalSince1970)-\(app)" }
    var day: Int { HistoryDay.offset(interval.lowerBound) }
    var time: String { HistoryDay.span(interval.lowerBound, interval.upperBound) }
    func scope(_ main: RecordScope) -> RecordScope { RecordScope(main, activity: self) }
}

struct ActivityIndex {
    var activities = [ActivityGroup]()
    var available = Set<String>()
    var issues = false
    var bins = RecordBins()
    var total = 0

    /// Group the whole time window in one pass. Selection affects both the
    /// count and the child rows, never the list of available applications.
    static func group(_ snapshot: DesktopRows, interval: Range<Date>, apps: Set<String>, kinds: Set<String>) throws -> Self {
        struct Key: Hashable { let span: Range<Date>, app: String, session: String }
        let level: SummaryLevel = interval.upperBound.timeIntervalSince(interval.lowerBound) > 90_000 ? .long : .short
        var index = ActivityIndex(issues: snapshot.issues)
        let zone = snapshot.query.zone
        var groups = [Key: [Query.Hit]]()
        var current: Range<Date>?
        for row in snapshot.rows {
            try Task.checkCancellation()
            let app = row.app ?? "unknown"
            index.available.insert(app)
            guard apps.isEmpty || apps.contains(app), kinds.isEmpty ? row.action != "system" : kinds.contains(row.action) else { continue }
            let date = max(interval.lowerBound, Limits.date(row.seen.from))
            if current?.contains(date) != true {
                let start = level.start(date, in: zone)
                current = (start..<level.end(start, in: zone)).clamped(to: interval)
            }
            guard let span = current, !span.isEmpty else { continue }
            let key = Key(span: span, app: app, session: snapshot.session(row))
            groups[key, default: []].append(row)
            index.total += 1
        }

        for (key, hits) in groups {
            try Task.checkCancellation()
            index.bins.add(key.span.lowerBound, count: hits.count)
            let title = hits.prefix(4).lazy.compactMap { snapshot.item($0)?.title }.first { !$0.isEmpty } ?? ""
            index.activities.append(ActivityGroup(interval: key.span, app: key.app, session: key.session,
                                                  rows: snapshot.subset(hits), title: title, kinds: kinds))
        }
        index.activities.sort {
            if $0.interval.lowerBound != $1.interval.lowerBound { return $0.interval.lowerBound > $1.interval.lowerBound }
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.id < $1.id
        }
        // One stable lazy item per group, including its own headers.
        var previous: Range<Date>?
        for i in index.activities.indices {
            let interval = index.activities[i].interval
            index.activities[i].startsPeriod = interval != previous
            index.activities[i].startsDay = previous.map { !HistoryDay.calendar.isDate(interval.lowerBound, inSameDayAs: $0.lowerBound) } ?? true
            previous = interval
        }
        return index
    }

    static func load(_ scope: RecordScope, snapshot: DesktopRows?) async throws -> (DesktopRows, ActivityIndex) {
        try await DesktopQuery.read { query in
            let rows = try snapshot ?? DesktopRows(query, interval: scope.interval, includeSystem: true, session: scope.session)
            return (rows, try group(rows, interval: scope.interval, apps: scope.apps, kinds: scope.kinds))
        }
    }
}
