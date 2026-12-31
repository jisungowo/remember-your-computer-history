import SwiftUI

struct ClipsBlock: View {
    @ObservedObject var store: DesktopStore
    var body: some View { RecordList(store:store, source:store.source, clips:true) }
}

struct RawBlock: View {
    @ObservedObject var store: DesktopStore
    var body: some View { RecordList(store:store, source:store.source, clips:false) }
}

func rowTint(_ selected:Bool, _ over:Bool) -> Color {
    selected ? Color.accentColor.opacity(0.10) : .primary.opacity(over ? 0.045 : 0)
}

struct ClipCopy: View {
    let store: DesktopStore, clip: Hit, active: Bool
    var body: some View {
        if clip.reusable {
            Button { store.copyClip(clip) } label: {
                Image(systemName:"doc.on.doc").font(.system(size:12))
                    .foregroundStyle(active ? Color.accentColor : Color.secondary.opacity(0.8))
                    .frame(width:24, height:24).contentShape(Rectangle())
            }.buttonStyle(.plain).help(clip.copyLabel + "  ⌘C").accessibilityLabel(clip.copyLabel)
        } else {
            Image(systemName:clip.hidden ? "lock" : "doc").foregroundStyle(.tertiary).frame(width:24,height:24)
        }
    }
}

// 固定在时间轴下。原生 macOS Menu 选一项就关闭，复选框弹层可以连续勾选。
struct RecordFilters:View {
    @ObservedObject var store:DesktopStore
    @ObservedObject var source:RecordSource
    @State private var showKinds = false
    @State private var showApps = false
    private func appTitle(_ id:String) -> String {
        id == "unknown" ? Words.history.unknownApp : App.name(id)
    }
    private func reset() {
        store.records.resetRaw()
        store.scrollTo("top")
    }
    private func binding(_ field:WritableKeyPath<RecordsState,Set<String>>,_ value:String) -> Binding<Bool> {
        Binding(get:{ store.records[keyPath:field].contains(value) },set:{ enabled in
            if enabled { store.records[keyPath:field].insert(value) }
            else { store.records[keyPath:field].remove(value) }
            reset()
        })
    }
    private func choices(_ field:WritableKeyPath<RecordsState,Set<String>>,
                         _ values:[(String,String)],_ visible:Binding<Bool>,
                         _ name:String,_ countTitle:String) -> some View {
        let selected = store.records[keyPath:field]
        let single = selected.count == 1 ? values.first(where:{ selected.contains($0.0) })?.1 : nil
        let title = single ?? (selected.isEmpty ? name : countTitle)
        return Button { visible.wrappedValue.toggle() } label: {
            HStack(spacing:5) {
                Text(title).lineLimit(1).truncationMode(.middle)
                Image(systemName:"chevron.down").font(.system(size:9,weight:.medium))
            }.foregroundStyle(selected.isEmpty ? Color.primary : .accentColor)
                .frame(height:20).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(values.isEmpty)
            .accessibilityLabel(name).accessibilityValue(selected.isEmpty ? "" : title)
            .popover(isPresented:visible,arrowEdge:.bottom) {
                ScrollView {
                    VStack(alignment:.leading,spacing:0) {
                        ForEach(values,id:\.0) { item in
                            Toggle(item.1,isOn:binding(field,item.0)).toggleStyle(.checkbox)
                                .lineLimit(1).truncationMode(.middle)
                                .frame(maxWidth:.infinity,minHeight:25,alignment:.leading)
                        }
                    }.padding(.horizontal,12).padding(.vertical,7)
                }.frame(width:198,height:min(340,CGFloat(values.count)*25+14))
                    .font(.body).controlSize(.regular)
            }
    }
    var body:some View {
        let key = RecordScope(store,false)
        var apps:[(String,String)] = []
        for id in source.availableApps(key) where !id.isEmpty { apps.append((id,appTitle(id))) }
        apps.sort { lhs,rhs in
            if lhs.1 == rhs.1 { return lhs.0 < rhs.0 }
            return lhs.1.localizedStandardCompare(rhs.1) == .orderedAscending
        }
        let list = source.activity[key]?.activities ?? []
        let allOpen = !list.isEmpty && list.allSatisfy { store.records.openGroups.contains($0.id) }
        return HStack(spacing:15) {
            choices(\.kinds,Hit.actions,$showKinds,Words.history.actions,Words.history.keykindscountActions(keyKindsCount: "\(key.kinds.count)"))
            choices(\.apps,apps,$showApps,Words.exclusions.apps,Words.history.keyappscountApps(keyAppsCount: "\(key.apps.count)"))
            if key.filtered {
                Button(Words.history.clear) {
                    store.records.kinds.removeAll(); store.records.apps.removeAll()
                    reset()
                }.buttonStyle(.link).fixedSize()
            }
            Spacer(minLength:0)
            if !list.isEmpty {
                Button(allOpen ? Words.history.collapseAll : Words.history.expandAll) {
                    store.records.openGroups = allOpen ? [] : Set(list.map(\.id))
                    store.records.deselect()
                }.buttonStyle(.link).fixedSize()
            }
        }.font(Look.meta).controlSize(.small)
    }
}

private struct RecordRequest:Equatable {
    let scope:RecordScope, index:Int, trial:Int, automatic:Bool, unavailable:Bool, combine:Bool
}

private struct RecordList: View {
    @ObservedObject var store:DesktopStore
    @ObservedObject var source:RecordSource
    let clips:Bool
    @State private var trial = 0
    @State private var options = false
    @State private var arrived: RecordRequest?
    private struct Load:Equatable { let request:RecordRequest, version:Int }
    private var scope:RecordScope { RecordScope(store,clips) }
    private var index:Int { store.records.pageIndex }
    private var request:RecordRequest {
        RecordRequest(scope:scope,index:index,trial:trial,automatic:store.records.includeTemporary,
            unavailable:store.records.includeUnavailable,combine:store.records.combine)
    }
    var body:some View {
        let key = scope, periods = source.activity[key]
        let page = source.batch(key,index)
        VStack(alignment:.leading,spacing:9) {
            if clips, source.batch(key,0) != nil {
                clipList(key)
            } else if let periods, !clips && key.target == nil {
                rawList(key,periods)
            } else if let page, !clips {
                HStack {
                    Spacer()
                    Button(Words.history.groupByApp) { reset() }.buttonStyle(.link)
                }.font(.callout).padding(.horizontal,Look.inset)
                rowList(source.groups(key,store.records))
                if page.omitted > 0 || index > 0 { pager(page.omitted > 0) }
            } else if source.loading != nil || source.message.isEmpty {
                HStack(spacing:7) {
                    ProgressView().controlSize(.small)
                    Text(clips ? Words.history.loadingClipboard : Words.history.loadingActivity).foregroundStyle(.secondary)
                }.frame(maxWidth:.infinity).padding(.vertical,48)
            }
            if !source.message.isEmpty && source.loading == nil {
                HStack {
                    Text(source.message).foregroundStyle(.secondary)
                    Button(Words.provider.retry) { trial += 1 }.buttonStyle(.link)
                }.font(.callout)
            }
        }
        .task(id:Load(request:request,version:store.versions.records)) {
            let req = request
            await source.load(req.scope,version:store.versions.records,state:store.records,store:store)
            // The same once more moves nothing.
            guard !Task.isCancelled, request == req, arrived != req else { return }
            arrived = req
            store.revealRecordIfReady()
            if let id = store.recordSelection, store.scrollID == id, clips || key.target != nil {
                store.scrollTo(id)
            }
        }
    }
    private func reset() {
        store.target = nil; store.term = ""; store.records.resetRaw()
        store.scrollTo("top")
    }
    private func turn(_ diff:Int) {
        store.records.pendingQuarter = nil
        store.records.pageIndex = max(0,index + diff)
        store.records.selection = "page"; store.records.expanded = false
        store.scrollTo("top")
    }
    private func pager(_ next:Bool,pages:Int? = nil) -> some View {
        HStack(spacing:14) {
            Button(Words.history.previous) { turn(-1) }.disabled(index == 0)
            Spacer()
            Text(pages.map { "\(index+1) / \($0)" } ?? Words.history.pageIndex(index: "\(index+1)")).monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            Button(Words.history.next) { turn(1) }.disabled(!next)
        }.controlSize(.small).font(.callout).padding(.horizontal,3)
    }
    @ViewBuilder private func clipList(_ key:RecordScope) -> some View {
        let all = source.clipGroups(key,store.records)
        let end = (index+1) * RecordsState.clipPage
        let rows = Array(all.dropFirst(index * RecordsState.clipPage).prefix(RecordsState.clipPage))
        HStack(spacing:8) {
            let first = index * RecordsState.clipPage + 1
            let range = all.count > RecordsState.clipPage ? "\(first.formatted())–\(min(end, all.count).formatted()) / " : ""
            if !all.isEmpty { Text(range + Words.history.countItems(count: all.count)).monospacedDigit().foregroundStyle(.secondary) }
            if let target = key.target, let match = all.first(where:{ $0.id == target })?.hit,
               (match.automatic && !store.records.includeTemporary) || (!match.reusable && !store.records.includeUnavailable) {
                Button(Words.history.hideThisMatch) { reset() }.buttonStyle(.link)
            }
            Spacer()
            Button { options.toggle() } label: {
                Label(Words.history.viewOptions,systemImage:"slider.horizontal.3")
            }.buttonStyle(.borderless).popover(isPresented:$options,arrowEdge:.bottom) { clipOptions }
        }.font(.callout).padding(.horizontal,Look.inset)
        if source.batch(key,0)?.issues == true { warning }
        if all.isEmpty {
            VStack(spacing:9) {
                let filtered = source.batch(key,0)?.hits.isEmpty == false
                Text(filtered ? Words.history.noItemsMatchTheViewOptions : Words.history.noClipboardItemsInThisPeriod).foregroundStyle(.secondary)
            }.frame(maxWidth:.infinity).padding(.vertical,42)
        } else {
            rowList(rows)
            if end < all.count || index > 0 { pager(end < all.count,pages:(all.count + RecordsState.clipPage - 1) / RecordsState.clipPage) }
        }
    }
    private var clipOptions:some View {
        VStack(alignment:.leading,spacing:Look.section) {
            Toggle(Words.history.groupDuplicatesFromTheSameDay,isOn:setting(\.combine,"clips.separate",inverse:true))
            Toggle(Words.history.showTemporaryAndRestoredItems,isOn:setting(\.includeTemporary,"clips.automatic"))
                .help(Words.history.dictationAndTextExpandersCanBriefly)
            Toggle(Words.history.showItemsWithoutSavedText,isOn:setting(\.includeUnavailable,"clips.unavailable"))
                .help(Words.history.includesClearedHiddenAndUnsavedItems)
        }.frame(width:278,alignment:.leading).padding(Look.section)
    }
    private func setting(_ key:WritableKeyPath<RecordsState,Bool>,_ name:String,inverse:Bool = false)->Binding<Bool> {
        Binding(get:{store.records[keyPath:key]},set:{ value in
            store.records[keyPath:key] = value
            store.defaults.set(inverse ? !value : value,forKey:name)
            store.records.deselect(); store.records.pageIndex = 0; store.scrollTo("top")
        })
    }
    private var warning:some View {
        Text(Words.history.someRecordsCouldnTBeLoaded).font(.caption).foregroundStyle(.secondary).padding(.horizontal,Look.inset)
    }
    @ViewBuilder private func rowList(_ rows:[RecordGroup]) -> some View {
        let days = Dictionary(grouping:rows) { $0.hit.day }
        ForEach(days.keys.sorted(by:>),id:\.self) { day in
            let list = days[day] ?? []
            FlatSection(title:store.days.count > 1 ? HistoryDay.full(day) : "") {
                RecordRows(store:store,source:source,rows:list,clips:clips)
            }
        }
    }
    @ViewBuilder private func rawList(_ key:RecordScope,_ overview:ActivityIndex) -> some View {
        let list = overview.activities
        if overview.issues { warning }
        if list.isEmpty && overview.earlier == nil {
            Empty(title:!key.filtered ? Words.history.noRecordsInThisPeriod :
                  Words.history.noMatchingRecords,text:"")
        } else {
            let byDay = Dictionary(grouping:list,by:\.day)
            LazyVStack(alignment:.leading,spacing:0) {
                ForEach(byDay.keys.sorted(by:>),id:\.self) { day in
                    if store.days.count > 1 {
                        Text(HistoryDay.full(day)).font(.callout.weight(.semibold)).foregroundStyle(.secondary).padding(.horizontal,Look.inset).padding(.vertical,7)
                    }
                    let today = byDay[day] ?? []
                    ForEach(Array(today.enumerated()),id:\.element.id) { i, group in
                        VStack(alignment:.leading,spacing:0) {
                            if i == 0 || today[i-1].interval != group.interval {
                                HStack {
                                    Text(group.time).font(Look.meta.weight(.medium))
                                    Spacer()
                                    if group.id == list.first?.id {
                                        let n = overview.total.formatted()
                                        Text(overview.earlier == nil ? Words.history.nTotal(n: "\(n)") : Words.history.nLoaded(n: "\(n)")).font(Look.meta)
                                    }
                                }.monospacedDigit().foregroundStyle(.secondary)
                                    .padding(.horizontal,Look.inset).padding(.top,i == 0 ? 2 : 11).padding(.bottom,3)
                            } else {
                                Line(left:Look.inset + 17)
                            }
                            ActivityRow(store:store,source:source,group:group,scope:key)
                        }.destination(group.id,store)
                    }
                }
            }
            if overview.earlier != nil && source.loading == key {
                ProgressView().controlSize(.small).frame(maxWidth:.infinity)
            }
        }
    }
}

private func windowTitle(_ source:String, app:String) -> String {
    let names = app == "Chrome" ? [app,"Google Chrome"] : [app]
    var title = source.trimmingCharacters(in:.whitespacesAndNewlines)
    for name in names {
        for suffix in [" — " + name," - " + name," – " + name] where title.hasSuffix(suffix) {
            title.removeLast(suffix.count)
        }
    }
    return names.contains(title.replacingOccurrences(of:" · ",with:" ")) ? "" : title
}

private struct ActivityRow:View {
    @ObservedObject var store:DesktopStore
    @ObservedObject var source:RecordSource
    let group:ActivityGroup, scope:RecordScope
    @State private var error = ""
    @State private var attempt = 0
    private var open:Bool { store.records.openGroups.contains(group.id) }
    var body:some View {
        let app = group.app == "unknown" ? Words.history.unknownApp : App.name(group.app)
        let title = windowTitle(group.title,app:app)
        VStack(alignment:.leading,spacing:0) {
            Hover { over in
                Button {
                    if open { store.records.openGroups.remove(group.id) }
                    else { store.records.openGroups.insert(group.id) }
                    store.selectRecord(group.id)
                } label:{
                    HStack(spacing:8) {
                        Image(systemName:open ? "chevron.down" : "chevron.right").font(.system(size:9,weight:.semibold)).foregroundStyle(.secondary)
                            .frame(width:9)
                        Icon(app:group.app,size:18)
                        Text(app).fontWeight(.medium).lineLimit(1).layoutPriority(1)
                        if !title.isEmpty {
                            Text(title).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(group.title)
                        }
                        Spacer(minLength:3)
                        Text(Words.retention.countRecords(count: group.count)).font(.callout).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                    }.padding(.horizontal,Look.inset).padding(.vertical,7).contentShape(Rectangle())
                        .background(rowTint(store.recordSelection == group.id,over),in:RoundedRectangle(cornerRadius:7))
                }.buttonStyle(.plain)
                    .accessibilityValue(open ? Words.history.expanded : Words.history.collapsed)
                    .accessibilityAddTraits(store.recordSelection == group.id ? .isSelected : [])
            }
            if open {
                children
            }
        }
    }
    @ViewBuilder private var children:some View {
        let key = group.scope(scope)
        let rows = source.children(group,scope,store.records)
        let count = store.records.counts[group.id] ?? RecordsState.rawStep
        Box {
            RecordRows(store:store,source:source,rows:rows.groups,clips:false)
            if !error.isEmpty {
                HStack {
                    Text(error).foregroundStyle(.secondary)
                    Button(Words.provider.retry) { attempt += 1 }.buttonStyle(.link)
                }.font(.callout).padding(9)
            } else if source.batch(key,0) == nil {
                HStack { ProgressView().controlSize(.small); Text(Words.history.loading).foregroundStyle(.secondary) }.font(.callout).padding(9)
            } else if rows.more {
                Button(Words.history.showMore) { store.records.counts[group.id] = count + RecordsState.rawStep }
                    .buttonStyle(.link).font(.callout).padding(9).frame(maxWidth:.infinity)
            }
        }.padding(.vertical,4)
        .task(id:"\(source.edition)/\(key.kinds.sorted())/\(group.id)/\(count)/\(attempt)") {
            self.error = ""
            do { try await source.loadChildren(group,scope:scope,count:count) }
            catch { if !Task.isCancelled, !(error is CancellationError) { self.error = error.localizedDescription } }
        }
    }
}

private struct RecordRows:View {
    @ObservedObject var store:DesktopStore
    @ObservedObject var source:RecordSource
    let rows:[RecordGroup], clips:Bool
    var body:some View {
        ForEach(Array(rows.enumerated()),id:\.element.id) { i, group in
            if i > 0 { Line(left:group.heading != nil ? 0 : Look.inset + (clips ? 25 : 0)) }
            if let title = group.heading {
                HStack(spacing:7) {
                    Icon(app:group.hit.app,size:15)
                    Text(App.name(group.hit.app)).fontWeight(.medium).lineLimit(1)
                    let name = windowTitle(title,app:App.name(group.hit.app))
                    if !name.isEmpty {
                        Text(name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(name)
                    }
                    Spacer(minLength:0)
                }.font(.callout).padding(.horizontal,Look.inset).frame(height:29).background(Color.primary.opacity(0.025))
            }
            let preview = group.rows.lazy.compactMap { source.previews[$0.groupKey] }.first ?? ""
            RecordRow(store:store,group:group,preview:preview,clips:clips).destination(group.id,store)
        }
    }
}

private struct RecordRow: View {
    @ObservedObject var store: DesktopStore
    let group: RecordGroup, preview: String, clips: Bool
    private var hit: Hit { group.hit }
    private var selected: Bool { store.recordSelection == group.id }
    private var open: Bool { group.isRun ? store.records.unfolded.contains(group.id) : store.recordOpen(hit.id) }
    private var term: String { store.target == hit.id ? store.term : "" }
    private func inspect(_ event:Hit) {
        let q = event.sec / 900
        if store.recordSelection != hit.id { store.selectRecord(hit.id) }
        store.inspect(.raw, day:event.day, range:q..<q+1, target:event.id)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            Hover { over in
                HStack(spacing:4) {
                    Button {
                        if group.isRun { store.toggleRun(group) }
                        else { store.selectRecord(hit.id,toggle:true) }
                    } label: {
                        Group {
                            if clips { clipHeader } else { rawHeader }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                        .accessibilityValue(open ? Words.history.expanded : Words.history.collapsed)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    if clips { ClipCopy(store:store,clip:hit,active:over || selected) }
                }.padding(.leading,Look.inset).padding(.trailing,clips ? Look.inset-3 : Look.inset)
                    .padding(.vertical,clips ? Look.compact : 5).background(rowTint(selected,over))
            }.contextMenu {
                if hit.reusable { Button(hit.copyLabel) { store.copyClip(hit) } }
                if clips && !hit.hidden { Button(Words.history.showActivityAtThisTime) { inspect(hit) } }
                if group.isRun { Button(open ? Words.history.collapseRecords : Words.history.expandRecords) { store.toggleRun(group) } }
                else { Button(Words.history.copyReference) { store.copy(hit.ref,Words.history.referenceCopied) } }
            }
            if open && !group.isRun {
                RecordInspector(store:store,hit:hit,term:term,clips:clips).id("detail-" + hit.id)
                if clips && !hit.hidden {
                    HStack(spacing:10) {
                        if group.rows.count > 1 {
                            Menu(Words.history.allGrouprowscountEntries(groupRowsCount: "\(group.rows.count)")) {
                                ForEach(group.rows) { event in
                                    Button(HistoryDay.clocks(event.sec) + "　" + App.name(event.app)) { inspect(event) }
                                }
                            }.controlSize(.small).fixedSize().help(Words.history.showActivityForEachClipboardEntry)
                        }
                        Spacer()
                        Button(Words.history.showActivityAtThisTime) { inspect(hit) }.buttonStyle(.link)
                    }.font(.callout).padding(.horizontal, Look.inset).padding(.bottom,9)
                }
            }
        }
    }

    private var clipHeader: some View {
        HStack(alignment:.top,spacing:8) {
            if hit.hidden {
                Image(systemName:"lock").foregroundStyle(.secondary).frame(width:17,height:17)
            } else {
                let app = App.name(hit.app)
                Icon(app:hit.app,size:17).padding(.top,1).help(hit.app.isEmpty ? Words.history.unknownApp2 :
                    Words.history.appWasActiveADifferentApp(app: "\(app)"))
            }
            VStack(alignment:.leading,spacing:3) {
                if open {
                    HStack(spacing:7) {
                        Text(hit.hidden ? Words.history.hiddenContent : hit.app.isEmpty ? Words.history.unknownApp2 : Words.history.activeApp + App.name(hit.app)).lineLimit(1)
                        if !hit.secondaryLabel.isEmpty { Text(hit.secondaryLabel) }
                        if hit.truncated { Text(Words.history.partial) }
                        if group.rows.count > 1 { Text(Words.history.grouprowscount(groupRowsCount: "\(group.rows.count)")) }
                    }.font(.callout).foregroundStyle(.secondary)
                } else if hit.file && !preview.isEmpty && hit.count <= 1 {
                    let file = preview as NSString
                    HStack(spacing:5) {
                        Image(systemName:"doc").foregroundStyle(.secondary).font(.caption)
                        marked(file.lastPathComponent,term).lineLimit(1).truncationMode(.middle)
                    }
                    marked(file.deletingLastPathComponent,term).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                } else {
                    marked(preview.isEmpty ? hit.placeholder : preview,term)
                        .foregroundStyle(preview.isEmpty ? Color.secondary : .primary)
                        .lineLimit(2).truncationMode(hit.file ? .middle : .tail)
                }
            }.frame(maxWidth:.infinity, alignment:.leading)
            VStack(alignment:.trailing,spacing:3) {
                Text(open ? HistoryDay.clocks(hit.sec) : HistoryDay.clock(hit.sec)).font(.callout).monospacedDigit().help(HistoryDay.clocks(hit.sec))
                if !open {
                    if !hit.secondaryLabel.isEmpty { Text(hit.secondaryLabel) }
                    else if group.rows.count > 1 { Text(Words.history.grouprowscount2(groupRowsCount: "\(group.rows.count)")) }
                    else if hit.truncated { Text(Words.history.partial) }
                    else if !hit.file && hit.reusable && (hit.fields["clipboard"] ?? 0) >= 28 { Text(hit.countText) }
                }
            }.fixedSize().font(.caption).foregroundStyle(.secondary)
        }.frame(minHeight:21)
    }

    private var rawHeader: some View {
        HStack(spacing:8) {
            Text(HistoryDay.clocks(hit.sec)).font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            if group.isRun {
                let name = hit.action == "scroll" ? Words.history.scroll : Words.history.snapshot
                Text(name).font(.callout.weight(.medium)).frame(width:isEnglish ? 90 : 62,alignment:.leading)
                let first = group.rows.last ?? hit
                let span = HistoryDay.clocks(first.sec) + "–" + HistoryDay.clocks(hit.sec)
                let duration = Int(abs(hit.date.timeIntervalSince(first.date)).rounded())
                let fallback = duration > 0 ? Words.history.durationS(duration: "\(duration)") : Words.history.withinOneSecond
                Text(open || preview.isEmpty ? fallback : preview).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).frame(maxWidth:.infinity,alignment:.leading).help(span)
                Text(open ? Words.history.collapse : Words.history.grouprowscountRecords(groupRowsCount: "\(group.rows.count)")).font(.caption).foregroundStyle(.secondary).fixedSize()
            } else {
                Text(hit.label).font(.callout).lineLimit(1).frame(width:isEnglish ? 90 : 62,alignment:.leading)
                let matched = store.records.match.flatMap { $0.id == hit.id && open && !term.isEmpty ? $0 : nil }
                let context = matched.map { result in
                    let field = Hit.names[result.field] ?? Words.history.text
                    return Words.history.matchInField(field: "\(field)")
                } ?? (preview.isEmpty ? hit.rawFallback : preview)
                let passive = preview.isEmpty || hit.previewKey == "screen"
                marked(context,term).font(.callout).lineLimit(1)
                    .truncationMode(hit.file ? .middle : .tail)
                    .foregroundStyle(passive ? Color.secondary : .primary)
                    .frame(maxWidth:.infinity,alignment:.leading)
                if matched == nil && !hit.countText.isEmpty { Text(hit.countText).font(.caption).foregroundStyle(.secondary).fixedSize() }
            }
            Image(systemName:open ? "chevron.down" : "chevron.right").font(.system(size:9,weight:.medium))
                .foregroundStyle(.secondary).frame(width:10)
        }.frame(minHeight:17)
    }
}
