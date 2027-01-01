import SwiftUI
import NaturalLanguage

/// 仅在本机归并实际存在的词组。摘要同一天可以谈到多个主题，不累加用时。
struct SummaryTopic:Identifiable, Sendable {
    struct Source:Identifiable, Sendable {
        let note:Note
        let section:String
        let heading:String
        var id:String { note.id }
        var details = [Source]()
    }
    let id:String
    let name:String
    let notes:[Source]

    private init(id:String,name:String,notes:[Source]) {
        self.id = id
        self.name = name
        // 只折叠该主题里已经命中的短摘要。汇总未命中时，短摘要独立显示。
        let summaries = notes.filter { $0.note.long }
        var children = [String:[Source]]()
        let topLevel = notes.filter { item in
            guard !item.note.long, let parent = summaries.first(where: { $0.note.holds(item.note) })
            else { return true }
            children[parent.id,default:[]].append(item)
            return false
        }
        self.notes = topLevel.map { item in
            var row = item
            row.details = children[item.id] ?? []
            return row
        }
    }

    private struct Phrase {
        let label:String, key:String
        let words:Int
        var hits = [Int:Source]()
        var score:Double {
            let coverage = log2(Double(hits.count)+1)
            return coverage * (1 + Double(min(words,4)-1) * 0.46)
        }
    }

    // 避免“查看、修改、进度”等跨项目词把不相关的摘要连起来。
    private static let stop:Set<String> = Set("""
    查看 浏览 切换 阅读 修改 调整 编辑 检查 确认 优化 制作 整理 编辑 更新 设计 进展 进度 继续 预览 评审 检验 评价 评估 处理 完成 下载 管理
    调研 反馈 研究 开发 计划 讨论 启动 跟进 安装 记录 准备 相关 其他 补充 建议 查询 请求 状态 任务 退出 发布 修正 运行 项目 配置
    的 在 到 为 中 和 与 并 或 上 下 于 也 及 从 了 对 后 等 前台 进行 使用 修复 工作 审查 问题 交流 情况
    a an and or on in for at the with of by from to review planning implementation progress setup updates update testing discussion design remaining remained open other activity reviewing first second third section report conversation development research using work developing exploring completed related preparation preparing
    """.split(whereSeparator:\.isWhitespace).map(String.init))

    // 本应用在中英文摘要中的两种名字。原文和段落定位保留不变。
    private static func normalized(_ text:String) -> String {
        text.replacingOccurrences(of:"Mac History",with:"电脑历史",options:.caseInsensitive)
    }
    static func group(_ notes:[Note]) -> [SummaryTopic] {
        guard !notes.isEmpty else { return [] }
        let tokenizer = NLTokenizer(unit:.word)
        var phrases = [String:Phrase]()
        for (index,n) in notes.enumerated() where n.readable {
            if Task.isCancelled { return [] }
            let origin = Source(note:n,section:"",heading:n.title)
            let sections = Passage.read(n.body).filter { $0.kind == "body" && !$0.title.isEmpty }
            let headings = sections.map { Source(note:n,section:"para\($0.id)",heading:$0.title) } + [origin]
            for source in headings {
                let line = normalized(source.heading)
                tokenizer.string = line
                // 英文连字符词作为整体取候选，避免把 Invented-language 拆成 Invented。
                var ranges:[Range<String.Index>] = []
                for token in tokenizer.tokens(for:line.startIndex..<line.endIndex).prefix(40) {
                    if let last = ranges.last,
                       ["-","‑","‐"].contains(String(line[last.upperBound..<token.lowerBound])),
                       line[last].last?.isASCII == true, line[token].first?.isASCII == true {
                        ranges[ranges.count-1] = last.lowerBound..<token.upperBound
                    } else { ranges.append(token) }
                }
                for i in ranges.indices {
                    for j in i..<min(i+5,ranges.count) {
                        let word = line[ranges[j]].lowercased()
                        if stop.contains(word) || word.hasPrefix("第") { break }
                        if j > i && !line[ranges[j-1].upperBound..<ranges[j].lowerBound].allSatisfy(\.isWhitespace) { break }
                        let value = String(line[ranges[i].lowerBound..<ranges[j].upperBound])
                        if value.count > 32 { break }
                        guard value.count >= 3, value.contains(where:\.isLetter), j == i || word.count > 1 else { continue }
                        let key = value.lowercased()
                        if j == i && value.allSatisfy({ $0.isASCII }) && value.lowercased() == value { continue }
                        if phrases[key]?.hits[index] != nil { continue }
                        phrases[key,default:Phrase(label:value,key:key,words:j-i+1)].hits[index] = source
                    }
                }
            }
        }
        let candidates = phrases.values.filter { $0.hits.count > 1 }.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.label.count != $1.label.count { return $0.label.count > $1.label.count }
            return $0.key < $1.key
        }
        var groups = [SummaryTopic](), used = [Int:Set<String>]()
        for phrase in candidates {
            let active = phrase.hits.keys.filter { i in
                guard let seen = used[i] else { return true }
                guard seen.count < 2, let text = phrase.hits[i]?.heading else { return false }
                let heading = normalized(text).lowercased()
                guard let phraseRange = heading.range(of:phrase.key) else { return false }
                // 同一个标题中的重叠词组只保留先选中的组。
                return !seen.contains { known in
                    if known.contains(phrase.key) || phrase.key.contains(known) { return true }
                    return heading.range(of:known)?.overlaps(phraseRange) == true
                }
            }.sorted()
            guard active.count >= 2 else { continue }
            let sources = active.compactMap { phrase.hits[$0] }
            for i in active { used[i,default:[]].insert(phrase.key) }
            groups.append(SummaryTopic(id:"topic/" + phrase.key,name:phrase.label,notes:sources))
        }
        let other = notes.indices.filter { used[$0] == nil }.map { Source(note:notes[$0],section:"",heading:notes[$0].title) }
        if !other.isEmpty { groups.append(SummaryTopic(id:"ungrouped",name:"",notes:other)) }
        return groups
    }

    /// 排序只比较列表中独立显示的摘要。收起及展开不应改变计数，也不重复计算汇总内的短摘要。
    static func ordered(_ groups:[SummaryTopic],byCount:Bool) -> [SummaryTopic] {
        groups.sorted {
            if $0.id == "ungrouped" || $1.id == "ungrouped" { return $0.id != "ungrouped" }
            let a = $0.notes.count, b = $1.notes.count
            if byCount && a != b { return a > b }
            let first = $0.notes.first?.note.start ?? Date.distantPast
            let second = $1.notes.first?.note.start ?? Date.distantPast
            if first != second { return first > second }
            return a != b ? a > b : $0.id < $1.id
        }
    }
}

struct TopicBrowser:View {
    let store: DesktopStore
    let notes:[Note]

    private struct Request: Equatable {
        let notes:[Note]
        let language:UILanguage
        let span:Range<Date>
    }
    @State private var result:(Request,[SummaryTopic])?

    var body:some View {
        let useShort = store.scale == .day && store.range != nil && notes.contains { !$0.long }
        let request = Request(notes:useShort ? notes.filter { !$0.long } : notes, language:store.language, span:store.interval)
        Group {
            // A new summary joins the topics once they are made again.
            if let (loaded,groups) = result, loaded.span == request.span, loaded.language == request.language {
                body(SummaryTopic.ordered(groups,byCount:store.sortTopicsByCount))
            } else {
                ProgressView().controlSize(.small).frame(maxWidth:.infinity).padding()
            }
        }
        .task(id:request) {
            let groups = try? await DesktopQuery.read { _ in SummaryTopic.group(request.notes) }
            guard !Task.isCancelled, let groups else { return }
            result = (request, groups)
        }
    }

    private func body(_ groups:[SummaryTopic]) -> some View {
        VStack(alignment:.leading,spacing:0) {
            if groups.count == 1 && groups[0].id == "ungrouped" {
                HStack {
                    Text(Words.summaries.noRecurringTopics).foregroundStyle(.secondary)
                    Spacer()
                    Button(Words.summaries.viewByTime) {
                        store.byTopic = false; store.anchor = nil; store.pointed.id = nil; store.scrollTo("top")
                    }.buttonStyle(.link)
                }.padding(Look.inset)
                citations(groups[0])
            } else {
                ForEach(groups) { group in
                    if group.id != groups.first?.id { Line(left:28) }
                    topic(group)
                }
            }
        }
    }

    private func topic(_ group:SummaryTopic) -> some View {
        let open = store.openedTopics.contains(group.id)
        let count = group.notes.count
        let name = group.id == "ungrouped" ? Words.summaries.otherSummaries : group.name
        return VStack(alignment:.leading,spacing:0) {
            Hover { over in
                Button {
                    if open { store.openedTopics.remove(group.id) } else { store.openedTopics.insert(group.id) }
                } label: {
                    HStack(alignment:.firstTextBaseline,spacing:8) {
                        Image(systemName:"chevron.right").font(.system(size:10,weight:.semibold)).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(open ? 90 : 0)).frame(width:10)
                        Text(name).font(Look.rowTitle).fixedSize(horizontal:false,vertical:true)
                        Spacer(minLength:0)
                        if let recent = group.notes.first?.note {
                            Text(latest(recent)).font(Look.meta).monospacedDigit().foregroundStyle(.secondary).fixedSize()
                        }
                        Text(Words.summaries.countSummaries(count: count))
                            .font(Look.meta.weight(.medium)).monospacedDigit().fixedSize()
                            .frame(minWidth:isEnglish ? 84 : 66,alignment:.trailing)
                    }.padding(.horizontal,Look.inset).padding(.vertical,Look.inset)
                        .frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                        .background(fill(false,over),in:RoundedRectangle(cornerRadius:8))
                }.buttonStyle(.plain).accessibilityValue(open ? Words.history.expanded : Words.history.collapsed)
            }
            if open { citations(group).padding(.bottom,Look.inset) }
        }
    }

    private func latest(_ note:Note) -> String {
        Words.summaries.latest + (store.scale == .day ? HistoryDay.clock(HistoryDay.seconds(note.start)) : HistoryDay.short(note.day))
    }

    private func citations(_ group:SummaryTopic) -> some View {
        VStack(alignment:.leading,spacing:0) {
            ForEach(group.notes) { item in
                let key = group.id + "/" + item.id
                if item.id != group.notes.first?.id { Line() }
                if item.note.long {
                    SummaryHeader(store:store,note:item.note,
                                  midnight:store.scale == .day ? HistoryDay.date(store.day, relativeTo:store.today) : nil,
                                  key:key,count:item.details.count)
                        .padding(.top,Look.inset)
                }
                citation(item,key:key)
                if !item.details.isEmpty && store.openParts.contains(key) {
                    SummaryChildren {
                        ForEach(item.details) { detail in
                            if detail.id != item.details.first?.id { Line(left:store.scale == .day ? 62 : 83) }
                            citation(detail,key:group.id + "/" + detail.id)
                        }
                    }
                }
            }
        }
    }

    /// 主题名只用于分组。每个条目仍指向整份摘要，匹配的小标题提供独立的段落入口。
    @ViewBuilder private func citation(_ item:SummaryTopic.Source,key:String) -> some View {
        SummaryRow(store:store,n:item.note,topicKey:key).equatable()
        if !item.section.isEmpty && item.heading != item.note.title {
            Button {
                store.anchor = key
                store.openNote(item.note,section:item.section)
            } label: {
                HStack(spacing:Look.related) {
                    Text(Words.summaries.section).foregroundStyle(.secondary)
                    Text(item.heading).lineLimit(1)
                }.font(Look.meta).contentShape(Rectangle())
            }.buttonStyle(.link).help(item.heading)
                .padding(.leading,Look.inset + (item.note.long ? 0 : store.scale == .day ? 52 : 73))
                .padding(.trailing,Look.inset).padding(.bottom,Look.inset)
        }
    }
}
