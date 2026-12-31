import SwiftUI

/// What the window shows and does with the statistics, apart from how it looks.
@MainActor
final class StatisticsPanel: ObservableObject {
    /// Said wherever records are deleted.
    static let kept = "存下的统计也不变：那段时间用过哪些应用和网站、每分钟操作多少次，没有标题、网址和内容。不想留，在窗口的“统计”里另外删。"

    enum Choice: Hashable { case today, yesterday, week, month, own }
    @Published var choice = Choice.today { didSet { if choice != oldValue { change() } } }
    @Published var from: Date { didSet { if from != oldValue { change() } } }
    @Published var to: Date { didSet { if to != oldValue { change() } } }
    /// Of the time that is chosen, never of another one. Nil until they are there.
    @Published private(set) var figures: Figures?
    @Published private(set) var minutes: Int
    /// What the user has to agree to first.
    @Published var asked: Statistics.Change?
    @Published private(set) var said = ""
    /// Goes up with every other time that is chosen.
    @Published private(set) var turn = 0
    let live: URL, store: StatisticsStore
    /// Only the checks move this clock.
    var clock: () -> Date = { Date() }

    init(live: URL, folder: URL, clock: @escaping () -> Date = { Date() }) {
        (self.live, store, self.clock) = (live, StatisticsStore(folder: folder), clock)
        (from, to) = (Calendar.current.startOfDay(for: clock()), clock())
        minutes = Statistics.rule(folder).minutes
    }

    private func change() { (figures, asked, said) = (nil, nil, ""); turn += 1 }

    /// Up to the next midnight, or to now by itself.
    var span: Range<Int64>? {
        let calendar = Calendar.current, now = clock(), today = calendar.startOfDay(for: now)
        func day(_ days: Int) -> Date { calendar.date(byAdding: .day, value: days, to: today) ?? today }
        switch choice {
        case .today: return Statistics.whole(today, day(1), now: now)
        case .yesterday: return Statistics.whole(day(-1), today, now: now)
        case .week: return Statistics.whole(day(-6), day(1), now: now)
        case .month: return Statistics.whole(day(-29), day(1), now: now)
        case .own: return Statistics.whole(min(from, to), max(from, to), now: now)
        }
    }

    func look() async {
        let turn = turn, live = live, folder = store.folder, now = clock()
        guard let span else { figures = nil; return }
        let new = await Task.detached { Statistics.figures(live, folder, span, now: now) }.value
        // Another time was chosen meanwhile.
        guard turn == self.turn else { return }
        (figures, minutes) = (new, new.rule.minutes)
    }

    private func plan(_ action: Statistics.Action) async -> Statistics.Plan? {
        guard let span else { return nil }
        let live = live, store = store, now = Limits.micros(clock())
        return await Task.detached { try? Statistics.plan(action, live, store, span, now: now) }.value
    }
    func ask(_ action: Statistics.Action) async {
        said = ""
        let turn = turn, plan = await plan(action)
        guard turn == self.turn else { return }
        guard let change = plan?.change else { said = "统计或原始记录没能全部读出来，没有改动。"; return }
        if change.isEmpty { said = "这段时间没有要改的。" + (action == .rule && change.stays > 0 ? "有 \(change.stays) 段保留原来的数，因为当时用的原始记录已经不全。" : "") } else { asked = change }
    }
    /// Only what was told. If that is another thing by now, it is told again.
    func carryOut(_ told: Statistics.Change) async {
        asked = nil
        let turn = turn, store = store, live = live, plan = await plan(told.action)
        guard turn == self.turn, let plan else { said = "没有改动，请再试一次。"; return }
        guard plan.change == told else {
            said = "刚刚有变化，没有改动。请再看一次。"
            if !plan.change.isEmpty { asked = plan.change }
            return
        }
        let done = await Task.detached { Result { try plan.carryOut(store, live) } }.value
        if case .failure(let error) = done, error is StatisticsStore.Stale {
            await ask(told.action)
            said = "刚刚有变化，没有改动。请再看一次。"
            return
        }
        said = (try? done.get()) == nil ? "没有全部写成，请再试一次。" : ""
        await look()
    }

    func set(_ minutes: Int) async {
        said = (try? Statistics.set(AwayRule(minutes: minutes), store.folder)) == nil ? "没能存下，没有改动。" : ""
        await look()
    }
}

/// The same figures that the command and the AIs get. A first version that
/// does the job. How it should look is not decided yet.
struct StatisticsView: View {
    @ObservedObject var live: Live
    @ObservedObject var panel: StatisticsPanel
    @State private var all = false
    @State private var stuck = false

    init(live: Live) {
        self.live = live
        panel = live.panel
    }

    static func time(_ micros: Int64) -> String {
        let minutes = Int((Double(micros) / 60_000_000).rounded())
        return minutes == 0 && micros > 0 ? "不到 1 分钟" : minutes < 60 ? "\(minutes) 分钟" : "\(minutes / 60) 小时" + (minutes % 60 > 0 ? " \(minutes % 60) 分钟" : "")
    }
    static func clock(_ span: Range<Int64>) -> String {
        let from = Limits.date(span.lowerBound), to = Limits.date(span.upperBound), days = !Calendar.current.isDate(from, inSameDayAs: to)
        return from.formatted(.dateTime.month().day().hour().minute()) + "–" + (days ? to.formatted(.dateTime.month().day().hour().minute()) : to.formatted(date: .omitted, time: .shortened))
    }
    static let names = [("click", "点击"), ("context_menu", "右键"), ("drag", "拖动"), ("scroll", "滚动"), ("copy", "复制"), ("cut", "剪切"), ("paste", "粘贴"), ("shortcut", "其他快捷键"), ("return", "回车"), ("escape", "Esc"),
                        ("typing", "键入"), ("typed_characters", "键入的字符"), ("app_switch", "切换应用"), ("sent_by_programs", "其中别的程序发出的")]
    static func why(_ gap: Timeline.Gap) -> String {
        let parts = ["interface": "界面", "applications": "应用切换", "mouse": "鼠标", "shortcuts": "快捷键", "typing": "键入", "clipboard": "剪贴板", "system": "系统状态", "presence": "在不在电脑前"]
        switch gap.why {
        case .paused: return "你暂停了记录"
        case .nothing: return "没有记录"
        case .erased: return "原始记录删掉了"
        case .deleted: return "你删掉了这段统计"
        case .unreadable: return "存下的统计读不出来"
        case .partly: return "没记全：" + gap.missing.sorted().map { parts[$0] ?? $0 }.joined(separator: "、")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Picker("", selection: $panel.choice) {
                    Text("今天").tag(StatisticsPanel.Choice.today)
                    Text("昨天").tag(StatisticsPanel.Choice.yesterday)
                    Text("最近 7 天").tag(StatisticsPanel.Choice.week)
                    Text("最近 30 天").tag(StatisticsPanel.Choice.month)
                    Text("自己选").tag(StatisticsPanel.Choice.own)
                }.labelsHidden().fixedSize()
                if panel.choice == .own {
                    DatePicker("", selection: $panel.from).labelsHidden()
                    Text("到")
                    DatePicker("", selection: $panel.to).labelsHidden()
                }
                Spacer()
                Menu("离开：\(panel.minutes) 分钟") {
                    ForEach([2, 3, 5, 10, 15, 30, 60], id: \.self) { rule($0) }
                    Menu("其他") { ForEach(AwayRule.allowed, id: \.self) { rule($0) } }
                }.controlSize(.small).fixedSize()
                Menu("管理") {
                    Button("按现在的离开规则改算…") { ask(.rule) }
                    Button("按现有的原始记录重新生成…") { ask(.records) }
                    Button("删除这段时间的统计…") { ask(.delete) }
                }.controlSize(.small).fixedSize().disabled(panel.figures == nil)
            }
            if stuck { Text("统计没能全部存好：有的内容读不出来、写不进去，或者统计文件坏了。会再试；存好之前，到期的原始记录先不删。").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
            if !panel.said.isEmpty { Text(panel.said).font(.caption).foregroundStyle(.orange) }
            if let figures = panel.figures { ScrollView { FiguresView(figures: figures, all: $all) } } else { ProgressView().controlSize(.small).frame(maxWidth: .infinity) }
        }
        .task(id: panel.turn) {
            // What goes on until now changes. The rest does not by itself.
            while !Task.isCancelled {
                stuck = live.keepsStatistics?.isStuck == true
                await panel.look()
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
        }
        .alert(panel.asked?.action == .delete ? "删除统计？" : "替换统计？", isPresented: Binding(get: { panel.asked != nil }, set: { if !$0 { panel.asked = nil } }), presenting: panel.asked) { change in
            Button(change.action == .delete ? "删除" : "替换", role: .destructive) { Task { await panel.carryOut(change) } }
            Button("取消", role: .cancel) {}
        } message: { Text($0.said) }
    }
    private func rule(_ minutes: Int) -> some View { Button("\(minutes) 分钟没有操作算离开") { Task { await panel.set(minutes) } } }
    private func ask(_ action: Statistics.Action) { Task { await panel.ask(action) } }

    struct FiguresView: View {
        let figures: Figures
        @Binding var all: Bool

        private func rows(_ list: [(name: String, value: String)]) -> some View {
            ForEach(Array(list.enumerated()), id: \.offset) { _, row in
                HStack { Text(verbatim: row.name).lineLimit(1); Spacer(); Text(verbatim: row.value).foregroundStyle(.secondary).monospacedDigit() }.font(.callout)
            }
        }
        private func head(_ text: String) -> some View { Text(text).font(.headline).padding(.top, 6) }

        var body: some View {
            let some = all ? Int.max : 8
            VStack(alignment: .leading, spacing: 4) {
                Text("在电脑前约 \(StatisticsView.time(figures.present))").font(.title3.bold())
                Text("离开约 \(StatisticsView.time(figures.away))" + (figures.unknown > 0 ? "，不知道 \(StatisticsView.time(figures.unknown))" : "") + (figures.stretches.max { $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound }.map { "，最长一次连续 \(StatisticsView.time($0.upperBound - $0.lowerBound))" } ?? "")).font(.callout)
                if let open = figures.open { Text("\(Limits.date(open).formatted(date: .omitted, time: .shortened)) 以后的是暂定的，还不知道你是不是已经离开。").font(.caption).foregroundStyle(.secondary) }
                Text("时长是估计。" + figures.rule.said).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("实际算的是 \(StatisticsView.clock(figures.span))，按整分钟。").font(.caption).foregroundStyle(.secondary)
                if figures.unread > 0 { Text("有 \(figures.unread) 个记录文件读不出来，下面的数偏少。").font(.caption).foregroundStyle(.orange) }
                if !figures.apps.isEmpty {
                    head("应用")
                    rows(figures.apps.filter { $0.time > 0 }.prefix(some).map { (DailyScope.name($0.app), StatisticsView.time($0.time)) })
                }
                if figures.unrecorded > 0 || figures.unrecordedActs > 0 { rows([("没有记录的应用、网站和隐身窗口", StatisticsView.time(figures.unrecorded) + (figures.unrecordedActs > 0 ? "，约 \(figures.unrecordedActs) 次点击、拖动或滚动" : ""))]) }
                if figures.unnamed >= 30_000_000 { rows([("不知道最前面是什么", StatisticsView.time(figures.unnamed))]) }
                if !figures.sites.isEmpty {
                    head("网站")
                    rows(figures.sites.prefix(some).map { ($0.site, StatisticsView.time($0.time)) })
                }
                head("次数")
                rows(StatisticsView.names.compactMap { name, said in figures.counts[name].map { (said, "\($0)") } } + [("剪贴板变化", "\(figures.clipboard)" + (figures.missed > 0 ? "，另有 \(figures.missed) 次没读到" : ""))])
                if !figures.others.isEmpty {
                    head("按别的离开规则算的时间")
                    rows(figures.others.suffix(some).reversed().map { (StatisticsView.clock($0.span), "\($0.minutes) 分钟") })
                }
                if !figures.bare.isEmpty {
                    head("后来删过原始记录的时间")
                    Text("数是删之前存下的，已经没法用原始记录核对。").font(.caption).foregroundStyle(.secondary)
                    rows(figures.bare.suffix(some).reversed().map { (StatisticsView.clock($0), "") })
                }
                if !figures.gaps.isEmpty || !figures.brief.isEmpty {
                    head("没有记全的时间")
                    rows(figures.gaps.suffix(some).reversed().map { (StatisticsView.clock($0.span), StatisticsView.why($0)) })
                    if !figures.brief.isEmpty { rows([("另有不到 10 秒没记全的 \(figures.brief.count) 次", "一共 \(StatisticsView.time(Spans.total(figures.brief)))")]) }
                }
                if max(figures.apps.filter { $0.time > 0 }.count, figures.sites.count, figures.gaps.count, figures.others.count, figures.bare.count) > 8 { Button(all ? "收起" : "全部显示") { all.toggle() }.buttonStyle(.link).font(.caption) }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
