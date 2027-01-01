import SwiftUI

/// A visible row can move when more rows arrive or the window changes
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

struct PageScrollMark: NSViewRepresentable {
    let store: DesktopStore
    func makeNSView(context:Context) -> NSView {
        let view = NSView()
        store.pageMarker = view
        return view
    }
    func updateNSView(_ view:NSView, context:Context) { store.pageMarker = view }
}

extension DesktopStore {
    func readingPosition(track: Bool, preferring landing: String?) -> ReadingPosition? {
        scroller.map { scroll in
            let y = scroll.contentView.bounds.minY
            let trackRows = y > 1 && track && (page == .summary || page == .raw || page == .clips)
            let rows = trackRows ? visibleRows(in: scroll) : []
            // Keep a selected record in place if it is still in view.
            // Merely being selected is not a reason to return to it.
            let row = rows.first { item in
                guard item.id == landing else { return false }
                // A container can cover the whole page long after its
                // header has passed. Keep the visible child in that case.
                return item.offset >= 0 || !(records.openGroups.contains(item.id) ||
                    (page == .summary && item.id.hasPrefix("day")))
            } ?? rows.first
            return ReadingPosition(y: y, row: row)
        }
    }
    // A search can cover a reader, which can in turn cover a retained day.
    // Only the currently visible layer supplies the scroll position.
    private var displayingReader: Bool { query.isEmpty && reader != nil }
    var scroller: NSScrollView? { (displayingReader ? readerMarker : pageMarker)?.enclosingScrollView }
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
    func scrollTo(_ id: String, position: ReadingPosition? = nil) {
        if page == .raw, query.isEmpty, !records.openGroups.isEmpty, rowFrames[id] == nil,
           let parent = recordParent(of: id) { records.landing = parent }
        scrollID = id
        scrollPosition = position
        scrollTick += 1
    }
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
    let active: Bool
    @State private var previous = 0
    @State private var manualTick: Int?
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
                guard active, let view = event.object as? NSScrollView, view === store.scroller else { return }
                manualTick = store.scrollTick
                store.scrollID = ""
                store.reading.pendingY = nil
                store.place = nil
            }
            .task(id: request) {
                guard active, !Task.isCancelled, request.tick == store.scrollTick else { return }
                // A new page without an explicit target starts at the top.
                // Never ask the proxy to go there as well as restoring a row.
                let explicit = previous != request.tick
                previous = request.tick
                // A scale change can clear a target too. Only a manual
                // scroll cancels the initial reset of the page.
                if explicit && manualTick == request.tick { return }
                if explicit && !store.scrollID.isEmpty {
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
        // destination itself.
        let timeline = store.page == .summary && store.reader == nil &&
            store.query.isEmpty && !store.byTopic
        let note = timeline ? store.noteIndex.row(id) : nil
        let parent = note.flatMap { item in
            store.openParts.compactMap { store.noteIndex[$0] }.first { $0.holds(item) }
        }
        let day = (parent ?? note).map { store.offset($0.start) }
        if store.page == .raw && selected && position == nil {
            scroll.scrollTo(id, anchor:anchor)
        }
        // After a long jump, LazyVStack can replace its height estimates
        // even if the requested view existed. Check the destination after
        // layout has had a turn, stopping when two positions agree.
        let lazyRows = date || day != nil || store.page == .clips && store.query.isEmpty && !top
        let count = lazyRows ? 6 : 3
        var previousY: CGFloat?
        for pass in 0..<count {
            if pass == 0 || !lazyRows { await Task.yield() }
            else { await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } } }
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
                    let reached = view.contentView.bounds.minY
                    // Two requests for the same offset are not evidence that
                    // the first one held. A lazy section may have moved again
                    // between passes as its children became visible.
                    if !lazyRows || previousY == reached && bounds.minY == reached { return }
                    previousY = reached
                    continue
                }
            }
            previousY = nil
            if pass == 0, store.scale != .day, let day {
                scroll.scrollTo("day\(max(day, store.days.first ?? day))", anchor:.top)
            } else if pass == 1, let parent {
                scroll.scrollTo(parent.id, anchor:.top)
            } else if pass < count - 1 {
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
    let id: String, store: DesktopStore, reader: Bool
    final class Spot: NSView {
        var id = ""
        var reader = false
        override func hitTest(_ point:NSPoint) -> NSView? { nil }
    }
    func makeNSView(context: Context) -> Spot {
        let view = Spot()
        store.rowSpots.add(view)
        return view
    }
    func updateNSView(_ view:Spot, context:Context) {
        view.id = id
        view.reader = reader
    }
}
extension DesktopStore {
    fileprivate func rowFrame(_ id: String, in scroller: NSScrollView) -> CGRect? {
        guard let doc = scroller.documentView else { return nil }
        let reading = displayingReader
        for case let spot as RowSpot.Spot in rowSpots.allObjects
            where spot.reader == reading && spot.id == id && spot.enclosingScrollView === scroller {
            return spot.convert(spot.bounds, to:doc)
        }
        return nil
    }
    /// The rows that are laid out, in the coordinates of the page.
    var rowFrames: [String:CGRect] {
        let reading = displayingReader
        return rowSpots.allObjects.reduce(into:[:]) { out, view in
            guard let spot = view as? RowSpot.Spot, spot.reader == reading, spot.window != nil, let page = spot.enclosingScrollView?.documentView else { return }
            out[spot.id] = spot.convert(spot.bounds,to:page)
        }
    }
}
extension View {
    @MainActor func destination(_ id:String,_ store:DesktopStore, reader: Bool = false) -> some View {
        background { RowSpot(id:id,store:store,reader:reader).allowsHitTesting(false).accessibilityHidden(true) }
            .id(id)
    }
}
