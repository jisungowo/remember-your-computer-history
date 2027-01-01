import SwiftUI

/// 每页记住日期范围。点日内刻度只移动阅读位置。
struct TimeHead: View {
    @ObservedObject var store: DesktopStore
    @ObservedObject private var source: StatsSource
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
                        Text(store.range == nil ? store.rangeTitle : HistoryDay.short(store.day))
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
                StackChart(store:store, source:source, period:period)
            } else if store.days.count <= 60 && !(store.page == .raw && store.target != nil) {
                if store.page == .clips || store.page == .raw {
                    RecordStrip(store:store,source:store.source)
                } else {
                    ActivityStrip(store:store,source:source,period:period,request:request)
                }
            }
            if store.page == .raw && store.target == nil {
                RecordFilters(store:store,source:store.source).padding(.bottom,Look.related)
            }
        }.padding(.horizontal, store.tuning.edge).padding(.top, 8).padding(.bottom, Look.related).frame(maxWidth: store.tuning.width).frame(maxWidth: .infinity)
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
    @ObservedObject var store: DesktopStore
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
    @ObservedObject var store: DesktopStore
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
    static func statRange(_ d: Int, _ lo: Int, _ hi: Int) -> Range<Date> {
        let begin = start(d,lo)
        return begin..<max(begin,start(d,hi))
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
    let span:Range<Date>, slice:Range<Date>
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
        var counts = [Int:Int]()
        if clips {
            for item in source.clipGroups(key,records) {
                counts[daily ? item.hit.sec/900 : item.hit.day, default:0] += 1
            }
        } else if let overview = source.activity[key] {
            for item in overview.activities {
                let date = item.interval.lowerBound
                let slot = daily ? HistoryDay.seconds(date)/900 : item.day
                if let earlier = overview.earlier, (daily ? date : HistoryDay.date(slot)) < earlier { continue }
                counts[slot,default:0] += item.count
            }
        }
        return counts
    }
}

private struct RecordStrip:View {
    @ObservedObject var store:DesktopStore
    @ObservedObject var source:RecordSource
    var body:some View {
        let daily = store.scale == .day, days = store.days
        let counts = store.recordBins()
        let points = (daily ? Array(0..<96) : days).map { i -> StripPoint in
            let range = daily ? i*900..<(i+1)*900 : store.seconds(i)
            let span = HistoryDay.statRange(daily ? store.day : i,range.lowerBound,range.upperBound)
            return StripPoint(span:span,slice:span,value:counts[i] ?? 0,unavailable:false,failed:false,
                              future:span.lowerBound >= store.now,
                              label:StripPoint.tick(day:daily,index:i,count:days.count),
                              spoken:daily ? HistoryDay.span(span.lowerBound,span.upperBound) : HistoryDay.full(i))
        }
        StripPlot(points:points,measure:store.page == .clips ? .clipboard : .records,day:daily,
                  now:daily && store.day == 0 ? HistoryDay.seconds(store.now) : nil,
                  bounds:daily && store.range != nil ? store.seconds(store.day) : nil,hovered:nil,
                  probe:nil) { i in
            if daily { store.locateTime(i) } else { store.locateDay(days[i]) }
        }.id(RecordScope(store,store.page == .clips))
    }
}

private struct ActivityStrip:View {
    @ObservedObject var store:DesktopStore
    @ObservedObject var source:StatsSource
    let period:StatPeriod?
    let request:StatsRequest

    private func points(_ day:Bool, days:[Int]) -> [StripPoint] {
        let now = period?.span.upperBound ?? store.now
        return (day ? Array(0..<96) : days).map { i in
            let span:Range<Date>, slice:Range<Date>, spoken:String
            if day {
                span = HistoryDay.statRange(store.day,i*900,(i+1)*900)
                slice = HistoryDay.statRange(store.day,i/4*3600,(i/4+1)*3600)
                spoken = HistoryDay.span(span.lowerBound,span.upperBound)
            } else {
                let r = store.minutesSpan(i)
                span = HistoryDay.statRange(i,r.lowerBound,r.upperBound)
                slice = span
                spoken = HistoryDay.full(i)
            }
            let part = source.cached(slice) ?? period
            let seconds = part?.duration(span)
            let unavailable = span.isEmpty || (part.map { row in
                row.missingThroughout(span) != nil || (row.present == 0 && row.away == 0 && row.unknown > 0)
            } ?? false)
            let failed = source.request == request && (source.issue != nil || source.failed.contains(slice))
            return StripPoint(span:span,slice:slice,value:seconds,unavailable:unavailable,failed:failed,
                              future:span.lowerBound >= now,label:StripPoint.tick(day:day,index:i,count:days.count),spoken:spoken)
        }
    }

    var body:some View {
        let day = store.scale == .day, days = store.days
        let list = points(day,days:days)
        let ready:StatsRequest? = period == nil ? nil : request
        let bounds = day && store.range != nil ? store.seconds(store.day) : nil
        let now = day && store.day == 0 ? HistoryDay.seconds(period?.span.upperBound ?? store.now) : nil
        PointedStrip(store:store,pointed:store.pointed,points:list,day:day,now:now,bounds:bounds) { i in
            if day { store.locateTime(i) } else { store.locateDay(days[i]) }
        }.id(request.span)
        .task(id:ready) {
            guard let ready else { return }
            // 统计最多返回 100 段。日内缺明细时按小时补，避免对每根 15 分钟柱单独查询。
            var needed = [Range<Date>]()
            for p in list where !p.future && !p.unavailable && !p.failed && p.value == nil && p.slice != needed.last {
                needed.append(p.slice)
            }
            await source.breakdown(needed,for:ready)
        }
    }
}

private struct PointedStrip:View {
    let store:DesktopStore
    @ObservedObject var pointed:Pointed
    let points:[StripPoint], day:Bool, now:Int?, bounds:Range<Int>?
    let press:(Int)->Void
    var body:some View {
        let hovered = day && store.page == .summary ? (pointed.id ?? store.target).flatMap { id in
            store.notes.first { $0.id == id || id.hasSuffix("/" + $0.id) }
        } : nil
        StripPlot(points:points,measure:.duration,day:day,now:now,bounds:bounds,hovered:hovered,probe:nil,press:press)
    }
}

/// 移动鼠标只更新本图。所有跨度共用同一浮层和点击热区。
private struct StripPlot:View {
    let points:[StripPoint], measure:StripMeasure, day:Bool, now:Int?, bounds:Range<Int>?, hovered:Note?, probe:Int?
    let press:(Int)->Void
    @State private var pointer:Int?
    private let base:CGFloat = 25
    private var active:Int? {
        guard let i = probe ?? pointer, points.indices.contains(i), points[i].visible else {return nil}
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
                    let on = i == selected || (bounds?.overlaps(i*900..<(i+1)*900) ?? hovered.map { $0.start < p.span.upperBound && $0.end > p.span.lowerBound } ?? false)
                    let gap:CGFloat = day ? 0.5 : points.count <= 7 ? 3 : 1
                    let w = max(1,unit-2*gap)
                    if !p.future {
                        if on {
                            let rect = CGRect(x:x+gap,y:1,width:w,height:base-1)
                            g.fill(Path(roundedRect:rect,cornerRadius:day ? 1:2),with:.color(.accentColor.opacity(0.10)))
                        }
                        if let value = p.value, p.visible {
                            let h = min(base-2,max(3,CGFloat(value)/top*(base-2)))
                            let path = Path(roundedRect:CGRect(x:x+gap,y:base-h,width:w,height:h),cornerRadius:day ? 1.1:2)
                            g.fill(path,with:.color(on ? .accentColor : .secondary.opacity(bounds == nil ? 0.61:0.27)))
                        } else if !day && p.value == nil && !p.unavailable && !p.failed {
                            g.fill(Path(CGRect(x:x+unit/2,y:base-4,width:1,height:4)),with:.color(.secondary.opacity(0.5)))
                        }
                    }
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
                if let now {
                    g.fill(Path(CGRect(x:CGFloat(now)/900*unit,y:1,width:1.5,height:base)),with:.color(.red))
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
