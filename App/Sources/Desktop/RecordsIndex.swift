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
        let result = try query.scan(ask, clipboardFilesOnly: domain == .clips, includeSystem: includeSystem || kinds.contains("system"), indexTimes: true)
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

    func page(from offset: Int = 0, limit: Int = 100, target: String? = nil) throws -> RecordBatch {
        var start = min(offset, rows.count)
        if let target, let number = target.split(separator: ":").last.flatMap({ Int($0) }) {
            // The target need not be in the newest page. Check the digest as
            // well, since a deletion can move the number within its file.
            guard let found = rows.firstIndex(where: { row in
                row.number == number && target.hasPrefix(session(row) + "/") && item(row)?.id == target
            }) else { throw DesktopQuery.Failure.error("reference_missing_or_changed") }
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

/// Use the same session recovery, privacy checks, redaction, reference
/// identities and time order as an ordinary record query.
enum ClipIndex {
    static func read(_ scope: RecordScope) throws -> RecordBatch {
        try read(DesktopQuery.get(), scope.interval, target: scope.target)
    }

    static func read(_ query: Query, _ interval: Range<Date>, target: String? = nil) throws -> RecordBatch {
        let span = interval.lowerBound.addingTimeInterval(-2)..<interval.upperBound
        let rows = try DesktopRows(query, interval: span, domain: .clips)
        var list = [Hit](), issue = rows.issues
        var history = [String: (previous: Hit?, current: Hit)]()
        for row in rows.rows.reversed() {
            try Task.checkCancellation()
            guard var hit = autoreleasepool(invoking: { rows.item(row) }) else { issue = true; continue }
            let session = rows.session(row)
            let earlier = history[session]
            // An explicit restored marker is definitive. Sequence alone is
            // not: infer only a likely restoration, within the same session.
            if let a = earlier?.previous, let b = earlier?.current, b.temporary, !hit.temporary,
               let change = a.change, change <= Int.max - 2, b.change == change + 1, hit.change == change + 2,
               b.missed == 0, hit.missed == 0, !a.digest.isEmpty, a.digest == hit.digest,
               a.kind == hit.kind, b.digest != a.digest,
               (0...2).contains(hit.date.timeIntervalSince(b.date)) { hit.possibleRestore = true }
            if interval.contains(hit.date) || hit.id == target { list.append(hit) }
            history[session] = (earlier?.current, hit)
        }
        return RecordBatch(hits: list.reversed(), issues: issue, focused: target != nil, total: list.count)
    }
}

struct ActivityGroup: Identifiable {
    let interval: Range<Date>, app: String, session: String
    let rows: DesktopRows, title: String, kinds: Set<String>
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
    var earlier: Date?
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
            let title = hits.prefix(4).lazy.compactMap { snapshot.item($0)?.title }.first { !$0.isEmpty } ?? ""
            index.activities.append(ActivityGroup(interval: key.span, app: key.app, session: key.session,
                                                  rows: snapshot.subset(hits), title: title, kinds: kinds))
        }
        index.activities.sort {
            if $0.interval.lowerBound != $1.interval.lowerBound { return $0.interval.lowerBound > $1.interval.lowerBound }
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.id < $1.id
        }
        return index
    }

    static func load(_ scope: RecordScope, before: Date?, snapshot: DesktopRows? = nil) async throws -> ActivityIndex {
        try await DesktopQuery.read { query in
            let start = scope.interval.lowerBound
            let interval = start..<max(start, min(before ?? scope.interval.upperBound, scope.interval.upperBound))
            let rows = try snapshot ?? DesktopRows(query, interval: interval, includeSystem: true, session: scope.session)
            return try group(rows, interval: interval, apps: scope.apps, kinds: scope.kinds)
        }
    }
}
