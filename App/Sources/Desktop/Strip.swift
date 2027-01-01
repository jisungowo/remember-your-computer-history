import SwiftUI

/// 每页记住日期范围。点日内刻度只移动阅读位置。
struct TimeHead: View {
    let store: DesktopStore
    private let source: StatsSource
    @State private var calendar = false
    @State private var editSpan = false
    init(store:DesktopStore) { self.store = store; source = store.stats }

    var body: some View {
        let request = StatsRequest(store)
        let usage = store.page == .stats || store.page == .summary
        let period = usage ? source.shown(store) : nil
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                if store.scale == .custom {
                    Button { editSpan = true; calendar = true } label: {
                        Text(store.rangeTitle).font(Look.meta.weight(.medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                    }.buttonStyle(.plain).disabled(store.page != .stats)
                        .help(store.rangeTitle)
                        .popover(isPresented:$calendar) { StatisticsRange(store:store) { calendar = false } }
                } else {
                    step("chevron.left", -1, Words.timeline.previous)
                    Button { editSpan = false; calendar = true } label: {
                        Text(store.range == nil ? store.rangeTitle : HistoryDay.short(store.day, relativeTo:store.today))
                            .fontWeight(.semibold).lineLimit(1).minimumScaleFactor(0.87)
                    }.buttonStyle(.plain).help(store.scale == .day ? Words.timeline.chooseDate : Words.timeline.chooseEndDate)
                        .popover(isPresented:$calendar,arrowEdge:.bottom) {
                            if editSpan && store.page == .stats {
                                StatisticsRange(store:store) { calendar = false }
                            } else {
                                VStack(spacing: 8) {
                                    DatePicker("", selection:Binding(get:{ HistoryDay.date(store.day) },set:{
                                        store.day = max(HistoryDay.oldest + store.length - 1,min(0,HistoryDay.offset($0)))
                                        calendar = false
                                    }), in:HistoryDay.date(HistoryDay.oldest + store.length - 1)...HistoryDay.date(0),displayedComponents:.date)
                                        .datePickerStyle(.graphical).labelsHidden().environment(\.calendar,HistoryDay.calendar)
                                        .environment(\.locale,interfaceLocale)
                                    if store.page == .stats {
                                        Divider()
                                        Button(L("自选时段…","Custom Range…")) { editSpan = true }
                                    }
                                }.padding(12).fixedSize()
                            }
                        }
                    step("chevron.right", 1, Words.timeline.next)
                    if store.day < 0 && store.range == nil {
                        let tip = store.scale == .day ? Words.timeline.goToToday : Words.timeline.latestDays(storeLength: "\(store.length)")
                        let title = store.scale == .day ? Words.find.today : Words.timeline.latest(storeLength: "\(store.length)")
                        Button(title) { store.returnToLatest() }
                            .controlSize(.small).buttonStyle(.bordered).fixedSize()
                            .help(tip + "  ⌘T").accessibilityLabel(tip)
                    }
                }
                Spacer(minLength:0)
                if store.range != nil && store.scale == .day {
                    Button { store.range = nil } label: {
                        HStack(spacing:4) {
                            Text(store.rangeLabel).monospacedDigit()
                            Image(systemName:"xmark.circle.fill").accessibilityHidden(true)
                        }.font(.caption.weight(.medium)).fixedSize()
                    }.buttonStyle(.borderless).help(Words.statistics.showFullDay).accessibilityLabel(store.rangeLabel + Words.timeline.showFullDay)
                }
                Picker(Words.timeline.dateRange, selection: Binding(get:{store.scale},set:store.chooseScale)) { ForEach(Scale.allCases.filter { $0 != .custom || store.scale == .custom }, id: \.self) { Text($0.label).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.regular).fixedSize()
            }
            if store.page == .stats {
                StackChart(store:store, period:period)
            } else if store.days.count <= 60 && !(store.page == .raw && store.target != nil) {
                if store.page == .clips || store.page == .raw {
                    RecordStrip(store:store)
                } else {
                    ActivityStrip(store:store, period:period, request:request, failed:source.request == request && source.issue != nil)
                }
            }
            if store.page == .raw && store.target == nil {
                RecordFilters(store:store,source:store.source).padding(.bottom,Look.related)
            }
        }.padding(.horizontal, Look.edge).padding(.top, 8).padding(.bottom, Look.related).frame(maxWidth: Look.width).frame(maxWidth: .infinity)
            .task(id:usage ? Load(request:request,version:store.versions.statistics) : nil) {
                guard usage else { return }
                await source.load(request, version:store.versions.statistics, now:store.now)
                if store.page == .stats { store.settle() }
            }
    }

    private struct Load:Equatable { let request:StatsRequest, version:Int }
    private func step(_ symbol: String, _ by: Int, _ help: String) -> some View {
        Button { store.step(by) } label: {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).frame(width: 18, height: 20).contentShape(Rectangle())
        }.buttonStyle(.borderless).help(help).accessibilityLabel(help)
            .disabled(by < 0 ? store.days.first! <= HistoryDay.oldest : !store.canForward)
    }
}

/// Browsing a time interval never changes how statistics are retained.
private struct StatisticsRange: View {
    let store: DesktopStore
    let close: () -> Void
    @State private var start: Date
    @State private var end: Date
    private let bounds = HistoryDay.date(HistoryDay.oldest)...HistoryDay.date(1)

    init(store: DesktopStore, close: @escaping () -> Void) {
        self.store = store
        self.close = close
        _start = State(initialValue:store.interval.lowerBound)
        _end = State(initialValue:store.interval.upperBound)
    }
    var body: some View {
        VStack(alignment:.leading,spacing:Look.section) {
            DatePicker(L("从","From"),selection:$start,in:bounds,displayedComponents:[.date,.hourAndMinute])
            DatePicker(L("到","To"),selection:$end,in:bounds,displayedComponents:[.date,.hourAndMinute])
            HStack {
                Button(Words.common.cancel,action:close).keyboardShortcut(.cancelAction)
                Spacer()
                Button(L("查看统计","View Statistics")) {
                    guard start < end else { return }
                    close()
                    store.setSpan(HistoryDay.offset(start),HistoryDay.seconds(start),
                                  HistoryDay.offset(end),HistoryDay.seconds(end))
                }.disabled(start >= end || start >= Date()).keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width:298)
            .environment(\.calendar,HistoryDay.calendar)
            .environment(\.locale,interfaceLocale)
    }
}

struct RangeActions: View {
    let store: DesktopStore
    var body: some View {
        if store.range != nil { Button(Words.statistics.showFullDay) { store.range = nil } }
        if store.page != .raw {
            Button(Words.mainUI.viewRecords) {
                let seconds = store.exact
                store.inspect(.raw, day:store.day, range:store.range)
                store.exact = seconds
            }
        }
    }
}

/// 夏令时跳过的时刻在本地日历里可能不存在。使用空区间代表这一格。
extension HistoryDay {
    /// The quarter-hour edges are the same across redraws and pages.
    /// Compute wall-clock edges with the calendar, including missing or
    /// repeated hours, instead of stepping forward by 900 seconds.
    struct Grid {
        let edges: [Date]
        let slots: [(span: Range<Date>, label: String)]

        init(date: Date) {
            let dates = (0...96).map { HistoryDay.start(0, $0 * 900, relativeTo:date) }
            edges = dates
            slots = zip(dates, dates.dropFirst()).map { begin, end in
                let span = begin..<max(begin, end)
                return (span, HistoryDay.span(span.lowerBound, span.upperBound))
            }
        }

        func range(from lo: Int, to hi: Int) -> Range<Date> {
            func edge(_ s: Int) -> Date {
                if s.isMultiple(of: 900), edges.indices.contains(s / 900) { return edges[s / 900] }
                return HistoryDay.start(0, s, relativeTo:edges[0])
            }
            let start = edge(lo)
            return start..<max(start, edge(hi))
        }
    }

    @MainActor private static var current: (date: Date, grid: Grid)?
    @MainActor static func grid(_ d: Int, relativeTo today: Date = base) -> Grid {
        let start = date(d, relativeTo:today)
        if let current, current.date == start { return current.grid }
        let grid = Grid(date:start)
        current = (start, grid)
        return grid
    }

    static func statRange(_ d: Int, _ lo: Int, _ hi: Int, relativeTo today: Date = base) -> Range<Date> {
        let begin = start(d, lo, relativeTo:today)
        return begin..<max(begin,start(d, hi, relativeTo:today))
    }
}

/// 同一张图的高度、悬浮读数和点击区域都来自同一份数据。
private enum StripMeasure {
    case duration, clipboard, records
    func label(_ n:Int) -> String {
        switch self {
        case .duration: return Words.timeline.separator + usageTime(n)
        case .clipboard: return Words.history.countItems(count: n)
        case .records: return Words.timeline.countRecords(count: n)
        }
    }
}

private struct StripPoint {
    let span:Range<Date>
    let value:Int?
    let unavailable:Bool, failed:Bool, future:Bool
    let label:String, spoken:String
    var visible:Bool { !future && !unavailable && !failed && (value ?? 0) > 0 }
    static func tick(day:Bool, index:Int, count:Int) -> String {
        if day { return index%12 == 0 ? String(format:"%02d",index/4) : "" }
        let n = HistoryDay.calendar.component(.day,from:HistoryDay.date(index))
        return count <= 7 ? "\(HistoryDay.week(index)) \(n)" : "\(n)"
    }
}

// 只统计屏幕列表中实际可到达的项目，覆盖所有分页。重复项归到合并后显示的时间。
extension DesktopStore {
    func recordBins() -> [Int:Int] {
        let clips = page == .clips, daily = scale == .day
        let key = RecordScope(self,clips)
        let bins = clips ? source.clipIndex(key, records)?.bins : source.activity[key]?.bins
        return bins?.counts(daily: daily) ?? [:]
    }
}

private struct RecordStrip:View {
    let store: DesktopStore
    var body:some View {
        let daily = store.scale == .day, days = store.days
        let counts = store.recordBins()
        let grid = daily ? HistoryDay.grid(store.day, relativeTo:store.today) : nil
        let points = (daily ? Array(0..<96) : days).map { i -> StripPoint in
            let span: Range<Date>
            if let grid { span = grid.slots[i].span }
            else {
                let range = store.seconds(i)
                span = HistoryDay.statRange(i, range.lowerBound, range.upperBound, relativeTo:store.today)
            }
            return StripPoint(span:span,value:counts[i] ?? 0,unavailable:false,failed:false,
                              future:span.lowerBound >= store.now,
                              label:StripPoint.tick(day:daily,index:i,count:days.count),
                              spoken:grid?.slots[i].label ?? HistoryDay.full(i))
        }
        StripPlot(points:points,measure:store.page == .clips ? .clipboard : .records,day:daily,
                  now:daily && store.day == 0 ? HistoryDay.seconds(store.now) : nil,
                  bounds:daily && store.range != nil ? store.seconds(store.day) : nil) { i in
            if daily { store.locateTime(i) } else { store.locateDay(days[i]) }
        }.id(RecordScope(store,store.page == .clips))
    }
}

private struct ActivityStrip:View {
    let store: DesktopStore
    let period:StatPeriod?
    let request:StatsRequest
    let failed:Bool

    private func points(_ day:Bool, days:[Int]) -> [StripPoint] {
        let now = period?.span.upperBound ?? store.now
        let grid = day ? HistoryDay.grid(store.day, relativeTo:store.today) : nil
        return (day ? Array(0..<96) : days).map { i in
            let span:Range<Date>, spoken:String
            if let grid {
                (span, spoken) = grid.slots[i]
            } else {
                let r = store.minutesSpan(i)
                span = HistoryDay.statRange(i,r.lowerBound,r.upperBound, relativeTo:store.today)
                spoken = HistoryDay.full(i)
            }
            let seconds = period?.duration(span)
            let unavailable = span.isEmpty || (period?.unavailable(span) ?? false)
            return StripPoint(span:span,value:seconds,unavailable:unavailable,failed:failed,
                              future:span.lowerBound >= now,label:StripPoint.tick(day:day,index:i,count:days.count),spoken:spoken)
        }
    }

    var body:some View {
        let day = store.scale == .day, days = store.days
        let list = points(day,days:days)
        let bounds = day && store.range != nil ? store.seconds(store.day) : nil
        let now = day && store.day == 0 ? HistoryDay.seconds(period?.span.upperBound ?? store.now) : nil
        StripPlot(points:list,measure:.duration,day:day,now:now,bounds:bounds,
                  summary:day && store.page == .summary && bounds == nil ? store : nil) { i in
            if day { store.locateTime(i) } else { store.locateDay(days[i]) }
        }.id(request.span)
    }
}

/// The time under a note is independent of the axes, ticks, tooltips
/// and accessibility buttons, even while the list scrolls under the mouse.
private struct SummaryHighlight: View {
    let store: DesktopStore
    @ObservedObject var pointed: Pointed
    let points: [StripPoint]
    let unit, base: CGFloat

    var body: some View {
        let note = (pointed.id ?? store.target).flatMap { store.noteIndex.row($0) }
        Canvas { g, _ in
            guard let note else { return }
            for (i, p) in points.enumerated() where note.start < p.span.upperBound && note.end > p.span.lowerBound {
                p.draw(&g, index:i, count:points.count, unit:unit, base:base, top:900, day:true, on:true, dim:false)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

private extension StripPoint {
    func draw(_ g: inout GraphicsContext, index:Int, count:Int, unit:CGFloat, base:CGFloat,
              top:CGFloat, day:Bool, on:Bool, dim:Bool) {
        guard !future else { return }
        let x = CGFloat(index) * unit
        let gap:CGFloat = day ? 0.5 : count <= 7 ? 3 : 1
        let w = max(1,unit-2*gap)
        if on {
            let rect = CGRect(x:x+gap,y:1,width:w,height:base-1)
            g.fill(Path(roundedRect:rect,cornerRadius:day ? 1:2),with:.color(.accentColor.opacity(0.10)))
        }
        if let value, visible {
            let h = min(base-2,max(3,CGFloat(value)/top*(base-2)))
            let path = Path(roundedRect:CGRect(x:x+gap,y:base-h,width:w,height:h),cornerRadius:day ? 1.1:2)
            g.fill(path,with:.color(on ? .accentColor : .secondary.opacity(dim ? 0.27:0.61)))
        } else if !day && value == nil && !unavailable && !failed {
            g.fill(Path(CGRect(x:x+unit/2,y:base-4,width:1,height:4)),with:.color(.secondary.opacity(0.5)))
        }
    }
}

/// 移动鼠标只更新本图。所有跨度共用同一浮层和点击热区。
private struct StripPlot:View {
    let points:[StripPoint], measure:StripMeasure, day:Bool, now:Int?, bounds:Range<Int>?
    var summary:DesktopStore? = nil
    let press:(Int)->Void
    @State private var pointer:Int?
    private let base:CGFloat = 25
    private var active:Int? {
        guard let i = pointer, points.indices.contains(i), points[i].visible else {return nil}
        return i
    }

    var body:some View {
        let top:CGFloat = measure == .duration && day ? 900 : CGFloat(max(measure == .duration ? 3600 : 1,points.compactMap(\.value).max() ?? 0))
        let selected = active
        GeometryReader { box in
            let unit = box.size.width / CGFloat(max(1,points.count))
            Canvas { g, size in
                if let bounds {
                    let rect = CGRect(x:CGFloat(bounds.lowerBound)/900*unit,y:0,width:max(2,CGFloat(bounds.count)*unit/900),height:base)
                    g.fill(Path(roundedRect:rect,cornerRadius:2),with:.color(.accentColor.opacity(0.14)))
                }
                for (i,p) in points.enumerated() {
                    let x = CGFloat(i)*unit
                    let on = i == selected || (bounds?.overlaps(i*900..<(i+1)*900) ?? false)
                    p.draw(&g, index:i, count:points.count, unit:unit, base:base, top:top, day:day, on:on, dim:bounds != nil)
                    if day {
                        if !p.label.isEmpty {
                            g.fill(Path(CGRect(x:x,y:base,width:1,height:4)),with:.color(.secondary.opacity(0.5)))
                            g.draw(Text(p.label).font(.system(size:10)).monospacedDigit().foregroundStyle(.secondary),
                                   at:CGPoint(x:x+3,y:base+10),anchor:.leading)
                        }
                    } else {
                        drawDateTick(&g,label:p.label,index:i,count:points.count,unit:unit,y:base+10,selected:selected)
                    }
                }
                g.fill(Path(CGRect(x:0,y:base,width:size.width,height:1)),with:.color(.secondary.opacity(0.3)))
            }
            .overlay(alignment:.topLeading) {
                if let summary {
                    SummaryHighlight(store:summary,pointed:summary.pointed,points:points,unit:unit,base:base)
                }
                if let now {
                    Color.red.frame(width:1.5,height:base).offset(x:CGFloat(now)/900*unit,y:1)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover {
                if case .active(let p) = $0, unit>0 {
                    let i = max(0,min(points.count-1,Int(p.x/unit)))
                    if i != pointer { pointer=i }
                } else { pointer=nil }
            }
            .onTapGesture { p in
                guard unit>0 else { return }
                let i = Int(p.x/unit)
                if points.indices.contains(i), points[i].visible { press(i) }
            }
            .overlay(alignment:.topLeading) {
                if let i = selected {
                    let left = (CGFloat(i)+0.5)*unit > box.size.width/2
                    let half = box.size.width/2
                    HStack(spacing:7) {
                        if day { Text(points[i].spoken).foregroundStyle(.secondary) }
                        Text(measure.label(points[i].value ?? 0)).fontWeight(.medium)
                    }.font(Look.meta).monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
                        .padding(.horizontal,8).padding(.vertical,4)
                        .background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:6))
                        .overlay(RoundedRectangle(cornerRadius:6).strokeBorder(.separator))
                        .shadow(color:.black.opacity(0.10),radius:3,y:1)
                        .frame(width:max(1,half-unit/2-5),alignment:left ? .trailing : .leading)
                        .offset(x:left ? (CGFloat(i)+0.5)*unit-half : CGFloat(i+1)*unit+5, y:0)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
        }.frame(height:base+18)
        .accessibilityRepresentation {
            HStack {
                ForEach(points.indices,id:\.self) { i in
                    if points[i].visible {
                        Button(points[i].spoken + " " + measure.label(points[i].value ?? 0)) { press(i) }
                    }
                }
            }
        }
    }
}

/// 日期只在横轴显示一次。月视图悬停时补上所指的刻度，为它留出两侧的字宽。
func drawDateTick(_ g:inout GraphicsContext,label:String,index:Int,count:Int,unit:CGFloat,y:CGFloat,selected:Int?) {
    let on = index == selected
    let regular = count <= 7 || (count-1-index)%max(2,(count+5)/6) == 0
    let near = selected.map { CGFloat(abs(index-$0))*unit < 20 } ?? false
    guard on || (regular && !near) else { return }
    let tick = Text(label).font(.system(size:10,weight:on ? .semibold:.regular))
        .monospacedDigit().foregroundStyle(on ? Color.accentColor : Color.secondary)
    let x = min(CGFloat(count)*unit-7,max(7,(CGFloat(index)+0.5)*unit))
    g.draw(tick,at:CGPoint(x:x,y:y))
}
