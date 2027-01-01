import SwiftUI

enum Domain:String, CaseIterable {
    case all, notes, clips, raw
    var title: String {
        switch self {
        case .all: return Words.find.all
        case .notes: return Words.find.summaries
        case .clips: return Words.common.clipboard
        case .raw: return Words.find.activity
        }
    }
}
extension Page {
    var searchDomain:Domain {
        switch self {
        case .summary: return .notes
        case .clips: return .clips
        case .raw: return .raw
        case .stats, .ai: return .all
        }
    }
    var searchHint:String? {
        searchDomain == .all ? nil : Words.find.search + searchDomain.title
    }
}
struct SearchState {
    var selection:String?
    var expanded = Set<String>()
    var more = 0
    var domain: Domain {
        didSet { if domain != oldValue { clearFilters() } }
    }
    var anywhere = false
    var noteCount = 4
    var apps = Set<String>(), kinds = Set<String>()

    // Copy the active filters rather than editing the saved page underneath.
    init(domain: Domain = .all, records: RecordsState? = nil) {
        // Raw records can explicitly include clipboard changes. The usual
        // Activity search omits them, so choose the matching source here.
        if domain == .raw, let records {
            apps = records.apps
            kinds = records.kinds
            self.domain = records.kinds.contains("clipboard") ? (records.kinds.count == 1 ? .clips : .all) : .raw
        } else { self.domain = domain }
    }
    mutating func clearFilters() { apps.removeAll(); kinds.removeAll() }
}
struct SearchKey:Equatable {
    let term:String, domain:Domain, interval:Range<Date>?
    let apps, kinds: Set<String>
    var filtered: Bool { !apps.isEmpty || !kinds.isEmpty }
    var includesNotes: Bool { !filtered && (domain == .notes || domain == .all) }
    @MainActor func version(in store: DesktopStore) -> DesktopStore.Versions {
        DesktopStore.Versions(notes: includesNotes ? store.versions.notes : 0,
                              records: domain == .notes ? 0 : store.versions.records)
    }
    @MainActor init(_ s:DesktopStore) {
        apps = s.search.apps; kinds = s.search.kinds
        term = s.query; domain = s.search.domain
        interval = s.search.anywhere ? nil : s.interval
    }
}
struct NoteFound:Identifiable {
    var id:String { note.id }
    var note:Note
    var preview:String
    var section:String
}
struct FoundGroup:Identifiable {
    var hit:Hit
    var rows:[Hit]
    var id:String { hit.id }
}
private func context(_ source:String,_ term:String,_ before:Int = 42,_ after:Int = 68) -> String {
    // 只取含关键词的一行。界面快照的相邻行经常是按钮和控件说明。
    let first = source.split(whereSeparator:\.isNewline).first { $0.localizedCaseInsensitiveContains(term) }
    var line = first.map(String.init) ?? source
    if let marker = line.range(of:", Value: "), line[marker.upperBound...].localizedCaseInsensitiveContains(term) {
        line = String(line[marker.upperBound...])
    }
    let flat = line.split(whereSeparator:\.isWhitespace).joined(separator:" ")
    guard let r = flat.range(of:term,options:.caseInsensitive) else { return String(flat.prefix(before+after)) }
    let a = flat.index(r.lowerBound,offsetBy:-before,limitedBy:flat.startIndex) ?? flat.startIndex
    let b = flat.index(r.upperBound,offsetBy:after,limitedBy:flat.endIndex) ?? flat.endIndex
    return String(flat[a..<b])
}
/// A page cursor and the buckets it has already produced travel together.
/// Appending a page never has to normalize all the older excerpts again.
struct SearchRows {
    struct Section {
        private struct Key: Hashable {
            let day: Date
            let app, excerpt: String
        }
        private var locations = [Key: Int]()
        private var owners = [String: Int]()
        private(set) var groups = [FoundGroup]()

        mutating func append(_ hit: Hit, term: String) {
            let key = Key(day: HistoryDay.calendar.startOfDay(for: hit.date), app: hit.app,
                          excerpt: context(hit.text, term, 12, 10).lowercased())
            let index = locations[key] ?? groups.count
            if index == groups.count {
                locations[key] = index
                groups.append(FoundGroup(hit: hit, rows: [hit]))
            } else {
                groups[index].rows.append(hit)
                if hit.action == "editor" && groups[index].hit.action != "editor" { groups[index].hit = hit }
            }
            owners[hit.id] = index
        }

        func representative(_ id: String) -> String? { owners[id].map { groups[$0].id } }
    }

    private(set) var raw = Section(), clips = Section()
    private(set) var hits = [Hit]()
    private(set) var issues = false
    private(set) var cursor: DesktopRows.Cursor?

    mutating func append(_ page: RecordBatch, term: String) throws {
        for hit in page.hits {
            try Task.checkCancellation()
            if hit.isClipboard { clips.append(hit, term: term) }
            else { raw.append(hit, term: term) }
        }
        hits += page.hits
        issues = issues || page.issues
        cursor = page.next
    }

    func representative(_ id: String) -> String? { clips.representative(id) ?? raw.representative(id) }

    /// On refresh, replace the whole visible depth in one go. For an
    /// explicit next page, resume the current immutable file snapshot.
    func reading(_ query: Query, key: SearchKey, through goal: Int) throws -> Self {
        var next = self
        repeat {
            try Task.checkCancellation()
            let page: RecordBatch
            if let cursor = next.cursor {
                page = try cursor.next()
            } else {
                page = try DesktopRows(query, interval: key.interval, term: key.term, domain: key.domain,
                                       apps: key.apps, kinds: key.kinds).page()
            }
            try next.append(page, term: key.term)
        } while next.hits.count < goal && next.cursor != nil
        return next
    }
}

@MainActor @Observable
final class Matches {
    private(set) var notes = [NoteFound]()
    private(set) var rows = SearchRows()
    private(set) var busy = false
    private(set) var issue = ""
    private(set) var current: SearchKey?
    var hits: [Hit] { rows.hits }
    var groups: [FoundGroup] { rows.clips.groups + rows.raw.groups }
    var hasMore: Bool { rows.cursor != nil }
    @ObservationIgnored private var ticket = UUID()
    @ObservationIgnored private var done = -1
    @ObservationIgnored private var version = DesktopStore.Versions()

    /// A result can outlive the view for a visit to a document. Drop a
    /// missing or replaced preview before its next search finishes.
    func keepNotes(in index: NoteIndex) {
        if !notes.isEmpty { notes.removeAll { index[$0.id] != $0.note } }
    }

    func forget(_ gone: (Range<Date>) -> Bool) -> Bool {
        guard let current, current.domain != .notes, current.interval.map(gone) != false else { return false }
        invalidate(keepingQuery: true)
        return true
    }

    func invalidate(keepingQuery: Bool = false) {
        ticket = UUID()
        if !keepingQuery { current = nil }
        done = -1
        notes = []
        rows = SearchRows()
        issue = ""
        busy = false
    }

    private static nonisolated func lookup(_ key:SearchKey, _ notes:[Note]) throws -> [NoteFound] {
        let term = key.term
        return try notes.compactMap { n -> NoteFound? in
            try Task.checkCancellation()
            if n.title.localizedCaseInsensitiveContains(term) || n.detail.localizedCaseInsensitiveContains(term) {
                return NoteFound(note:n,preview:context(n.detail,term),section:"")
            }
            let body = n.body
            guard body.localizedCaseInsensitiveContains(term) else { return nil }
            for p in Passage.read(body) {
                if let text = ([p.title] + p.text).first(where: { $0.localizedCaseInsensitiveContains(term) }) {
                    return NoteFound(note:n,preview:context(text,term),section:"para\(p.id)")
                }
            }
            return nil
        }
    }
    func load(_ key: SearchKey, _ version: DesktopStore.Versions, _ more: Int, store: DesktopStore) async {
        guard !key.term.isEmpty, !Task.isCancelled else { return }
        let same = current == key && done >= 0
        let refresh = same && version != self.version
        if same && !refresh && more <= done { return }
        let typing = current?.term != key.term
        let resume = same && !refresh && hasMore
        let goal = refresh ? hits.count + (more > done ? 1 : 0) : (resume ? hits.count : 0) + 1
        let index = store.noteIndex
        let noteError = key.includesNotes ? store.failure : ""
        let readNotes = key.includesNotes && (!same || self.version.notes != version.notes)
        if !same { invalidate() }
        let mine = UUID()
        ticket = mine
        current = key
        busy = !refresh || more > done
        defer { if mine == ticket { busy = false } }

        do {
            // Only coalesce successive edits. A filter, refresh or next-page
            // request is already complete when it arrives.
            if typing { try await Task.sleep(for: .milliseconds(260)) }
            guard mine == ticket, !Task.isCancelled else { return }
            let previous = resume ? rows : SearchRows()
            let existing = notes
            let (found, loaded) = try await DesktopQuery.read { query in
                var found = existing
                if !noteError.isEmpty { found = [] }
                else if readNotes {
                    let list = key.interval.map(index.overlapping) ?? index.all
                    found = try Self.lookup(key, list)
                }
                let rows = try key.domain == .notes ? SearchRows() : previous.reading(query, key: key, through: goal)
                return (found, rows)
            }
            guard mine == ticket, !Task.isCancelled, key == SearchKey(store),
                  version == key.version(in: store), more == store.search.more else { return }
            if refresh { store.keepPlace() }
            notes = found
            rows = loaded
            issue = [noteError, loaded.issues ? Words.find.someRecordsCouldnTBeLoaded : ""]
                .filter { !$0.isEmpty }.joined(separator: "\n")
            // An editor hit from the next page can take over as the
            // representative of a group that is already expanded.
            if !store.search.expanded.isEmpty {
                store.search.expanded = Set(store.search.expanded.compactMap(loaded.representative))
            }
            (done, self.version) = (max(done, more), version)
            store.settle()
        } catch {
            if !Task.isCancelled && mine == ticket { issue = error.localizedDescription }
        }
    }
}
extension DesktopStore {
    func openHit(_ hit:Hit) {
        search.selection = hit.id
        let q = hit.sec/900
        inspect(hit.isClipboard ? .clips:.raw,day:HistoryDay.offset(hit.date, relativeTo:today),range:q..<q+1,target:hit.id)
        records.match = hit
    }
    func openFound(_ item:NoteFound) {
        search.selection = item.id
        openNote(item.note,section:item.section)
    }
    func searchKey(_ e:NSEvent) -> Bool {
        guard !query.isEmpty, results.current == SearchKey(self), e.modifierFlags.intersection([.command,.option,.control,.shift]).isEmpty else { return false }
        let noteIDs = results.notes.prefix(search.noteCount).map(\.id)
        let ids = noteIDs + results.groups.flatMap { g in
            [g.id] + (search.expanded.contains(g.id) ? g.rows.map(\.id).filter { $0 != g.id } : [])
        }
        guard !ids.isEmpty else { return false }
        let current = ids.firstIndex(of:search.selection ?? "")
        if e.keyCode == 36 || e.keyCode == 76 {
            let selected = ids[current ?? 0]
            if let found = results.notes.first(where:{$0.id == selected}) { openFound(found) }
            else if let hit = results.hits.first(where:{$0.id == selected}) { openHit(hit) }
        } else if e.keyCode == 125 || e.keyCode == 126 {
            let step = e.keyCode == 125 ? 1:-1
            let i = min(ids.count-1,max(0,current.map { $0 + step } ?? 0))
            search.selection = ids[i]; scrollTo(ids[i])
        } else { return false }
        return true
    }
}
struct SearchResults:View {
    @Bindable var store: DesktopStore
    let result: Matches
    init(store:DesktopStore) { self.store = store; result = store.results }
    private var scope:String {
        if store.scale != .day { return store.rangeTitle }
        return (store.day == 0 ? Words.find.today : HistoryDay.short(store.day)) + (store.range != nil ? " " + store.rangeLabel : "")
    }
    private func count(_ groups:[FoundGroup]) -> String {
        let loaded = groups.reduce(0) { $0+$1.rows.count }
        let n = groups.count
        let label = loaded == n ? Words.find.countResults(count: n) :
            Words.find.loadedResultsCountGroups(count: n, loaded: "\(loaded)")
        if !result.hasMore { return label }
        return Words.find.showing + label
    }
    var body:some View {
        let key = SearchKey(store), more = store.search.more
        let version = key.version(in: store)
        VStack(alignment:.leading,spacing:11) {
            HStack {
                Picker(Words.find.source,selection:$store.search.domain) {
                    ForEach(Domain.allCases,id:\.self) { d in Text(d.title).tag(d) }
                }.pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                Spacer()
                Picker(Words.find.time,selection:$store.search.anywhere) {
                    Text(scope).tag(false)
                    Text(Words.find.allTime).tag(true)
                }.labelsHidden().controlSize(.small).lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth:isEnglish ? 155 : 180,alignment:.trailing).help(store.search.anywhere ? Words.find.allTime : scope)
            }
            if key.filtered {
                let names = key.apps.map { $0 == "unknown" ? Words.history.unknownApp : App.name($0) }.sorted()
                let actions = Hit.actions.compactMap { key.kinds.contains($0.0) ? $0.1 : nil }
                let label = (names + actions).joined(separator: " · ")
                HStack {
                    Text(verbatim: label).lineLimit(1).help(label).foregroundStyle(.secondary)
                    Spacer()
                    Button(Words.history.clear) { store.search.clearFilters() }.buttonStyle(.link)
                        .accessibilityLabel(L("清除搜索筛选条件", "Clear search filters"))
                }.font(.callout)
            }
            if result.current == key {
                if !result.notes.isEmpty {
                    FlatSection(title:Domain.notes.title,note:Words.find.resultnotescount(resultNotesCount: "\(result.notes.count)")) {
                        ForEach(result.notes.prefix(store.search.noteCount)) { item in
                            if item.id != result.notes.first?.id { Line() }
                            row(item.id, item.note.dated,item.note.title,item.preview,nil) { store.openFound(item) }
                        }
                        if store.search.noteCount < result.notes.count {
                            Button(Words.find.moreSummaries) { store.search.noteCount += 12 }.buttonStyle(.link).padding(10)
                        }
                    }
                }
                section(.clips, result.rows.clips.groups)
                section(.raw, result.rows.raw.groups)
                if result.busy { HStack { ProgressView().controlSize(.small); Text(Words.find.searching).foregroundStyle(.secondary) }.padding(.horizontal,10) }
                else if !result.issue.isEmpty {
                    HStack {
                        Text(result.issue).foregroundStyle(.secondary)
                        Button(Words.provider.retry) {
                            if key.includesNotes && !store.failure.isEmpty {
                                // The same search runs again after the underlying
                                // directory is read, leaving other hits in place.
                                store.reload(.notes)
                            } else {
                                result.invalidate(keepingQuery: true)
                                store.search.more += 1
                            }
                        }.buttonStyle(.link)
                    }.padding(10)
                }
                if result.hasMore && !result.busy {
                    Button(Words.find.loadEarlierResults) { store.search.more += 1 }.frame(maxWidth:.infinity)
                }
                else if result.notes.isEmpty && result.hits.isEmpty && !result.busy && result.issue.isEmpty {
                    Empty(title:Words.find.noResults,text:"")
                }
            }
        }.onChange(of:result.busy) { _,busy in
            if !busy, let selected = store.search.selection { store.scrollTo(selected) }
        }.onChange(of:key) { _,_ in
            store.search.more = 0; store.search.selection = nil; store.search.noteCount = 4; store.search.expanded = []
        }.task(id:Load(search:key,more:more,version:version)) { await result.load(key,version,more,store:store) }
    }
    @ViewBuilder private func section(_ source:Domain, _ groups:[FoundGroup]) -> some View {
        if !groups.isEmpty {
            FlatSection(title:source.title, note:count(groups)) {
                ForEach(groups) { entry in
                    if entry.id != groups.first?.id { Line() }
                    hit(entry.hit,group:entry.rows)
                    if entry.rows.count > 1 {
                        let open = store.search.expanded.contains(entry.id)
                        let extra = entry.rows.count - 1
                        More(text:Words.find.countSimilarRecords(count: extra),open:open) {
                            if open { store.search.expanded.remove(entry.id) } else { store.search.expanded.insert(entry.id) }
                        }
                        if open {
                            ForEach(entry.rows.filter { $0.id != entry.id }) { h in hit(h).padding(.leading,14) }
                        }
                    }
                }
            }
        }
    }
    private struct Load:Equatable { let search:SearchKey, more:Int, version:DesktopStore.Versions }
    private func hit(_ h:Hit, group:[Hit] = []) -> some View {
        let prefix = store.search.anywhere || store.days.count>1 ? HistoryDay.short(h.day)+"  ":""
        let stamp:String
        if group.count > 1, let start = group.last, let end = group.first {
            let a = HistoryDay.clock(start.sec), b = HistoryDay.clock(end.sec)
            stamp = prefix + (a == b ? a : a + "–" + b)
        } else { stamp = prefix + HistoryDay.clocks(h.sec) }
        let app = h.isClipboard ? (h.app.isEmpty ? Words.history.unknownApp2 : Words.find.activeApp + App.name(h.app)) : App.name(h.app)
        return row(h.id,stamp,app + " · " + h.label,context(h.text,store.query),h.app) { store.openHit(h) }
    }
    private func row(_ id:String,_ date:String,_ title:String,_ snippet:String,_ app:String?,_ tap:@escaping ()->Void) -> some View {
        Hover { over in
            Button(action:tap) {
                VStack(alignment:.leading,spacing:Look.related) {
                    HStack(spacing:5) {
                        if let app { Icon(app:app) }
                        marked(title,store.query).font(Look.body.weight(.semibold)).lineLimit(1)
                        Spacer()
                        Text(date).font(Look.meta).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                        Image(systemName:"chevron.right").font(.caption).foregroundStyle(.tertiary)
                    }
                    marked(snippet,store.query).font(Look.body).foregroundStyle(Look.prose).lineSpacing(2.5).lineLimit(3)
                }.padding(Look.inset).contentShape(Rectangle()).background(rowTint(store.search.selection == id,over))
            }.buttonStyle(.plain).accessibilityAddTraits(store.search.selection == id ? .isSelected : [])
        }.destination(id,store)
    }
}
