import SwiftUI

struct ClipsBlock: View {
    let store: DesktopStore
    var body: some View { RecordList(store:store, source:store.source, clips:true) }
}

struct RawBlock: View {
    let store: DesktopStore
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
    let store: DesktopStore
    let source: RecordSource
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
    let store: DesktopStore
    let source: RecordSource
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
        let key = scope
        let periods = !clips && key.target == nil ? source.activity[key] : nil
        let page = !clips && key.target != nil ? source.batch(key, index) : nil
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
            if !store.scrollID.isEmpty, let position = store.scrollPosition {
                // The first pass may have run before a cold page was read.
                store.scrollTo(store.scrollID, position:position)
            } else if let id = store.recordSelection, store.scrollID == id,
                      clips || key.target != nil || store.records.landing?.ref == id {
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
        store.records.selection = "page"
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
        let result = source.clipIndex(key, store.records)
        let all = result?.groups ?? []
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
        if result == nil {
            if source.message.isEmpty { ProgressView().controlSize(.small).frame(maxWidth:.infinity) }
        } else if all.isEmpty {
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
                if clips { ClipboardRows(store:store,rows:list) }
                else { RecordRows(store:store,rows:list) }
            }
        }
    }
    @ViewBuilder private func rawList(_ key:RecordScope,_ overview:ActivityIndex) -> some View {
        let list = overview.activities
        if overview.issues { warning }
        if list.isEmpty {
            Empty(title:!key.filtered ? Words.history.noRecordsInThisPeriod :
                  Words.history.noMatchingRecords,text:"")
        } else {
            // A lazy stack cannot address an unmounted child. Mount only
            // its parent between two lazy ranges for an explicit jump.
            let landing = store.records.landingGroup.flatMap { id in list.firstIndex { $0.id == id } }
            let split = landing ?? list.endIndex
            VStack(alignment: .leading, spacing: 0) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(list[..<split]) { group in activity(group, key, overview) }
                }
                if let landing {
                    activity(list[landing], key, overview)
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(list[(landing + 1)...]) { group in activity(group, key, overview) }
                    }
                }
            }
        }
    }

    private func activity(_ group: ActivityGroup, _ key: RecordScope, _ overview: ActivityIndex) -> some View {
        let multipleDays = store.days.count > 1
        return VStack(alignment:.leading,spacing:0) {
            if multipleDays && group.startsDay {
                Text(HistoryDay.full(group.day)).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal,Look.inset).padding(.vertical,7)
            }
            if group.startsPeriod {
                HStack {
                    Text(group.time).font(Look.meta.weight(.medium))
                    Spacer()
                    if group.id == overview.activities.first?.id {
                        let n = overview.total.formatted()
                        Text(Words.history.nTotal(n: "\(n)")).font(Look.meta)
                    }
                }.monospacedDigit().foregroundStyle(.secondary)
                    .padding(.horizontal,Look.inset).padding(.top,group.startsDay ? 2 : 11).padding(.bottom,3)
            } else {
                Line(left:Look.inset + 17)
            }
            ActivityRow(store:store,source:source,group:group,scope:key)
        }.destination(group.id,store)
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
    let store: DesktopStore
    let source: RecordSource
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
            RecordRows(store:store,rows:rows.groups)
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

// A copy and its divider have a single identity, including when the
// copy is opened. Do not build the rest of the page before it is read.
private struct ClipboardRows: View {
    let store: DesktopStore
    let rows: [RecordGroup]
    var body: some View {
        LazyVStack(alignment:.leading, spacing:0) {
            ForEach(rows) { group in
                VStack(alignment:.leading, spacing:0) {
                    if group.id != rows.first?.id { Line(left:Look.inset + 25) }
                    RecordRow(store:store,group:group,preview:group.hit.listPreview ?? "",clips:true)
                        .equatable().destination(group.id,store)
                }
            }
        }
    }
}

private struct RecordRows:View {
    let store: DesktopStore
    let rows:[RecordGroup]
    var body:some View {
        ForEach(Array(rows.enumerated()),id:\.element.id) { i, group in
            if i > 0 { Line(left:group.heading != nil ? 0 : Look.inset) }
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
            let preview = group.rows.lazy.compactMap(\.listPreview).first ?? ""
            RecordRow(store:store,group:group,preview:preview,clips:false).equatable().destination(group.id,store)
        }
    }
}

/// 和 SummaryRow 一样，只在自己用到的几项变了时重画。
private struct RecordRow: View, Equatable {
    let store: DesktopStore
    let group: RecordGroup, preview: String, clips: Bool
    private let selected: Bool, open: Bool, term: String, matched: Hit?, english: Bool
    private let position: RecordPosition?
    private var hit: Hit { group.hit }
    init(store: DesktopStore, group: RecordGroup, preview: String, clips: Bool) {
        (self.store, self.group, self.preview, self.clips) = (store, group, preview, clips)
        let hit = group.hit
        position = store.records.opened[hit.id]
        selected = store.recordSelection == group.id
        let open = group.isRun ? store.records.unfolded.contains(group.id) : store.recordOpen(hit.id), term = store.target == hit.id ? store.term : ""
        (self.open, self.term) = (open, term)
        matched = store.records.match.flatMap { $0.id == hit.id && open && !term.isEmpty ? $0 : nil }
        english = isEnglish
    }
    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.group.id == b.group.id && a.group.hit.id == b.group.hit.id && a.group.rows.count == b.group.rows.count && a.group.rows.last?.id == b.group.rows.last?.id &&
            a.position === b.position && a.preview == b.preview && a.clips == b.clips && a.selected == b.selected && a.open == b.open && a.term == b.term &&
            a.matched?.id == b.matched?.id && a.matched?.field == b.matched?.field && a.group.hit.possibleRestore == b.group.hit.possibleRestore && a.english == b.english
    }
    private func inspect(_ event:Hit) {
        if store.recordSelection != hit.id { store.selectRecord(hit.id) }
        store.inspect(.raw, at:event)
    }

    var body: some View {
        Group { if clips { clip } else { raw } }.contextMenu {
            if hit.reusable { Button(hit.copyLabel) { store.copyClip(hit) } }
            if clips && !hit.hidden { Button(Words.history.showActivityAtThisTime) { inspect(hit) } }
            if group.isRun { Button(open ? Words.history.collapseRecords : Words.history.expandRecords) { store.toggleRun(group) } }
            else { Button(Words.history.copyReference) { store.copy(hit.ref,Words.history.referenceCopied) } }
        }
    }

    private var raw: some View {
        VStack(alignment:.leading,spacing:0) {
            Hover { over in
                Button {
                    if group.isRun { store.toggleRun(group) }
                    else { store.selectRecord(hit.id,toggle:true) }
                } label: { rawHeader.contentShape(Rectangle()) }.buttonStyle(.plain)
                    .accessibilityValue(open ? Words.history.expanded : Words.history.collapsed)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .padding(.horizontal,Look.inset).padding(.vertical,5).background(rowTint(selected,over))
            }
            if let position, !group.isRun {
                RecordInspector(store:store,hit:hit,term:term,position:position).id("detail-" + hit.id)
            }
        }
    }

    /// 点开时文字留在原处，往下长开。打开后点文字是选字，点箭头才收起。
    private var clip: some View {
        let toggle = { store.toggleCopy(hit.id) }
        return Hover { over in
            HStack(alignment:.top,spacing:4) {
                if open { clipLine } else {
                    Button(action:toggle) { clipLine.contentShape(Rectangle()) }.buttonStyle(.plain)
                        .accessibilityValue(Words.history.collapsed).accessibilityAddTraits(selected ? .isSelected : [])
                }
                ClipCopy(store:store,clip:hit,active:over || selected)
                Button(action:toggle) {
                    Image(systemName:open ? "chevron.down" : "chevron.right").font(.system(size:9,weight:.medium))
                        .foregroundStyle(.secondary).frame(width:18,height:24).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel(open ? Words.history.collapse : L("展开","Expand"))
            }.padding(.leading,Look.inset).padding(.trailing,Look.inset-6)
                .padding(.vertical,Look.compact).background(rowTint(selected,over || open))
        }
    }

    private var clipLine: some View {
        HStack(alignment:.top,spacing:8) {
            if hit.hidden {
                Image(systemName:"lock").foregroundStyle(.secondary).frame(width:17,height:17)
            } else {
                let app = App.name(hit.app)
                Icon(app:hit.app,size:17).padding(.top,1).help(hit.app.isEmpty ? Words.history.unknownApp2 :
                    Words.history.appWasActiveADifferentApp(app: "\(app)"))
            }
            Group {
                if let position { ClipText(store:store,group:group,preview:preview,term:term,match:matched,inspect:inspect,position:position) }
                else { ClipPreview(hit:hit,text:preview,term:term) }
            }.frame(maxWidth:.infinity, alignment:.leading)
            VStack(alignment:.trailing,spacing:3) {
                Text(HistoryDay.clock(hit.sec)).font(.callout).monospacedDigit().help(HistoryDay.clocks(hit.sec))
                if !hit.secondaryLabel.isEmpty { Text(hit.secondaryLabel) }
                else if group.rows.count > 1 { Text(Words.history.grouprowscount2(groupRowsCount: "\(group.rows.count)")) }
                else if hit.truncated { Text(Words.history.partial) }
                else if !hit.file && hit.reusable && (hit.fields["clipboard"] ?? 0) >= 28 { Text(hit.countText) }
            }.fixedSize().font(.caption).foregroundStyle(.secondary)
        }.frame(minHeight:21)
    }

    private var rawHeader: some View {
        HStack(spacing:8) {
            Text(HistoryDay.clocks(hit.sec)).font(.caption).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            if group.isRun {
                let name = hit.action == "scroll" ? Words.history.scroll : hit.action == "shortcut" ? hit.label : Words.history.snapshot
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
                let context = matched.map { result in
                    let field = Hit.names[result.field] ?? Words.history.text
                    return Words.history.matchInField(field: "\(field)")
                } ?? (preview.isEmpty ? hit.rawFallback : hit.isClipboard ? preview.split(whereSeparator:\.isWhitespace).joined(separator:" ") : preview)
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

/// The beginning of what was copied, or all of a path.
private struct ClipPreview: View {
    let hit: Hit, text: String, term: String
    var whole = false
    var body: some View {
        if hit.file && !text.isEmpty && hit.count <= 1 {
            let file = text as NSString
            VStack(alignment:.leading,spacing:3) {
                HStack(alignment:.firstTextBaseline,spacing:5) {
                    Image(systemName:"doc").foregroundStyle(.secondary).font(.caption)
                    marked(file.lastPathComponent,term).lineLimit(whole ? nil : 1).truncationMode(.middle)
                }
                marked(file.deletingLastPathComponent,term).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(whole ? nil : 1).truncationMode(.middle)
            }
        } else {
            marked(text.isEmpty ? hit.placeholder : text,term)
                .foregroundStyle(text.isEmpty ? Color.secondary : .primary)
                .lineLimit(whole ? nil : 2).truncationMode(hit.file ? .middle : .tail)
        }
    }
}

/// An open copy: its text where the beginning was, and one line below.
private struct ClipText: View {
    let store: DesktopStore
    let group: RecordGroup, preview: String, term: String, match: Hit?
    let inspect: (Hit) -> Void
    @State private var data: RecordDetail?
    /// From `start` on, in Unicode scalars as `show` counts them.
    @State private var value = ""
    @State private var start = 0
    @State private var busy = false
    @State private var error = ""
    @Bindable var position: RecordPosition
    @State private var trial = 0
    private struct Load: Equatable { let range: Range<Int>, trial: Int }
    private static let step = 1200
    private var window: Range<Int> {
        if let saved = position.clipWindow { return saved }
        let at = match.flatMap { $0.field == "clipboard" ? $0.offset : nil } ?? 0
        let first = at < Self.step - 64 ? 0 : at - 64
        return first..<(first + Self.step)
    }
    private var hit: Hit { group.hit }
    private var total: Int { (data?.hit ?? hit).fields["clipboard"] ?? 0 }
    private var end: Int { start + value.unicodeScalars.count }
    private var text: String { value.isEmpty ? preview : start == 0 ? String(value.drop(while:\.isNewline)) : value }

    var body: some View {
        VStack(alignment:.leading,spacing:7) {
            ClipPreview(hit:hit,text:text,term:term,whole:true).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
            if hit.reusable && total > Self.step {
                HStack(spacing:16) {
                    if end < total && !value.isEmpty { Button(Words.history.showMore) { position.clipWindow = start..<(end + Self.step) }.disabled(busy) }
                    if start > 0 { Button(Words.details.start) { position.clipWindow = 0..<Self.step }.disabled(busy) }
                    Button(Words.history.collapse) { store.closeRecord(hit.id) }
                }.buttonStyle(.link)
            }
            if !error.isEmpty {
                HStack {
                    Text(error).foregroundStyle(.secondary)
                    Button(Words.provider.retry) { trial += 1 }.buttonStyle(.link)
                }.font(.callout)
            }
            if !hit.hidden {
                HStack(spacing:10) {
                    Text(hit.app.isEmpty ? Words.history.unknownApp2 : Words.history.activeApp + App.name(hit.app)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength:4)
                    Button(Words.history.showActivityAtThisTime) { inspect(hit) }.buttonStyle(.link).fixedSize()
                    Menu {
                        Toggle(Words.details.source,isOn:$position.sourceOpen)
                        Button(Words.details.copyReference) { store.copy(hit.ref,Words.history.referenceCopied) }
                        if group.rows.count > 1 {
                            Menu(Words.history.allGrouprowscountEntries(groupRowsCount: "\(group.rows.count)")) {
                                ForEach(group.rows) { event in
                                    Button(HistoryDay.clocks(event.sec) + "　" + App.name(event.app)) { inspect(event) }
                                }
                            }
                        }
                    } label: { Image(systemName:"ellipsis.circle") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel(L("更多","More"))
                }.font(.callout)
                if position.sourceOpen { RecordSourceInfo(hit:hit,data:data,field:"clipboard").font(.caption) }
            }
        }
        .task(id: Load(range: window, trial: trial)) { await read(window) }
        .onDisappear { position.visible = nil }
    }

    private func read(_ range: Range<Int>) async {
        busy = true; error = ""
        defer { if !Task.isCancelled { busy = false } }
        do {
            if data == nil {
                let detail = try await store.source.detail(hit.id, clipboard: hit.reusable)
                try Task.checkCancellation()
                data = detail
            }
            guard hit.reusable, data?.hit.hidden == false else { return }
            guard let full = data?.values["clipboard"], full.unicodeScalars.count == total else {
                throw DesktopQuery.Failure.invalid
            }
            start = range.lowerBound
            value = Query.excerpt(full, at: start, range.count).text
            if position.clipWindow != range { position.clipWindow = range }
            position.visible = start..<end
        } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
    }
}
