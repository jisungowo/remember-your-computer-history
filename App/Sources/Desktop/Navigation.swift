import SwiftUI

struct AcrossDays: Equatable {
    var distance = 1, start = 0, end = 86400
}

/// 行标识用于跳转，阅读位置用于切页和返回。
struct Location {
    var page: Page, scale: Scale, custom: AcrossDays, day: Int, range: Range<Int>?, exact: Range<Int>?
    var focus: String?, query: String, target: String?, term: String, records: RecordsState
    var toggles: Set<Int>, parts: Set<String>, reader: Note?, section:String, search:SearchState, anchor:String?
    var byTopic:Bool, openedTopics:Set<String>
    var position: ReadingPosition?
    var recordDate: Date?
    /// One record is always looked up within its quarter of an hour.
    var recordTime: Range<Date>? {
        guard let recordDate, target != nil else { return nil }
        return range.map { HistoryDay.statRange(0,$0.lowerBound*900,$0.upperBound*900, relativeTo:recordDate) }
    }
    var label: String { !query.isEmpty ? Words.mainUI.searchResults : reader != nil ? Words.mainUI.summary : page.label }
}

/// A visible summary can move when more rows arrive or the window changes
/// width. Keep its distance from the edge, with a fallback for a missing row.
struct ReadingPosition {
    let y: CGFloat
    var row: (id: String, offset: CGFloat)?
}

/// The rows in view, the best one to hold on to first, and how far each is
/// below the upper edge.
struct Place {
    let rows: [(id: String, offset: CGFloat)]
    let y, height: CGFloat
    let tick: Int
}

/// 只在本次窗口内保存。跨页查看同期内容不覆盖目标页原有的位置。
struct PageVisit {
    let current: Location, history: [Location]
}

struct PageScrollMark: NSViewRepresentable {
    let store: DesktopStore
    func makeNSView(context:Context) -> NSView {
        let view = NSView()
        store.pageMarker = view
        return view
    }
    func updateNSView(_ view:NSView, context:Context) { store.pageMarker = view }
}

enum Dialog: Int, Identifiable {
    case preferences, backfill
    var id: Int { rawValue }
}

extension DesktopStore {
    func snapshot(query: String? = nil) -> Location {
        let landing = reader == nil ? records.selection ?? anchor ?? target : (readerSection.isEmpty ? "top" : readerSection)
        let visibleList = (query ?? self.query).isEmpty && reader == nil
        let position = scroller.map { scroll in
            let y = scroll.contentView.bounds.minY
            let track = y > 1 && visibleList && (page == .summary || page == .raw || page == .clips)
            let rows = track ? visibleRows(in: scroll) : []
            // Keep a selected record in place if it is still in view.
            // Merely being selected is not a reason to return to it.
            let row = rows.first { $0.id == landing } ?? rows.first
            return ReadingPosition(y: y, row: row)
        }
        // Save the parent while the loaded index is still available. A visit
        // to a different range can evict both the index and its child pages.
        var saved = records
        if visibleList, page == .raw, let id = position?.row?.id ?? landing {
            saved.landing = recordParent(of: id)
        }
        return Location(page: page, scale: scale, custom: custom, day: day, range: range, exact: exact, focus: focus,
                 query: query ?? self.query, target: page == .summary && reader == nil ? nil : target, term: term, records: saved, toggles: readerToggles,
                 parts: openParts, reader:reader, section:readerSection, search:search, anchor: !self.query.isEmpty && query == nil ? search.selection : landing,
                 byTopic:byTopic,openedTopics:openedTopics,position:position,recordDate:recordDate)
    }
    func restore(_ old: Location) {
        restoring = true
        byTopic = old.byTopic; openedTopics = old.openedTopics
        page = old.page; custom = old.custom; scale = old.scale
        day = old.recordDate.map { HistoryDay.offset($0, relativeTo:today) } ?? old.day
        range = old.range; exact = old.exact
        focus = old.focus; pointed.id = nil; query = old.query
        target = old.target; term = old.term; records = old.records
        readerToggles = old.toggles; openParts = old.parts; reader = old.reader; readerSection = old.section; search = old.search; anchor = old.anchor
        restoring = false
        let position = old.query.isEmpty ? old.position : nil
        if reader != nil && reading.document == nil {
            reading.pendingY = position?.y
            scrollTo("top")
        } else {
            scrollTo(position?.row?.id ?? old.anchor ?? "top", position: position)
        }
    }
    fileprivate var scroller: NSScrollView? { (reader == nil ? pageMarker : readerMarker)?.enclosingScrollView }
    /// Call it before a list is replaced by a newer one, and `settle` after.
    /// The rows in view stay where they are, whatever was added above them.
    /// At the very top the newest rows are what one wants to see.
    func keepPlace() {
        guard place?.tick != scrollTick, let scroller, let height = scroller.documentView?.frame.height else { return }
        let y = scroller.contentView.bounds.minY
        guard y > 1 else { place = nil; return }
        place = Place(rows:visibleRows(in: scroller), y:y, height:height, tick:scrollTick)
    }
    private func visibleRows(in scroller: NSScrollView) -> [(id: String, offset: CGFloat)] {
        let y = scroller.contentView.bounds.minY, end = scroller.contentView.bounds.maxY
        let seen = rowFrames.filter { $0.value.maxY > y && $0.value.minY < end }
        // A row that begins above the edge can be a group that grows inside.
        let whole = seen.filter { $0.value.minY >= y }.sorted { $0.value.minY < $1.value.minY }
        let cut = seen.filter { $0.value.minY < y }.sorted { $0.value.minY > $1.value.minY }
        return (whole + cut).map { ($0.key, $0.value.minY - y) }
    }
    func settle(again: Bool = true) {
        guard let place else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.place?.tick == place.tick else { return }
            self.place = nil
            // Whoever went elsewhere meanwhile stays there.
            guard place.tick == self.scrollTick, let scroller = self.scroller else { return }
            scroller.window?.contentView?.layoutSubtreeIfNeeded()
            let frames = self.rowFrames
            let row = place.rows.first { frames[$0.id] != nil }
            // Rows far away are not laid out yet. What the list grew by comes close.
            let y = row.map { frames[$0.id]!.minY - $0.offset } ??
                place.y + (scroller.documentView?.frame.height ?? place.height) - place.height
            scroller.move(to: y)
            if row == nil && again {
                self.place = place
                self.settle(again:false)
            }
        }
    }
    func back() {
        if !query.isEmpty || finding { closeSearch(); return }
        if page == .ai && composer.editing && history.isEmpty { finishQuestion(); return }
        if let old = history.popLast() {
            if page == .ai && old.page != .ai { composer.finish() }
            restore(old)
        }
    }
    func scrollTo(_ id: String, position: ReadingPosition? = nil) {
        if page == .raw, query.isEmpty, !records.openGroups.isEmpty, rowFrames[id] == nil,
           let parent = recordParent(of: id) { records.landing = parent }
        scrollID = id
        scrollPosition = position
        scrollTick += 1
    }
    func goTo(_ part:Passage) {
        if part.compact {
            let hit = !term.isEmpty && ([part.title] + part.text).contains { $0.localizedCaseInsensitiveContains(term) }
            if hit { readerToggles.remove(part.id) } else { readerToggles.insert(part.id) }
        }
        readerSection = "para" + String(part.id)
        scrollTo(readerSection)
    }
    func changedTime() {
        guard !restoring else { return }
        scrollID = ""
        if page == .clips || page == .raw {
            // 日期和内容筛选互相独立，换一天时保留已选条件。
            records.resetRaw()
        } else { records = RecordsState(defaults) }
        target = nil; term = ""; pointed.id = nil; anchor = nil
        if page != .stats { focus = nil }
        else { expandedApps = false; expandedSites = false }
    }
    var hasSavedMatch: Bool {
        func matched(_ old: Location) -> Bool { old.records.match != nil }
        return history.contains(where: matched) || beforeSearch.contains(where: matched) ||
            savedPages.values.contains { matched($0.current) || $0.history.contains(where: matched) }
    }
    func refreshVisits() {
        // 重读后仍用原来的日期和阅读位置。只替换旧摘要引用，已移除的全文退回列表。
        func refreshed(_ old:Location) -> Location {
            var item = old
            item.records.match = nil
            if let id = old.reader?.id {
                item.reader = noteIndex[id]
                if item.reader == nil {
                    item.section = ""; item.toggles = []; item.target = nil
                    item.anchor = nil; item.position = nil; item.term = ""
                }
            }
            return item
        }
        savedPages = savedPages.mapValues { visit in
            var trail = visit.history.map(refreshed)
            var current = refreshed(visit.current)
            if visit.current.reader != nil && current.reader == nil, let previous = trail.popLast() {
                current = previous
            }
            return PageVisit(current:current, history:trail)
        }
        history = history.map(refreshed)
        beforeSearch = beforeSearch.map(refreshed)
    }
    func forgetTargets(_ gone: (Range<Date>) -> Bool) {
        func kept(_ old:Location) -> Location {
            var item = old
            item.records.match = nil
            if item.recordTime.map(gone) == true { item.target = nil; item.term = ""; item.anchor = nil; item.records.deselect() }
            return item
        }
        savedPages = savedPages.mapValues { PageVisit(current:kept($0.current), history:$0.history.map(kept)) }
        history = history.map(kept)
        beforeSearch = beforeSearch.map(kept)
    }
    private func leavePage() {
        // 只记住原页自身的浏览路径。搜索、查看同期记录等临时跳转由「返回」管理。
        let root = history.first?.page ?? page
        if root != .ai && page == .ai { composer.finish() }
        var trail = [Location]()
        for item in history + [snapshot()] {
            guard item.page == root else { break }
            if !item.query.isEmpty {
                if let before = beforeSearch.first { trail.append(before) }
                break
            }
            trail.append(item)
        }
        if let current = trail.popLast() {
            savedPages[root] = PageVisit(current:current,history:trail)
        }
        restoring = true
        finding = false; query = ""; history.removeAll(); beforeSearch.removeAll()
        restoring = false
    }
    private func startPage(_ p: Page, day d:Int, range r:Range<Int>?) {
        restoring = true
        page = p; scale = .day; day = d; range = r
        reader = nil; readerSection = ""; readerToggles = []; records = RecordsState(defaults)
        focus = nil; pointed.id = nil; anchor = nil; target = nil; term = ""
        byTopic = false; openedTopics = []; openParts = []
        restoring = false
        scrollTo("top")
    }
    func switchPage(_ p: Page) {
        if page == p && (finding || !query.isEmpty) { closeSearch(); return }
        if page == p && history.isEmpty {
            scrollTo("top"); return
        }
        let returnToRoot = page == p && history.first?.page == p
        leavePage()
        if let visit = savedPages.removeValue(forKey:p) {
            if returnToRoot, let first = visit.history.first { restore(first) }
            else { history = visit.history; restore(visit.current) }
        } else {
            startPage(p,day:0,range:nil)
            if p == .clips { scale = .week }
        }
    }
    func show(_ p: Page, _ d: Int, _ r: Range<Int>?) {
        leavePage()
        savedPages.removeValue(forKey:p)
        startPage(p,day:d,range:r)
    }
    func inspect(_ p: Page, day d: Int, range r: Range<Int>?, target id: String? = nil) {
        let old = snapshot()
        history.append(old)
        restoring = true
        finding = false; query = ""; page = p; scale = .day; day = d; range = r
        exact = id == nil && old.day == d && r != nil && old.range == r ? old.exact : nil
        focus = nil; pointed.id = nil; records = RecordsState(defaults)
        if let id { records.opened[id] = RecordPosition() }
        anchor = nil; target = id; term = old.query.isEmpty ? old.term : old.query
        reader = nil; readerSection = ""
        restoring = false
        scrollTo(id ?? "top")
    }
    // 日期是当前页的浏览范围。只有打开全文、查看来源等操作才压入返回栈。
    func inspectDay(_ d:Int) {
        let limited = seconds(d)
        scale = .day; day = d; range = nil
        if limited != 0..<86400 { setTime(d,seconds:limited) }
        else { scrollTo("top") }
    }
    func returnToLatest() {
        if scale == .custom { scale = .day }
        day = 0; range = nil
        scrollTo("top")
    }
    // 只在用户主动由多日切回「日」时使用刚定位的那一天。
    func chooseScale(_ next:Scale) {
        let selected = page == .summary && scale != .day && next == .day ? locatedSummaryDay : nil
        scale = next
        if let selected { day = selected }
    }
    private var locatedSummaryDay:Int? {
        guard let anchor else { return nil }
        if anchor.hasPrefix("day"), let d = Int(anchor.dropFirst(3)), days.contains(d) { return d }
        if let n = noteIndex.row(anchor), n.end > interval.lowerBound && n.start < interval.upperBound {
            return max(days.first ?? day,n.day)
        }
        return nil
    }
    func locateTime(_ q:Int) {
        guard scale == .day, (0..<96).contains(q), reader == nil, query.isEmpty else { return }
        if page == .raw || page == .clips {
            guard recordBins()[q, default:0] > 0 else { return }
            locateRecord(quarter:q)
            return
        }
        guard page == .summary, failure.isEmpty else { return }
        let span = HistoryDay.statRange(day, q*900, (q+1)*900, relativeTo:today).clamped(to:interval)
        guard !span.isEmpty else { return }
        let all = inTime
        let rows = fold(all)
        let matches = all.filter { $0.start < span.upperBound && $0.end > span.lowerBound }
        // 只在旧档案没有下层明细时定位到六小时汇总，汇总内的空档不算命中。
        guard let note = matches.first(where:{ !$0.long }) ?? matches.first(where:{ n in
            n.long && rows.contains(n) && !noteIndex.overlapping(n.start ..< max(n.start, n.end)).contains(where:n.holds)
        }) else { return }
        // 同一份摘要可能在多个主题出现。仅在命中具体时段后切到唯一的时间位置。
        if byTopic { byTopic = false }
        if let parent = rows.first(where: { $0.holds(note) }) { openParts.insert(parent.id) }
        locateSummary(note.id)
    }
    func locateDay(_ d:Int) {
        guard scale != .day, days.contains(d), reader == nil, query.isEmpty else { return }
        if page == .summary {
            guard failure.isEmpty else { return }
            if byTopic {
                let bounds = seconds(d)
                let span = HistoryDay.statRange(d,bounds.lowerBound,bounds.upperBound, relativeTo:today)
                guard !span.isEmpty, inTime.contains(where:{ $0.start < span.upperBound && $0.end > span.lowerBound }) else { return }
                inspectDay(d)
                return
            }
            let first = days.first ?? day
            guard shown.contains(where: { max(first,$0.day) == d }) else { return }
            locateSummary("day\(d)")
        } else if page == .clips || page == .raw {
            guard recordBins()[d,default:0] > 0 else { return }
            inspectDay(d)
        }
    }
    private func locateSummary(_ id:String) {
        pointed.id = nil
        locateTask?.cancel()
        target = id; anchor = id; scrollTo(id)
        locateTask = Task { [weak self] in
            do { try await Task.sleep(for:.milliseconds(480)) } catch { return }
            guard let self, self.page == .summary, self.reader == nil, self.target == id else {return}
            withAnimation(.easeOut(duration:0.17)) { self.target = nil }
        }
    }
    func setSpan(_ first:Int, _ a:Int, _ last:Int, _ b:Int) {
        if first == last { setTime(first, seconds:a..<b); return }
        if b == 0 { setSpan(first, a, last-1, 86400); return }
        custom = AcrossDays(distance:last-first, start:a, end:b)
        scale = .custom; day = last; range = nil
        changedTime(); scrollTo("top")
    }
    func setTime(_ d: Int, seconds: Range<Int>) {
        scale = .day; day = d
        range = seconds == 0..<86400 ? nil : (seconds.lowerBound / 900 ..< (seconds.upperBound + 899) / 900)
        if (seconds.lowerBound % 900 != 0 || seconds.upperBound % 900 != 0) { exact = seconds }
        changedTime(); scrollTo("top")
    }

}

extension HistoryDay {
    static func clockOrSeconds(_ s: Int) -> String { s % 60 == 0 ? clock(s) : clocks(s) }
}

private extension NSScrollView {
    func move(to y: CGFloat) {
        let clip = contentView
        var frame = clip.bounds
        frame.origin.y = y
        clip.scroll(to:clip.constrainBoundsRect(frame).origin)
        reflectScrolledClipView(clip)
    }
}

/// Only the scroll view follows a new request. The destination rows report
/// their positions, without all subscribing to the selected identifier.
struct PageNavigation: ViewModifier {
    let store: DesktopStore
    let scroll: ScrollViewProxy
    @State private var previous = 0
    private struct Request: Equatable {
        let page: Page
        let scale: Scale
        let span: Range<Date>?
        let query: String
        let reader: String?
        let tick: Int
    }

    func body(content: Content) -> some View {
        let dated = store.query.isEmpty ? store.reader == nil && store.page != .ai : !store.search.anywhere
        let request = Request(page:store.page, scale:store.scale, span:dated ? store.interval : nil,
                              query:store.query, reader:store.query.isEmpty ? store.reader?.id : nil, tick:store.scrollTick)
        content
            .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) { event in
                guard let view = event.object as? NSScrollView, view === store.scroller else { return }
                store.scrollID = ""
                store.reading.pendingY = nil
                store.place = nil
            }
            .task(id: request) {
                guard !Task.isCancelled, request.tick == store.scrollTick else { return }
                // A new page without an explicit target starts at the top.
                // Never ask the proxy to go there as well as restoring a row.
                let explicit = !store.scrollID.isEmpty && previous != request.tick
                previous = request.tick
                if explicit {
                    await move(to: store.scrollID, tick:request.tick, position: store.scrollPosition)
                } else {
                    scroll.scrollTo("top", anchor:.top)
                }
            }
    }

    private func move(to id: String, tick: Int, position: ReadingPosition?) async {
        let date = id.hasPrefix("day") && store.page == .summary
        let top = date || id == "top" || id.hasPrefix("para")
        let selected = store.target == id || store.records.selection == id || !store.query.isEmpty
        let anchor: UnitPoint? = top ? .top : (selected ? UnitPoint(x:0.5, y:0.25) : nil)
        // A lazy container may first need the enclosing day, then the
        // destination itself. Stop as soon as the real frame is available.
        let day = store.page == .summary && store.scale != .day && store.reader == nil &&
            store.query.isEmpty && !store.byTopic ? store.noteIndex.row(id)?.day : nil
        if store.page == .raw && selected && position == nil {
            scroll.scrollTo(id, anchor:anchor)
        }
        for pass in 0..<3 {
            await Task.yield()
            guard !Task.isCancelled, tick == store.scrollTick, id == store.scrollID else { return }
            store.scroller?.window?.contentView?.layoutSubtreeIfNeeded()
            if let view = store.scroller {
                let bounds = view.contentView.bounds
                if let position, position.row == nil {
                    view.move(to:position.y)
                    return
                }
                if id == "top" { view.move(to:0); return }
                if let frame = store.rowFrame(id, in:view) {
                    if let saved = position?.row {
                        view.move(to:frame.minY - saved.offset)
                    } else if top || selected || frame.minY < bounds.minY || frame.maxY > bounds.maxY {
                        let room = max(0, bounds.height - frame.height)
                        let inset = date ? 8 : top ? 0 : selected ? room * 0.25 : min(86, bounds.height * 0.2)
                        view.move(to:frame.minY - inset)
                    }
                    return
                }
            }
            if pass == 0, let day {
                scroll.scrollTo("day\(max(day, store.days.first ?? day))", anchor:.top)
            } else if pass < 2 {
                scroll.scrollTo(id, anchor:anchor)
            } else if let position {
                store.scroller?.move(to:position.y)
            }
        }
    }
}

/// Where a row is, asked of the view itself. What SwiftUI reports about it
/// stays away for a row that goes and comes back to the same place.
private struct RowSpot: NSViewRepresentable {
    let id: String, store: DesktopStore
    final class Spot: NSView {
        var id = ""
        override func hitTest(_ point:NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Spot {
        let view = Spot()
        store.rowSpots.add(view)
        return view
    }
    func updateNSView(_ view:Spot, context:Context) { view.id = id }
}
extension DesktopStore {
    fileprivate func rowFrame(_ id: String, in scroller: NSScrollView) -> CGRect? {
        guard let doc = scroller.documentView else { return nil }
        for case let spot as RowSpot.Spot in rowSpots.allObjects where spot.id == id && spot.enclosingScrollView === scroller {
            return spot.convert(spot.bounds, to:doc)
        }
        return nil
    }
    /// The rows that are laid out, in the coordinates of the page.
    var rowFrames: [String:CGRect] {
        rowSpots.allObjects.reduce(into:[:]) { out, view in
            guard let spot = view as? RowSpot.Spot, spot.window != nil, let page = spot.enclosingScrollView?.documentView else { return }
            out[spot.id] = spot.convert(spot.bounds,to:page)
        }
    }
}
extension View {
    @MainActor func destination(_ id:String,_ store:DesktopStore) -> some View {
        background { RowSpot(id:id,store:store).allowsHitTesting(false).accessibilityHidden(true) }
            .id(id)
    }
}
