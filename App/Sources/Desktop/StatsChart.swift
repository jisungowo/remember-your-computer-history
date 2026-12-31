import SwiftUI

/// 默认只读一次整段统计。点按应用或网站，再逐柱查对应时段的真实前台用时。
struct StackChart: View {
    @ObservedObject var store: DesktopStore
    @ObservedObject var source: StatsSource
    let period: StatPeriod?
    @State private var pointer: Int?
    @State private var pinned: Int?
    @State private var drag: ClosedRange<Int>?
    @State private var showingDetails = false
    private let tall: CGFloat = 83
    private let axis: CGFloat = 39

    private struct Column {
        let index: Int, span: Range<Date>, label: String, title: String
        let total: Int?, highlight: Int?, unavailable: Bool, future: Bool, failed: Bool
        var hasUsage: Bool { !future && !unavailable && (total ?? 0) > 0 }
    }
    private struct Breakdown: Equatable {
        let request: StatsRequest, loaded: Bool, focus: String?
    }
    private var day: Bool { store.scale == .day }
    private var quarter: Bool { day && store.range != nil && store.minutesSpan(store.day).count <= 21600 }
    private var step: Int { quarter ? 900 : 3600 }
    private var focus: StatUse? { period?.use(store.focus) }
    private var tint: Color { focus?.site == true ? .teal : .accentColor }
    private var chartTitle: String {
        if day { return quarter ? Words.statistics.usageByQuarterHour : Words.statistics.hourlyUsage }
        return store.days.count > 60 ? Words.statistics.usage : Words.statistics.dailyUsage
    }

    private func columns() -> [Column] {
        let now = period?.span.upperBound ?? store.now
        let selected = focus
        func item(_ i:Int, _ span:Range<Date>, _ label:String, _ title:String) -> Column {
            let piece = period == nil ? nil : source.cached(span)
            let value = piece?.present ?? period?.duration(span)
            let use = selected.flatMap { value == 0 ? 0 : piece?.focused($0) }
            // 只有整格都无法判断时才以“无记录”替代零值。部分缺失的区间和原因在统计详情中。
            let unavailable = piece.map { $0.present == 0 && $0.away == 0 && $0.unknown > 0 } ??
                (period?.missingThroughout(span) != nil)
            let failed = source.failed.contains(span) || (selected != nil && piece != nil && use == nil)
            return Column(index:i, span:span, label:label, title:title, total:value, highlight:use,
                          unavailable:unavailable, future:span.isEmpty || span.lowerBound >= now, failed:failed)
        }
        if day {
            let bounds = store.minutesSpan(store.day), step = self.step
            let ids = bounds.lowerBound / step ..< (bounds.upperBound+step-1) / step
            let spacing = max(1,(ids.count + (quarter ? 5 : 7)) / (quarter ? 6 : 8))
            return ids.map { i in
                let lo = max(i * step,bounds.lowerBound), hi = min((i+1)*step,bounds.upperBound)
                let span = HistoryDay.statRange(store.day,lo,hi)
                let label = quarter ? HistoryDay.clock(lo) : String(format:"%02d",lo / 3600)
                let end = max(span.lowerBound,min(span.upperBound,now))
                return item(i,span,(i - ids.lowerBound) % spacing == 0 ? label : "",HistoryDay.span(span.lowerBound,end))
            }
        }
        let days = store.days
        guard days.count <= 60 else { return [] }
        return days.map { d in
            let r = store.minutesSpan(d)
            let date = HistoryDay.calendar.component(.day,from:HistoryDay.date(d))
            let label = days.count <= 7 ? "\(HistoryDay.week(d)) \(date)" : "\(date)"
            return item(d,HistoryDay.statRange(d,r.lowerBound,r.upperBound),label,HistoryDay.short(d)+" "+HistoryDay.week(d))
        }
    }

    var body: some View {
        let items = columns()
        let key = Breakdown(request:StatsRequest(store),loaded:period != nil,focus:items.isEmpty ? nil : focus?.key)
        let top = day ? step : max(14400,((items.compactMap(\.total).max() ?? 0) + 7199) / 7200 * 7200)
        let needed = items.filter { !$0.future && !$0.failed && !$0.unavailable && ($0.total == nil || (focus != nil && $0.highlight == nil)) }.map(\.span)
        VStack(spacing:3) {
            legend(loading: period != nil && !needed.isEmpty, failed: items.contains(where:\.failed))
            if !items.isEmpty {
                GeometryReader { box in
                    let unit = max(1,(box.size.width-axis)/CGFloat(items.count))
                    Canvas { g, size in
                        grid(&g,width:size.width,top:top)
                        for (i,item) in items.enumerated() { draw(&g,item,at:i,unit:unit,top:top) }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover {
                        if case .active(let p) = $0, p.x >= 0, p.x < box.size.width-axis {
                            pointer = Int(p.x/unit)
                        } else { pointer = nil }
                    }
                    .gesture(select(items,unit:unit))
                    .contextMenu { if day { RangeActions(store:store) } }
                    .overlay(alignment:.topLeading) {
                        if drag == nil, let i = pointer ?? pinned, items.indices.contains(i), items[i].hasUsage {
                            let x = (CGFloat(i)+0.5)*unit
                            let offset = x > box.size.width/2 ? x-192 : x+8
                            tip(items[i]).offset(x:max(0,min(box.size.width-184,offset)),y:0).allowsHitTesting(false)
                        }
                    }
                }.frame(height:tall+18)
                .accessibilityElement().accessibilityLabel(focus.map { $0.label + Words.statistics.separator + chartTitle } ?? chartTitle)
                .accessibilityValue(items.filter { !$0.future }.map { item in
                    let time = focus == nil ? item.total : item.highlight
                    return item.title + " " + (item.unavailable ? Words.statistics.noRecords : time.map(usageTime) ?? Words.statistics.noDetails)
                }.joined(separator:Words.statistics.separator))
            }
        }.task(id:key) {
            if key.loaded {
                if key.focus == nil, store.focus != nil { store.focus = nil }
                await source.breakdown(needed,for:key.request)
            }
        }.onChange(of:key) { _, _ in
            pointer = nil; drag = nil; pinned = nil
        }
    }

    private func legend(loading:Bool,failed:Bool) -> some View {
        HStack(spacing:6) {
            if let focus, store.visibleStatFocus != focus.key {
                Button { store.focus = nil } label: {
                    HStack(spacing:5) {
                        Circle().fill(tint).frame(width:8,height:8)
                        Text(verbatim:focus.label).fontWeight(.medium).truncationMode(.middle)
                        Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).help(Words.statistics.clearHighlight)
                    .accessibilityLabel(Words.statistics.clearHighlightForFocuslabel(focusLabel: "\(focus.label)"))
            } else {
                Text(chartTitle)
                    .fontWeight(.medium).foregroundStyle(.secondary)
            }
            Spacer(minLength:2)
            if loading { ProgressView().controlSize(.mini).accessibilityLabel(Words.statistics.loadingDetails) }
            else if failed { Text(Words.statistics.someDetailsUnavailable).font(.caption).foregroundStyle(.secondary) }
            if let period {
                Button { showingDetails.toggle() } label: {
                    Image(systemName:"info.circle").frame(width:20,height:19).contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel(Words.statistics.howUsageIsEstimated)
                    .help(Words.statistics.howUsageIsEstimated)
                    .popover(isPresented:$showingDetails,arrowEdge:.bottom) { details(period).lineLimit(nil) }
            }
        }.font(.callout).lineLimit(1).frame(height:19)
    }

    private func gapLabel(_ gap:StatGap) -> String {
        let a = gap.span.lowerBound, b = gap.span.upperBound
        let cross = HistoryDay.offset(a) != HistoryDay.offset(b)
        var label = day && !cross ? "" : HistoryDay.short(HistoryDay.offset(a))+" "
        label += HistoryDay.clocks(HistoryDay.seconds(a)) + "–"
        if cross { label += HistoryDay.short(HistoryDay.offset(b))+" " }
        return label + HistoryDay.clocks(HistoryDay.seconds(b))
    }

    func details(_ p: StatPeriod) -> some View {
        VStack(alignment:.leading,spacing:7) {
            Text(Words.statistics.howUsageIsEstimated2).font(.headline)
            Text(HistoryDay.stamp(p.span.lowerBound)+" – "+HistoryDay.stamp(p.span.upperBound)).monospacedDigit().foregroundStyle(.secondary)
            Text(Words.statistics.awayTimeStartsAfterPruleMin(pRule: "\(p.rule)"))
            Text(Words.statistics.readingOrWatchingVideosCanCount)
            Text(Words.statistics.appsCountOnlyWhileInFront)
            if let start = p.provisionalFrom {
                let when = HistoryDay.offset(start) == 0 ? HistoryDay.clocks(HistoryDay.seconds(start)) : HistoryDay.stamp(start)
                Text(Words.statistics.usageSinceWhenMayChange(when: "\(when)"))
            }
            if p.differentRules { Text(Words.statistics.somePeriodsUseAnEarlierTimeout) }
            if p.unknown > 0 { Text(Words.statistics.usagetimepunknownOfUnknownActivityIsExcluded(usagetimePUnknown: "\(usageTime(p.unknown))")) }
            if p.unrecorded > 0 { Text(Words.statistics.excludedAppsAndWebsitesWereIn(usagetimePUnrecorded: "\(usageTime(p.unrecorded))")) }
            if p.unnamed > 0 { Text(Words.statistics.theFrontmostAppWasUnknownFor(usagetimePUnnamed: "\(usageTime(p.unnamed))")) }
            if p.changed { Text(Words.statistics.someRecordsWereDeletedAfterThese) }
            if p.unreadable > 0 { Text(Words.statistics.unreadableFilesPunreadableMayLowerTotals(pUnreadable: "\(p.unreadable)")) }
            if p.unreadClips > 0 { Text(Words.statistics.clipboardChangesWithoutReadableContentPunreadclips(pUnreadclips: "\(p.unreadClips)")) }
            if p.brief > 0 { Text(Words.statistics.briefInterruptionsTotalUsagetimepbriefAndAre(usagetimePBrief: "\(usageTime(p.brief))")) }
            if !p.gaps.isEmpty {
                Divider()
                Text(p.omittedGaps > 0 ? Words.statistics.incompleteRecordsLastPgapscountPeriods(pGapsCount: "\(p.gaps.count)") : Words.statistics.incompleteRecords).fontWeight(.medium)
                ScrollView {
                    LazyVStack(spacing:5) {
                        ForEach(Array(p.gaps.enumerated()),id:\.offset) { _,gap in
                            HStack(spacing:4) {
                                Text(gapLabel(gap)).monospacedDigit()
                                Spacer(minLength:2)
                                Text(gap.title).foregroundStyle(.secondary)
                            }
                        }
                    }
                }.frame(height:min(126,CGFloat(p.gaps.count)*30))
            }
        }.frame(width:340,alignment:.leading).padding(14).font(.callout).fixedSize(horizontal:false,vertical:true)
    }

    private func grid(_ g:inout GraphicsContext,width:CGFloat,top:Int) {
        for i in 0...2 {
            let y = 6+(tall-6)*CGFloat(i)/2
            g.fill(Path(CGRect(x:0,y:y,width:width-axis,height:1)),with:.color(.secondary.opacity(i == 2 ? 0.34 : 0.14)))
            if i < 2 {
                let value = top / (i+1)
                let label = day ? (value % 60 == 0 ? Words.statistics.valueMin(value: "\(value/60)") : Words.statistics.min) : Words.statistics.valueHr(value: "\(value/3600)")
                g.draw(Text(label).font(.system(size:10)).foregroundStyle(.secondary),at:CGPoint(x:width,y:y),anchor:.trailing)
            }
        }
    }

    private func draw(_ g:inout GraphicsContext,_ c:Column,at index:Int,unit:CGFloat,top:Int) {
        let w = min(30,max(2,unit*0.72)), left = CGFloat(index)*unit, x = left+(unit-w)/2
        if day && !c.label.isEmpty {
            let label = Text(c.label).font(.system(size:10)).monospacedDigit().foregroundStyle(.secondary)
            g.draw(label,at:CGPoint(x:left+1,y:tall+10),anchor:.leading)
        } else if !day {
            drawDateTick(&g,label:c.label,index:index,count:store.length,unit:unit,y:tall+10,selected:pointer)
        }
        guard !c.future else { return }
        if drag?.contains(index) ?? ((pointer ?? pinned) == index) {
            g.fill(Path(roundedRect:CGRect(x:left,y:1,width:unit,height:tall),cornerRadius:3),with:.color(.accentColor.opacity(0.12)))
        }
        guard !c.unavailable else { return }
        func bar(_ seconds:Int, _ color:Color) {
            guard seconds > 0 else { return }
            let h = min(tall-6,max(1.5,CGFloat(seconds)*(tall-6)/CGFloat(top)))
            let rect = CGRect(x:x,y:tall-h,width:w,height:h)
            let r = min(3,h/2)
            let path = Path(roundedRect:rect,cornerRadii:.init(topLeading:r,bottomLeading:0,bottomTrailing:0,topTrailing:r))
            g.fill(path,with:.color(color))
        }
        bar(c.total ?? 0,focus == nil ? tint.opacity(0.79) : Color.secondary.opacity(0.25))
        if let value = c.highlight { bar(value,tint) }
        if c.failed || (period != nil && (c.total == nil || focus != nil && c.highlight == nil)) {
            g.fill(Path(ellipseIn:CGRect(x:left+unit/2-1.5,y:tall-4,width:3,height:3)),with:.color(.secondary))
        }
    }

    private func select(_ all:[Column],unit:CGFloat) -> some Gesture {
        DragGesture(minimumDistance:0).onChanged { event in
            let from = Int(event.startLocation.x/unit)
            guard day, all.indices.contains(from), !all[from].future else { return }
            let to = min(all.lastIndex(where:{ !$0.future }) ?? from,max(0,Int(event.location.x/unit)))
            drag = min(from,to)...max(from,to)
        }.onEnded { event in
            defer { drag = nil; pointer = nil }
            let index = Int(event.startLocation.x/unit)
            guard all.indices.contains(index), !all[index].future else { return }
            if !day {
                if all[index].hasUsage, abs(event.translation.width) < 5 { store.inspectDay(all[index].index) }
            } else if abs(event.translation.width) < 5 || drag?.count == 1 {
                // 单击只看这一柱。只有跨柱拖动才重算下方统计。
                guard all[index].hasUsage else { return }
                pinned = pinned == index ? nil : index
            } else if let drag, all.indices.contains(drag.upperBound) {
                pinned = nil
                let r = store.minutesSpan(store.day)
                let lo = max(all[drag.lowerBound].index*step,r.lowerBound)
                let hi = min((all[drag.upperBound].index+1)*step,r.upperBound)
                if lo<hi { store.setTime(store.day,seconds:r == lo..<hi ? 0..<86400 : lo..<hi) }
            }
        }
    }

    private func tip(_ c:Column) -> some View {
        VStack(alignment:.leading,spacing:3) {
            if day { Text(c.title).monospacedDigit().fontWeight(.semibold) }
            if c.unavailable {
                Text(Words.statistics.noRecords).foregroundStyle(.secondary)
            } else {
                let pending = c.failed || source.issue != nil ? Words.statistics.unavailable : Words.statistics.loading
                if let focus {
                    HStack {
                        Text(verbatim:focus.label).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength:2)
                        Text(c.highlight.map(usageTime) ?? pending).fixedSize()
                    }.foregroundStyle(tint)
                }
                HStack {
                    Text(Words.statistics.usage2); Spacer()
                    Text(c.total.map(usageTime) ?? pending)
                }
            }
        }.font(.caption).padding(7).frame(width:184,alignment:.leading)
            .background(.regularMaterial,in:RoundedRectangle(cornerRadius:6))
            .overlay(RoundedRectangle(cornerRadius:6).strokeBorder(.separator))
    }
}
