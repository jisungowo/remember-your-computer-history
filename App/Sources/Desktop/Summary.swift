import SwiftUI

extension Note {
    var crosses:Bool { HistoryDay.offset(end.addingTimeInterval(-0.001)) > day }
    var span: String {
        if crosses { return HistoryDay.clock(HistoryDay.seconds(start)) + Words.summaries.nextDay + HistoryDay.clock(HistoryDay.seconds(end)) }
        return HistoryDay.span(start,end)
    }
    var day: Int { HistoryDay.offset(start) }
    var dated: String { HistoryDay.short(day) + "  " + span }
    func part(on midnight:Date) -> String { start < midnight ? Words.summaries.earlyMorning : partName }
    var partName: String {
        switch HistoryDay.seconds(start) / 3600 {
        case 0..<6: return Words.summaries.earlyMorning
        case 6..<12: return Words.summaries.morning
        case 12..<18: return Words.summaries.afternoon
        default: return Words.summaries.evening
        }
    }
}
/// 应用在简介下面独占一行。优先收紧间距，极长的名单也可横向滚动或点开查看。
private struct AppList: View {
    let apps:[String]
    @State private var open = false

    private func strip(_ width:CGFloat) -> some View {
        let step = floor((width + 1) / CGFloat(max(apps.count,1)))
        let size = min(17,max(15,step-1))
        let gap = min(4,max(1,step-size))
        return Button { open = true } label: {
            HStack(spacing:gap) {
                ForEach(Array(apps.enumerated()),id:\.offset) { _,app in Icon(app:app,size:size) }
            }.fixedSize().frame(minHeight:20).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    var body:some View {
        if !apps.isEmpty {
            let names = apps.map(App.name)
            GeometryReader { box in
                if CGFloat(apps.count * 16 - 1) > box.size.width {
                    ScrollView(.horizontal,showsIndicators:false) { strip(box.size.width) }
                } else {
                    strip(box.size.width)
                }
            }.frame(height:20)
                .accessibilityElement(children:.combine)
                .accessibilityAddTraits(.isButton)
                .accessibilityAction { open = true }
                .accessibilityLabel(Words.summaries.viewCountApps(count: apps.count))
                .accessibilityValue(names.joined(separator:Words.catchup.separator))
                .help(Words.summaries.viewApps)
                .popover(isPresented:$open) {
                    ScrollView {
                        VStack(alignment:.leading,spacing:0) {
                            ForEach(Array(apps.enumerated()),id:\.offset) { index,app in
                                HStack(spacing:8) {
                                    Icon(app:app,size:16).accessibilityHidden(true)
                                    Text(names[index]).lineLimit(1).truncationMode(.middle).help(names[index])
                                }.frame(maxWidth:.infinity,minHeight:25,alignment:.leading)
                            }
                        }
                    }.frame(width:218,height:25 * CGFloat(min(10,apps.count))).padding(12)
                }
        }
    }
}

private struct SummaryClock:View {
    let n:Note
    var date = false
    var body:some View {
        let span = n.span
        VStack(alignment:.trailing,spacing:3) {
            if date {
                Text(HistoryDay.short(n.day)).font(Look.meta).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            Text(String(span.prefix(5))).font(Look.startTime)
                .foregroundStyle(Look.timeInk)
            Text(String(span.suffix(5))).font(Look.endTime).foregroundStyle(.secondary)
        }.monospacedDigit().frame(width:date ? 62 : 41,alignment:.trailing).padding(.top,2)
            .accessibilityElement(children:.ignore).accessibilityLabel(date ? HistoryDay.short(n.day) + "  " + span : span)
    }
}

// Recording and writer progress should never rebuild a day of rows.
private struct SummaryControls: View {
    @Bindable var store: DesktopStore
    @ObservedObject var summaries: Summaries

    var body: some View {
        Group {
            HStack(spacing:8) {
                Picker(Words.summaries.groupSummaries,selection:Binding(get:{ store.byTopic },set:{ value in
                    store.byTopic = value
                    store.anchor = nil; store.pointed.id = nil; store.target = nil
                    store.scrollTo("top")
                })) {
                    Text(Words.summaries.byTime).tag(false)
                    Text(Words.summaries.byTopic).tag(true)
                }.pickerStyle(.segmented).labelsHidden().controlSize(.regular).fixedSize()
                Spacer(minLength:0)
                if store.byTopic {
                    Picker(Words.summaries.sortTopics,selection:$store.sortTopicsByCount) {
                        Text(Words.summaries.mostSummaries).tag(true)
                        Text(Words.summaries.mostRecent).tag(false)
                    }.labelsHidden().pickerStyle(.menu).fixedSize()
                }
                if summaries.enabled && !store.byTopic && !store.notes.isEmpty {
                    Button(Words.summaries.earlierSummaries) {store.dialog = .backfill}
                        .font(Look.meta).buttonStyle(.link)
                }
            }.padding(.horizontal,3)
            if !summaries.trouble.isEmpty { WriterStatus(summaries:summaries) }
        }
    }
}

private struct EmptySummaries: View {
    let store: DesktopStore
    @ObservedObject var summaries: Summaries
    var body: some View {
        VStack(spacing:12) {
            Image(systemName:"doc.text").font(.system(size:23)).foregroundStyle(.tertiary)
            // 选择只影响从现在开始的记录。回看过去的空时段时，不提供会被误认成补写的入口。
            let canStart = !summaries.enabled && store.interval.contains(Date())
            Text(canStart ? Words.summaries.automaticSummariesAreOff :
                 Words.summaries.noSummariesForThisPeriod).font(.headline)
            if canStart {
                Button(Words.common.chooseAI) { store.settings(.ai) }
            }
            HStack(spacing:16) {
                if let previous = store.noteIndex.previous(before: store.interval.lowerBound) {
                    Button(Words.summaries.previousSummary) { store.openNote(previous) }.buttonStyle(.link)
                }
                Button(Words.mainUI.viewRecords) {
                    let first = store.days.first ?? store.day
                    let a = store.seconds(first).lowerBound, b = store.seconds(store.day).upperBound
                    store.inspect(.raw,day:store.day,range:nil)
                    store.setSpan(first,a,store.day,b)
                }.buttonStyle(.link)
            }
        }.padding(.vertical,65).frame(maxWidth:.infinity)
    }
}

/// Keep the current day mounted during a short trip into the reader.
/// A direct link into a note must never construct a list behind it.
struct SummaryDay: View {
    let store: DesktopStore
    @State private var mounted: Range<Date>?

    var body: some View {
        let note = store.reader, interval = store.interval
        VStack(alignment: .leading, spacing: 0) {
            if note == nil || mounted == interval {
                SummaryBlock(store: store)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(height: note == nil ? nil : 0, alignment: .top)
                    .opacity(note == nil ? 1 : 0)
                    .accessibilityHidden(note != nil)
                    .allowsHitTesting(note == nil)
                    .disabled(note != nil)
                    .onChange(of: interval, initial: true) { _, range in mounted = range }
                    .onDisappear { mounted = nil }
            }
            if let note { ReaderView(store: store, note: note) }
        }
    }
}

struct SummaryBlock: View {
    let store: DesktopStore

    var body: some View {
        // Resolve the interval once. A topic may include a folded short note.
        let candidates = store.inTime
        let visible = store.byTopic ? candidates : store.fold(candidates)
        VStack(alignment:.leading,spacing:9) {
            SummaryControls(store: store, summaries: store.summaries)
            if store.notes.isEmpty && store.loading {
                ProgressView(Words.summaries.loadingSummaries).frame(maxWidth:.infinity).padding(48)
            } else if !store.failure.isEmpty {
                Empty(title:store.failure,text:Words.summaries.pressRToTryAgain)
            } else if visible.isEmpty {
                EmptySummaries(store: store, summaries: store.summaries)
            } else if store.byTopic {
                TopicBrowser(store:store,notes:visible)
            } else if store.scale == .day {
                timeline(visible)
            } else {
                acrossDays(visible)
            }
        }
    }

    private func timeline(_ entries:[Note]) -> some View {
        VStack(alignment:.leading,spacing:0) {
            rows(entries[...], on:HistoryDay.date(store.day, relativeTo:store.today))
        }
    }

    // A single stack entry per note keeps the same identity when a
    // heading, introduction or group of children opens or closes.
    private func rows(_ entries:ArraySlice<Note>, on midnight:Date) -> some View {
        ForEach(Array(zip(entries.indices, entries)), id:\.1.id) { i, n in
            VStack(alignment:.leading,spacing:0) {
                let details = n.long ? store.noteIndex.children(of: n, in: store.interval) : []
                let first = i == entries.startIndex
                let startsPart = first || n.long || entries[i-1].long || n.part(on:midnight) != entries[i-1].part(on:midnight)
                if !first { Line(left:startsPart ? Look.inset : 62) }
                if startsPart {
                    SummaryHeader(store:store,note:n,midnight:midnight,key:n.id,count:details.count)
                        .padding(.top,first ? 3 : Look.inset)
                }
                SummaryRow(store:store,n:n).equatable()
                if !details.isEmpty && store.openParts.contains(n.id) {
                    SummaryChildren {
                        ForEach(details) { short in
                            if short.id != details.first?.id { Line(left:62) }
                            SummaryRow(store:store,n:short).equatable()
                        }
                    }
                }
            }
        }
    }

    private struct Day: Identifiable {
        let offset: Int
        let midnight: Date
        let entries: ArraySlice<Note>
        var id: String { "day\(offset)" }
    }

    // Notes are already newest first. Compute a calendar boundary once
    // per day. A long note starting earlier belongs to the first day in view.
    private func grouped(_ visible: [Note]) -> [Day] {
        let first = store.days.first ?? store.day
        var next = visible.startIndex, groups = [Day]()
        while next < visible.endIndex {
            let start = next
            let day = max(first, store.offset(visible[start].start))
            let midnight = HistoryDay.date(day, relativeTo:store.today)
            repeat { next += 1 } while next < visible.endIndex && (day == first || visible[next].start >= midnight)
            groups.append(Day(offset:day, midnight:midnight, entries:visible[start..<next]))
        }
        return groups
    }

    private func label(_ day:Day) -> some View {
        Text(HistoryDay.full(day.offset, relativeTo:store.today)).font(Look.body.weight(.semibold))
            .padding(.horizontal,Look.inset).frame(maxWidth:.infinity,minHeight:27,alignment:.leading)
            .background(Color.accentColor.opacity(store.target == day.id ? 0.13 : 0),in:RoundedRectangle(cornerRadius:6))
            .accessibilityAddTraits(.isHeader)
    }

    private func acrossDays(_ visible:[Note]) -> some View {
        let groups = grouped(visible)
        return LazyVStack(alignment:.leading,spacing:0) {
            ForEach(groups) { day in
                Section {
                    rows(day.entries, on:day.midnight)
                } header: {
                    label(day).destination(day.id,store)
                        .padding(.top, day.id == groups.first?.id ? 0 : Look.section)
                        .padding(.bottom,Look.related)
                }
            }
        }
    }
}

struct SummaryHeader:View {
    let store: DesktopStore
    let note:Note
    // 主题下跨天排列时，时间前标日期。同一天内的摘要按时段标注。
    let midnight:Date?
    let key:String
    let count:Int

    private var period:some View {
        HStack(spacing:9) {
            if let midnight {
                Text(note.part(on:midnight)).fontWeight(.semibold)
                if note.long {
                    Text(note.start < midnight ? Words.summaries.previousDay + HistoryDay.clock(HistoryDay.seconds(note.start)) + "–" + HistoryDay.clock(HistoryDay.seconds(note.end)) : note.span)
                        .monospacedDigit()
                }
            } else {
                Text(note.dated).monospacedDigit()
            }
        }.monospacedDigit()
    }

    var body:some View {
        Group {
            if count > 0 {
                let open = store.openParts.contains(key)
                let quantity = Words.summaries.countShortSummaries(count: count)
                let action = (open ? Words.summaries.hide : Words.summaries.show) + quantity
                Button {
                    if open { store.openParts.remove(key) } else { store.openParts.insert(key) }
                } label: {
                    HStack(spacing:Look.related) {
                        Image(systemName:"chevron.right")
                            .font(.system(size:9,weight:.semibold))
                            .rotationEffect(.degrees(open ? 90 : 0))
                            .frame(width:10).accessibilityHidden(true)
                        period
                    }
                    .frame(maxWidth:.infinity,minHeight:24,alignment:.leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(action)
                .accessibilityLabel(Text(note.dated + Words.statistics.separator + action))
                .accessibilityValue(open ? Words.history.expanded : Words.history.collapsed)
            } else {
                period.frame(maxWidth:.infinity,alignment:.leading)
            }
        }.font(Look.meta).foregroundStyle(.secondary).padding(.horizontal,Look.inset)
    }
}

// 浅灰只给汇总下展开的短摘要，按主题和按时间共用。
struct SummaryChildren<Content:View>:View {
    @ViewBuilder let content:Content
    var body:some View {
        Box { content }.padding(.bottom,Look.compact)
    }
}

/// 不观察整个 store，只在自己用到的几项变了时重画。一页有几十到几百行。
struct SummaryRow:View,Equatable {
    let store:DesktopStore
    let n:Note
    let topicKey:String?
    private let expanded:Bool, targeted:Bool, dated:Bool, english:Bool
    @State private var truncated = false
    private var rowID:String { topicKey ?? n.id }
    private var key:String { "intro/" + rowID }
    init(store:DesktopStore,n:Note,topicKey:String? = nil) {
        let id = topicKey ?? n.id
        (self.store,self.n,self.topicKey) = (store,n,topicKey)
        expanded = store.openParts.contains("intro/" + id)
        targeted = store.target == id
        dated = topicKey != nil && store.scale != .day
        english = isEnglish
    }
    nonisolated static func == (a:Self,b:Self) -> Bool {
        a.n == b.n && a.topicKey == b.topicKey && a.expanded == b.expanded && a.targeted == b.targeted &&
            a.dated == b.dated && a.english == b.english
    }
    private var clockWidth:CGFloat { n.long ? 0 : dated ? 73 : 52 }

    private var intro:some View {
        let text = Text(n.detail).font(Look.body).lineSpacing(2.5)
        return text.lineLimit(expanded ? nil : Look.summaryLines)
            .fixedSize(horizontal:false,vertical:true)
            .frame(maxWidth:.infinity,alignment:.leading)
            .background {
                // 同一行宽下比较实际高度，短简介不增加任何操作或额外行。
                if !expanded {
                    GeometryReader { clipped in
                        text.fixedSize(horizontal:false,vertical:true).hidden()
                            .background {
                                GeometryReader { full in
                                    Color.clear.onChange(of:full.size.height > clipped.size.height + 0.5,initial:true) {
                                        _, value in truncated = value
                                    }
                                }
                            }
                    }.allowsHitTesting(false)
                }
            }
    }

    var body:some View {
        Hover { over in
            VStack(alignment:.leading,spacing:0) {
                Button {
                    store.anchor = rowID
                    store.openNote(n)
                } label: {
                    HStack(alignment:.top,spacing:11) {
                        if clockWidth > 0 { SummaryClock(n:n,date:dated) }
                        VStack(alignment:.leading,spacing:5) {
                            Text(n.title).font(Look.rowTitle).fixedSize(horizontal:false,vertical:true)
                            if !n.detail.isEmpty { intro.foregroundStyle(Look.prose) }
                        }.frame(maxWidth:.infinity,alignment:.leading)
                    }.padding(.horizontal,Look.inset).padding(.top,Look.inset)
                        .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
                if truncated || expanded {
                    Button(expanded ? Words.summaries.showLess : Words.summaries.showMore) {
                        if expanded { store.openParts.remove(key) } else { store.openParts.insert(key) }
                    }.buttonStyle(.link).font(Look.meta)
                        .padding(.leading,Look.inset + clockWidth).padding(.top,Look.related)
                }
                if !n.apps.isEmpty {
                    AppList(apps:n.apps)
                        .padding(.leading,Look.inset + clockWidth).padding(.trailing,Look.inset).padding(.top,7)
                }
            }.padding(.bottom,Look.inset)
                .background(targeted ? Color.accentColor.opacity(0.13) : fill(false,over),in:RoundedRectangle(cornerRadius:8))
        }.onHover { over in
            if over { store.pointed.id = n.id } else if store.pointed.id == n.id { store.pointed.id = nil }
        }.contextMenu {
            Button(Words.summaries.readSummary) { store.anchor = rowID; store.openNote(n) }
            Button(Words.mainUI.viewRecords) { store.anchor = rowID; store.evidence(n) }
            Divider()
            Button(Words.summaries.copyIntroduction) { store.copy(n.detail) }
            Button(Words.summaries.copyFullText) { store.copy(n.title + "\n\n" + n.body) }
        }.destination(rowID,store)
    }
}

struct ReaderView:View {
    let store: DesktopStore
    let note:Note

    var body: some View {
        let document = store.reading.document
        VStack(alignment:.leading,spacing:15) {
            Text(note.dated).monospacedDigit().font(.callout).foregroundStyle(.secondary)
            marked(note.title,store.term).font(Look.readingTitle).textSelection(.enabled)
            if !store.term.isEmpty && note.detail.localizedCaseInsensitiveContains(store.term) {
                VStack(alignment:.leading,spacing:5) {
                    Text(Words.summaries.introduction).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    marked(note.detail,store.term).lineSpacing(3).textSelection(.enabled)
                }.padding(10).frame(maxWidth:.infinity,alignment:.leading)
                    .background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:8))
            }
            AppList(apps:note.apps)
            if store.reading.unavailable {
                Empty(title: store.failure.isEmpty ? L("无法读取摘要", "Summary unavailable") : store.failure,
                      text: Words.summaries.pressRToTryAgain)
            }
            ForEach(document?.sections ?? []) { paragraph in
                if paragraph.id == document?.firstCompact { Divider() }
                section(paragraph)
            }
            if let writer = note.writer {
                Divider()
                Text(Words.summaries.byWriter(writer: "\(writer)")).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.horizontal,10).padding(.vertical,6)
            .background(ReaderMarker(store:store))
    }
    @ViewBuilder private func section(_ p:Passage) -> some View {
        let matches = !store.term.isEmpty && (p.title.localizedCaseInsensitiveContains(store.term) || p.text.contains { $0.localizedCaseInsensitiveContains(store.term) })
        let open = (!p.compact || matches) != store.readerToggles.contains(p.id)
        VStack(alignment:.leading,spacing:8) {
            if p.compact {
                Button {
                    store.readerSection = "para\(p.id)"
                    if store.readerToggles.contains(p.id) { store.readerToggles.remove(p.id) } else { store.readerToggles.insert(p.id) }
                } label: {
                    HStack(spacing:6) {
                        Image(systemName:"chevron.right").rotationEffect(.degrees(open ? 90:0)).font(.caption)
                        marked(p.title,store.term).fontWeight(.medium)
                        if p.kind == "sources" { Text("\(p.text.count)") }
                        Spacer()
                    }.foregroundStyle(.secondary).contentShape(Rectangle())
                }.buttonStyle(.plain)
            } else if !p.title.isEmpty {
                marked(p.title,store.term).font(.system(size:14,weight:.semibold)).textSelection(.enabled)
            }
            if open {
                ForEach(Array(p.text.enumerated()),id:\.offset) { _,line in
                    if p.kind == "sources" {
                        citation(line,p.id)
                        if !store.term.isEmpty && line.localizedCaseInsensitiveContains(store.term) {
                            marked(line,store.term).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    else {
                        let bullet = line.hasPrefix("- ") || line.hasPrefix("* ")
                        HStack(alignment:.firstTextBaseline,spacing:7) {
                            if bullet { Text("•").foregroundStyle(.secondary) }
                            marked(String(line.dropFirst(bullet ? 2:0)).replacingOccurrences(of:"\u{60}",with:""), store.term)
                                .lineSpacing(4).fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                        }
                    }
                }
            }
        }.destination("para\(p.id)",store, reader: true)
    }
    /// 引用里可能只有文件名，也可能是数据搬家以前的路径。文件名不会重复，按它在现有的摘要里找。
    static func cited(_ url: URL, in notes: NoteIndex) -> Note? {
        notes[url.lastPathComponent]
    }
    @ViewBuilder private func citation(_ line:String,_ id:Int) -> some View {
        let written = String(line.drop(while:{ $0 == "-" || $0 == " " })).replacingOccurrences(of:"\u{60}",with:"")
        let url = URL(fileURLWithPath:written), name = url.lastPathComponent
        let prior = Self.cited(url, in: store.noteIndex), path = prior?.url.path ?? written
        let folder = url.deletingLastPathComponent().lastPathComponent
        let segment = DesktopQuery.date(String(folder.prefix(11)) + folder.dropFirst(11).replacingOccurrences(of:"-",with:":"))
        HStack {
            if let prior {
                Button { store.readerSection = "para\(id)"; store.openNote(prior) } label: {
                    Text(prior.dated + "  " + prior.title).lineLimit(1)
                }.buttonStyle(.link)
            } else if name == "events.jsonl", let segment {
                let end = segment.addingTimeInterval(600)
                Button(HistoryDay.short(HistoryDay.offset(segment)) + "  " + HistoryDay.span(segment,end) + Words.summaries.viewRecords) {
                    store.readerSection = "para\(id)"
                    store.inspect(.raw,day:store.offset(segment),range:nil)
                    store.setSpan(segment, end)
                }.buttonStyle(.link)
            } else if name == "clipboard.jsonl" {
                Button(Words.summaries.viewClipboard) {
                    store.readerSection = "para\(id)"; store.evidence(note,clips:true)
                }.buttonStyle(.link).help(Words.summaries.viewClipboardEntriesForThisTime)
            } else { Text(name).lineLimit(1).truncationMode(.middle) }
            Spacer()
            Button { store.copy(path) } label: { Image(systemName:"doc.on.doc") }.buttonStyle(.borderless).help(Words.summaries.copyFilePath)
        }.font(.callout).help(path)
    }
}

private struct ReaderMarker:NSViewRepresentable {
    let store:DesktopStore
    func makeNSView(context:Context) -> NSView {
        let view = NSView()
        store.readerMarker = view
        return view
    }
    func updateNSView(_ nsView:NSView,context:Context) { store.readerMarker = nsView }
}
