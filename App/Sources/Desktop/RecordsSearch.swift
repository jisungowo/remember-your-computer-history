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
@MainActor final class Matches:ObservableObject {
    @Published var notes = [NoteFound]()
    @Published var hits = [Hit]()
    @Published var groups = [FoundGroup]()
    @Published var total = 0
    @Published var hasMore = false
    @Published var busy = false
    @Published var term = ""
    @Published var issue = ""
    fileprivate var current:SearchKey?
    private var ticket = UUID()
    private var done = -1
    private var cursor: DesktopRows.Cursor?
    private var version = DesktopStore.Versions()
    func forget(_ gone: (Range<Date>) -> Bool) -> Bool {
        guard let current, current.interval.map(gone) != false else { return false }
        invalidate()
        return true
    }
    func invalidate() {
        ticket = UUID()
        current = nil
        cursor = nil
        done = -1
        notes = []; hits = []; groups = []; total = 0; issue = ""; hasMore = false; busy = false; term = ""
    }
    private static nonisolated func lookup(_ key:SearchKey, _ notes:[Note]) throws -> [NoteFound] {
        let term = key.term
        return try notes.compactMap { n -> NoteFound? in
            try Task.checkCancellation()
            if let r = key.interval, n.start >= r.upperBound || n.end <= r.lowerBound { return nil }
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
    func load(_ key:SearchKey, _ version:DesktopStore.Versions, _ more:Int, store:DesktopStore) async {
        guard !key.term.isEmpty else { return }
        // The same search over newer records. What was found stays until all of it is there.
        let again = key == current && done >= 0 && version != self.version
        if key == current && more <= done && !again { return }
        let list = store.notes, shown = again ? hits.count : 0
        let mine = UUID(); ticket = mine
        if key != current || (!again && !issue.isEmpty && cursor == nil) {
            cursor = nil
            current = key; term = key.term
            notes = []; hits = []; groups = []; total = 0; issue = ""; hasMore = false; done = -1
        }
        busy = !again || more > done
        defer { if mine == ticket { busy = false } }
        do {
            try await Task.sleep(nanoseconds:260_000_000)
            var found = notes
            if key.domain == .notes || key.domain == .all, !key.filtered, done == -1 || again {
                found = try await DesktopQuery.read { _ in try Self.lookup(key,list) }
                guard mine == ticket, !Task.isCancelled else { return }
            }
            var previous = again ? nil : cursor, all = previous == nil ? [] : hits, last: RecordBatch?
            if key.domain != .notes {
                // As far down as it was, and one page more if that was asked for.
                let goal = again ? shown + (more > done ? 1 : 0) : all.count + 1
                repeat {
                    let from = previous
                    let page = try await DesktopQuery.read { query in
                        if let from { return try from.next() }
                        return try DesktopRows(query, interval: key.interval, term: key.term, domain: key.domain,
                                               apps: key.apps, kinds: key.kinds).page()
                    }
                    guard mine == ticket, !Task.isCancelled else { return }
                    all += page.hits
                    (previous, last) = (page.next, page)
                } while all.count < goal && previous != nil
            }
            if again { store.keepPlace() }
            notes = found; issue = ""
            if let page = last {
                cursor = page.next
                hits = all
                total = page.total
                hasMore = page.next != nil
                issue = page.issues ? Words.find.someRecordsCouldnTBeLoaded : ""
                var merged = [FoundGroup](), source = [String:Int]()
                for hit in hits {
                    let stamp = context(hit.text,term,12,10).lowercased()
                    let id = "\(hit.day)/\(hit.app)/\(hit.isClipboard)/\(stamp)"
                    if let slot = source[id] {
                        merged[slot].rows.append(hit)
                        if hit.action == "editor" && merged[slot].hit.action != "editor" { merged[slot].hit = hit }
                    } else {
                        source[id] = merged.count
                        merged.append(FoundGroup(hit:hit,rows:[hit]))
                    }
                }
                // 同一段文字在两个来源出现时，各自保留时间和引用。键盘与界面顺序一致。
                groups = key.domain == .all
                    ? merged.filter { $0.hit.isClipboard } + merged.filter { !$0.hit.isClipboard }
                    : merged
                if again {
                    // A newer row can stand for the same group.
                    let group = Dictionary(groups.flatMap { group in group.rows.map { ($0.id, group.id) } }) { old, _ in old }
                    store.search.expanded = Set(store.search.expanded.compactMap { group[$0] })
                }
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
        inspect(hit.isClipboard ? .clips:.raw,day:hit.day,range:q..<q+1,target:hit.id)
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
    @ObservedObject var store:DesktopStore
    @ObservedObject var result:Matches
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
        // Statistics are not searched.
        let version = DesktopStore.Versions(notes:store.versions.notes, records:store.versions.records)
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
                section(.clips, result.groups.filter { $0.hit.isClipboard })
                section(.raw, result.groups.filter { !$0.hit.isClipboard })
                if result.busy { HStack { ProgressView().controlSize(.small); Text(Words.find.searching).foregroundStyle(.secondary) }.padding(.horizontal,10) }
                else if !result.issue.isEmpty {
                    HStack {
                        Text(result.issue).foregroundStyle(.secondary)
                        Button(Words.provider.retry) { result.invalidate(); store.search.more += 1 }.buttonStyle(.link)
                    }.padding(10)
                }
                if result.hasMore && !result.busy {
                    Button(Words.find.loadEarlierResults) { store.search.more += 1 }.frame(maxWidth:.infinity)
                }
                else if result.notes.isEmpty && result.groups.isEmpty && !result.busy && result.issue.isEmpty {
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
