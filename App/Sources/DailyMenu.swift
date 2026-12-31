import AppKit
import SwiftUI

/// The menu bar is where a recorder that is always on gets controlled.
@MainActor
final class DailyMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    private let live: Live
    private let show: () -> Void

    init(_ live: Live, show: @escaping () -> Void) {
        self.live = live
        self.show = show
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
    }

    private func add(_ title: String, to menu: NSMenu, on: Bool = true, _ action: @escaping @MainActor () -> Void) {
        let item = ActionItem(title: title, run: action)
        item.isEnabled = on
        menu.addItem(item)
    }

    private func submenu(_ title: String) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let child = NSMenu()
        child.autoenablesItems = false
        item.submenu = child
        menu.addItem(item)
        return child
    }

    /// What one comes here for. Everything else is in the window.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // The icon says that something is missing. This is what to do about it.
        if live.needsAccessibility || live.keyboardStatus == .inputMonitoringDenied {
            add(L("开启系统权限…","Turn On Permissions…"), to: menu) { [live] in
                if live.needsAccessibility { live.requestPermission() } else { live.requestKeyboard() }
            }
            menu.addItem(.separator())
        }
        switch live.phase {
        case .paused: add(L("继续记录","Resume Recording"), to: menu) { [live] in live.resume() }
        case .recording:
            let pause = submenu(L("暂停","Pause"))
            for choice in PauseChoice.allCases { add(choice.displayName, to: pause) { [live] in live.pause(choice.pause()) } }
        default: add(L("开始记录","Start Recording"), to: menu) { [live] in live.begin() }
        }
        add(L("打开电脑历史","Open Mac History"), to: menu, show)
        menu.addItem(.separator())
        add(L("隐藏菜单栏图标","Hide Menu Bar Icon"), to: menu) { [live] in Self.hide(live) }
        add(L("退出","Quit"), to: menu) { [live] in live.quit() }
    }

    /// Said before, since afterwards there is no icon to ask.
    static func hide(_ live: Live, agreed: () -> Bool = asksToHide) {
        guard agreed() else { return }
        DesktopOptions.apply(["hideMenuIcon": true], to: DesktopOptions.defaults(for: live.root))
    }
    private static func asksToHide() -> Bool {
        let alert = NSAlert()
        alert.messageText = L("隐藏菜单栏图标？","Hide the menu bar icon?")
        alert.informativeText = L("记录不会停。再次打开应用，就能在设置里重新显示。","Recording continues. Open the app again to bring the icon back in Settings.")
        alert.addButton(withTitle: L("隐藏","Hide"))
        alert.addButton(withTitle: L("取消","Cancel"))
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
}

extension Live {
    /// The time and the rows are the ones the question is about, however long
    /// it stays open.
    func clearRecent(_ title: String, _ seconds: TimeInterval, agreed: ((String) -> Bool)? = nil) {
        let span = Live.recent(seconds)
        while true {
            let extent = Erase.extent(root), turn = previews.turn("delete_records")
            guard (agreed ?? Self.asksToClear)(title) else { return }
            // Something else was deleted meanwhile, and the files are not the ones that were asked about.
            guard previews.turn("delete_records") == turn else { continue }
            erase(span, within: extent)
            return
        }
    }
    private static func asksToClear(_ title: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = L("清除最近 \(title)的原始记录？","Clear records from the last \(title)?")
        alert.informativeText = L("删除后无法恢复。摘要和统计会保留。","This can’t be undone. Summaries and statistics are kept.")
        alert.addButton(withTitle: L("清除","Clear")).hasDestructiveAction = true
        alert.addButton(withTitle: L("取消","Cancel"))
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
}

extension Live {
    /// The icon alone while all is well. Another one, with a word, whenever
    /// something that should be recorded is not.
    static func badge(_ phase: Phase, _ trouble: String) -> (symbol: String, title: String) {
        switch phase {
        case .recording, .stopping: return trouble.isEmpty ? ("clock.arrow.circlepath", "") : ("clock.badge.exclamationmark", trouble)
        case .paused: return ("pause.circle", phase.rawValue)
        case .idle: return ("clock.badge.xmark", phase.rawValue)
        }
    }
}

enum PauseChoice: String, CaseIterable {
    case short = "10 分钟", hour = "1 小时", tomorrow = "到明天早上 8 点", open = "直到我继续"

    /// So long, or until then.
    func pause() -> PauseEnd? {
        switch self {
        case .short: return .after(600)
        case .hour: return .after(3600)
        case .tomorrow: return end().map(PauseEnd.at)
        case .open: return nil
        }
    }

    func end(_ now: Date = Date()) -> Date? {
        switch self {
        case .short: return now.addingTimeInterval(600)
        case .hour: return now.addingTimeInterval(3600)
        case .tomorrow:
            return Calendar.current.nextDate(after: Calendar.current.startOfDay(for: now).addingTimeInterval(86399),
                                             matching: DateComponents(hour: 8), matchingPolicy: .nextTime)
        case .open: return nil
        }
    }
}

private final class ActionItem: NSMenuItem {
    private let run: @MainActor () -> Void
    init(title: String, run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @MainActor @objc private func fire() { run() }
}

extension Live {
    var headline: String {
        switch phase {
        case .recording: return (limited ? "记录中，有限制" : "记录中") + " · \(label)"
        case .paused:
            guard pausedByUser else { return "休眠、熄屏或切换用户，暂未记录" }
            guard let resumeAt else { return "已暂停，等你继续" }
            return "已暂停，" + resumeAt.formatted(date: .omitted, time: .shortened) + " 自动继续"
        default: return phase.rawValue + (note.isEmpty ? "" : " · " + note)
        }
    }

    func quit() {
        guard canQuit() else { return }
        Resident.quitByUser()
        NSApp.terminate(nil)
    }
}

/// Everything here applies at once, while recording continues.
struct DailyPanel: View {
    @ObservedObject var live: Live
    @State private var editingApps = false
    @State private var editingSites = false
    @State private var uninstalling = false
    @State private var keeper = Resident.Keeper.works
    @State private var loginFailed = false

    /// What is shown is what is saved. A change that cannot be saved is none.
    private func option(_ path: WritableKeyPath<DailyPreferences, Bool>) -> Binding<Bool> {
        Binding(get: { live.preferences[keyPath: path] }, set: { value in
            live.edit { $0[keyPath: path] = value }
        })
    }
    private var keeping: String {
        switch keeper {
        case .forbidden: return "系统设置 › 通用 › 登录项里关掉了它的后台运行：现在不会自动启动，意外退出后也不会恢复。要恢复，请在那里打开。"
        case .failed: return "负责自动启动和恢复的后台程序没有注册上：意外退出后不会自动恢复，登录后也不会自动启动。退出再打开会再试一次。"
        case .works:
            let login = live.launch.on()
            return "你点“退出”以后，停到再次打开" + (login ? "或下次登录" : "") + "。其他情况都算意外退出，包括用活动监视器强制结束，一分钟内会自动恢复。" + (login ? "" : "所以关掉自动启动以后，后台每分钟的检查还在，只管这次登录里打开过又意外退出的情况。")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text("电脑历史").font(.title2.bold())
                    HStack(spacing: 6) {
                        Circle().fill(live.phase == .recording ? Color.red : .secondary).frame(width: 8, height: 8)
                        Text(live.headline)
                        if live.active { Text("\(live.count) 条").monospacedDigit().foregroundStyle(.secondary) }
                    }
                }
                Spacer()
                if live.phase == .paused {
                    Button("继续", systemImage: "play.fill") { live.resume() }.buttonStyle(.borderedProminent)
                } else if live.phase == .recording {
                    Menu("暂停") {
                        ForEach(PauseChoice.allCases, id: \.self) { choice in
                            Button(choice.rawValue) { live.pause(choice.pause()) }
                        }
                    }.fixedSize()
                } else {
                    Button("开始记录") { live.begin() }.buttonStyle(.borderedProminent)
                }
            }.controlSize(.large)
            if live.needsAccessibility {
                notice(live.accessNote, action: live.requestPermission)
            }
            if live.keyboardStatus == .inputMonitoringDenied {
                notice("缺少输入监控权限，快捷键和键入文字没有记录。", action: live.requestKeyboard)
            }
            if !live.needsAccessibility, live.active, !live.note.isEmpty {
                Text(live.note).font(.callout).foregroundStyle(.secondary)
            }
            if !live.updateMessage.isEmpty { Text(live.updateMessage).font(.callout).foregroundStyle(.secondary) }
            if live.holding, let rows = live.heldBack, let days = live.keepDays {
                HStack {
                    Text("重新装上以前，记录设成只留 \(days) 天。留着的记录里有 \(rows) 条更早的" + (live.heldUnclear ? "，还有一些数不出来" : "") + "，都还没有删。").font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("都留着") { try? live.keep(days: nil) }
                    Button("永久删除这些", role: .destructive) { try? live.keep(days: days) }
                }
            }
            Divider()
            ScrollView { settings }
                .frame(minHeight: 200, maxHeight: 322)
                .layoutPriority(1)
            Divider()
            if let summaries = live.summaries { HistoryTabs(live: live, summaries: summaries) } else { RunHistory(live: live) }
            Divider()
            HStack {
                Text("在接上的 AI 里直接问电脑上做过的事。").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版")
                    .font(.caption).foregroundStyle(.tertiary)
                if Resident.installed { Button("卸载…") { uninstalling = true } }
                Button("退出") { live.quit() }.keyboardShortcut("q")
            }
        }.disabled(live.transferring).padding(20).frame(width: 564, height: 674)
            .background(Color(nsColor: .windowBackgroundColor))
            .onAppear { keeper = live.keeper() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                keeper = live.keeper()
                live.changedOutside()
            }
            .sheet(isPresented: $editingApps) { AppScopeSheet(live: live) }
            .sheet(isPresented: $editingSites) { WebsiteRulesSheet(live: live) }
            .sheet(isPresented: $uninstalling) { UninstallSheet(live: live) }
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 14) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text("记录范围").foregroundStyle(.secondary)
                    HStack {
                        Button(live.everyApp ? "所有应用，排除 \(live.excludedApps.count) 个…" : live.label + "…") { editingApps = true }
                        Button(live.sites.active ? "网站规则已启用…" : "所有网站…") { editingSites = true }
                    }
                }
                GridRow {
                    Text("记录内容").foregroundStyle(.secondary)
                    HStack(spacing: 12) {
                        Toggle("电脑操作", isOn: option(\.computer))
                        Toggle("剪贴板", isOn: option(\.clipboard))
                    }
                }
                if let summaries = live.summaries {
                    GridRow {
                        Text("自动摘要").foregroundStyle(.secondary)
                        SummaryOption(summaries: summaries)
                    }
                }
                if let agents = live.agents() {
                    GridRow {
                        Text("来查记录的 AI").foregroundStyle(.secondary)
                        AgentsOption(live: live, agents: agents)
                    }
                }
                GridRow {
                    Text("原始记录").foregroundStyle(.secondary)
                    KeepOption(live: live)
                }
                GridRow {
                    Text("保持运行").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Toggle("登录后自动启动", isOn: Binding(get: { live.launch.on() }, set: { loginFailed = !live.startAtLogin($0) })).disabled(!Resident.installed)
                        if loginFailed { Text("没能改成，还是原来的设置。").font(.caption).foregroundStyle(.orange) }
                        Text(keeping).font(.caption).foregroundStyle(keeper == .works ? Color.secondary : .orange).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Text("“电脑操作”包括应用和窗口、界面内容、鼠标、快捷键、键入和滚动。“剪贴板”单独记录：不管在哪个应用、网站或隐身窗口里复制都会记，密码和密钥会遮住。关掉它以后，复制的内容如果显示在界面上，仍会作为界面内容记下。\n记录以明文存在本机。密码框里打的字和值、隐身窗口和已排除的应用里的操作不记，终端里输入的口令可能被记下。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 2)
    }

    private func notice(_ text: String, action: @escaping () -> Void) -> some View {
        HStack {
            Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Spacer()
            Button("去打开", action: action)
        }
    }
}

/// For how long raw records are kept. A shorter time deletes some.
private struct KeepOption: View {
    @ObservedObject var live: Live
    @State private var asked: (days: Int, rows: Int, unclear: Bool, turn: Int)?
    @State private var counting = false
    @State private var failed = false
    @State private var typing = false
    @State private var typed = ""

    static func name(_ days: Int?) -> String { days.map { "保留 \($0) 天" } ?? "一直保留" }
    private func set(_ days: Int?) { failed = (try? live.keep(days: days)) == nil }
    private func choose(_ days: Int?) {
        guard let days, days < live.keepDays ?? .max || live.holding else { return set(days) }
        let root = live.root, turn = live.previews.turn("update_settings")
        counting = true
        Task {
            let old = await Task.detached { Erase.run(root, Live.expiry(days), apply: false, expiring: true) }.value
            counting = false
            asked = (days, old.rows, !old.left.isEmpty, turn)
        }
    }
    /// Only what was asked about. Settings or records that changed meanwhile are asked about again.
    private func agree(_ asked: (days: Int, rows: Int, unclear: Bool, turn: Int)) {
        if live.previews.turn("update_settings") == asked.turn { set(asked.days) } else { choose(asked.days) }
    }

    var body: some View {
        HStack(spacing: 12) {
            Menu(Self.name(live.keepDays)) {
                ForEach([nil, 30, 90, 180, 365] as [Int?], id: \.self) { days in
                    Button(Self.name(days)) { choose(days) }
                }
                Button("其他天数…") { (typed, typing) = (live.keepDays.map(String.init) ?? "", true) }
            }.fixedSize().disabled(counting).alert("原始记录保留多少天？", isPresented: $typing) {
                TextField("1 到 \(Live.longest)", text: $typed)
                Button("好") { if let days = Int(typed.trimmingCharacters(in: .whitespaces)), (1...Live.longest).contains(days) { choose(days) } }
                Button("取消", role: .cancel) {}
            }
            Text(failed ? "没能保存，还是原来的设置。" : (live.keepsStatistics?.isStuck == true ? "统计没能全部存好，到期的先不删。" : "摘要和存下的统计不受影响。")).font(.caption).foregroundStyle(failed ? .orange : .secondary)
        }.alert("只保留最近 \(asked?.days ?? 0) 天的原始记录？", isPresented: Binding(get: { asked != nil }, set: { if !$0 { asked = nil } }), presenting: asked) { asked in
            Button("改成 \(asked.days) 天", role: .destructive) { agree(asked) }
            Button("取消", role: .cancel) {}
        } message: { asked in Text("更早的会永久删除，无法恢复，现在有 \(asked.rows) 条\(asked.unclear ? "，另有一些读不出来，没有算在里面" : "")，以后每天检查一次。摘要不变。" + StatisticsPanel.kept) }
    }
}

private struct AgentsOption: View {
    @ObservedObject var live: Live
    let agents: Agents
    @State private var catalog = [Agents.Listing]()
    @State private var expanded = false
    private var found: [Agents.Listing] { catalog.filter(\.found) }
    private var others: [Agent] { catalog.filter { !$0.found }.map(\.agent) }
    @State private var proposal: Set<Agent>?
    /// Taken out by the user, who has not confirmed yet.
    @State private var refused = Set<Agent>()
    @State private var busy = false
    @State private var told = Agents.Report()
    @State private var silent = [Agent]()

    private func look() {
        catalog = agents.catalog
        proposal = Agents.proposal(catalog, chosen: agents.kept.chosen, keeping: proposal, without: refused)
        silent = agents.withoutHint
    }

    private func change(_ work: @escaping @Sendable (Agents) -> Agents.Report) {
        busy = true
        Task {
            // Some have a program of their own for this, which takes a moment.
            told = await Task.detached { [agents] in work(agents) }.value
            look()
            busy = false
        }
    }
    private func set(_ agent: Agent, _ connect: Bool) {
        if proposal != nil {
            if connect { proposal?.insert(agent); refused.remove(agent) } else { proposal?.remove(agent); refused.insert(agent) }
        } else { change { connect ? $0.connect(agent) : $0.disconnect(agent) } }
    }
    private func confirm(_ chosen: Set<Agent>) {
        change { agents in
            let report = agents.connect(Agent.allCases.filter(chosen.contains))
            agents.keep { $0.chosen = true }
            return report
        }
    }

    @ViewBuilder private func option(_ entry: Agents.Listing) -> some View {
        let agent = entry.agent
        HStack(spacing: 4) {
            if entry.state == .unclear {
                Text(agent.name)
                Text("状态未知").foregroundStyle(.orange).font(.caption)
                Button("重查") { look() }.controlSize(.mini)
            } else {
                Toggle(agent.name, isOn: Binding(get: { proposal?.contains(agent) ?? (entry.state == .on) }, set: { set(agent, $0) }))
                Text(entry.detection.label).font(.caption).foregroundStyle(.secondary)
                    .help("只检查程序和配置，不验证登录。仅见配置时，程序可能已卸载或装在别处。")
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("此 Mac 上的 AI").font(.callout.bold())
            if found.isEmpty {
                Text("没有找到支持的程序或配置。").font(.caption).foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 2), alignment: .leading, spacing: 4) {
                    ForEach(found, id: \.agent) { entry in option(entry) }
                }.disabled(busy)
            }
            if !others.isEmpty {
                DisclosureGroup("其他支持的 AI（\(others.count)）", isExpanded: $expanded) {
                    Text("这台 Mac 上未发现：" + others.map(\.name).joined(separator: "、"))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            options
            if !found.isEmpty {
                Text("\(Agents.connectionNotice)查到的内容会进入对话，使用云端模型时会发给模型提供方。写摘要另选。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let proposal, found.contains(where: { $0.state == .off }) {
                HStack {
                    Button("接上选中的") { confirm(proposal) }.disabled(proposal.isEmpty)
                    Button("先都不接") { confirm([]) }
                }.controlSize(.small).disabled(busy)
            }
            ForEach(silent, id: \.self) { agent in
                HStack {
                    Text("\(agent.name) 的全局说明里还没有提醒它来查的那一句。").font(.caption)
                    let file = agents.hintFile(agent)
                    Button("在 \(file) 末尾加上") { change { $0.addHint(agent, to: file) } }
                    Button("不加") { agents.keep { $0.declined.insert(agent.rawValue) }; look() }
                }.controlSize(.small).disabled(busy)
            }
            let issues = told.left + catalog.compactMap(\.doubt).filter { !told.left.contains($0) }
            if !issues.isEmpty || !told.said.isEmpty {
                Text((issues + told.said).joined(separator: "\n")).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .font(.caption).foregroundStyle(issues.isEmpty ? Color.secondary : .orange)
            }
        }.frame(maxWidth: .infinity, alignment: .leading).onAppear(perform: look).onChange(of: live.outside) {
            if !busy { told = Agents.Report(); look() }
        }
    }
}

/// Before the app goes. What is deleted for good is asked about twice.
struct UninstallSheet: View {
    let live: Live
    @Environment(\.dismiss) private var dismiss
    @State private var stock: Uninstaller.Stock?
    @State private var withRecords = false
    @State private var asking = false

    init(live: Live, stock: Uninstaller.Stock? = nil) {
        self.live = live
        _stock = State(initialValue: stock)
    }

    private var uninstaller: Uninstaller { .real { [live] in live.finish(); return !live.active } }
    private func go() {
        let result = uninstaller.run(withRecords: withRecords), alert = NSAlert()
        alert.messageText = L("卸载电脑历史","Uninstall Mac History")
        if isEnglish, let result {
            let action = result.gone ? "Mac History was removed." : "The app is still installed."
            alert.informativeText = ([action] + result.left + result.said).joined(separator:"\n")
        } else if isEnglish {
            alert.informativeText = "Quit Mac History from the menu bar, then try again."
        } else { alert.informativeText = Uninstaller.told(result) }
        alert.runModal()
        // It has ended, also where something was left.
        if result == nil { dismiss() } else { exit(0) }
    }

    /// What each file is called is in what `--uninstall` lists, and what was
    /// left behind is told at the end.
    static func fate(_ stock: Uninstaller.Stock, deleting: Bool) -> String {
        let rows = stock.rows.formatted(), summaries = stock.summaries.formatted()
        let unread = stock.unread == 0 ? "" : L("另有 \(stock.unread) 处读不出来，没有算在条数里", " \(stock.unread) more \(stock.unread == 1 ? "item" : "items") couldn’t be read and \(stock.unread == 1 ? "isn’t" : "aren’t") counted") + (deleting ? L("，也会去删。", ", but will be deleted too.") : L("。", "."))
        return deleting ? L("\(rows) 条记录、\(summaries) 份摘要，以及统计、设置和我的提示词会永久删除，无法恢复。",
                            "\(rows) records, \(summaries) summaries, statistics, settings and your prompts will be permanently deleted. This can’t be undone.")
                + L("从现在到应用退出之间新记下的也一起删。", " Anything recorded until the app quits is deleted too.")
                + unread
            : L("\(rows) 条记录和 \(summaries) 份摘要会留在这台 Mac 上。", "\(rows) records and \(summaries) summaries will stay on this Mac.") + unread
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("卸载电脑历史？","Uninstall Mac History?")).font(.headline)
            Text(L("会移除应用和自动启动，断开已接入的 AI，并删除写摘要用的模型服务密钥（如果填过）。","This removes the app, stops it opening at login, disconnects your assistants, and deletes any API key you added for summaries.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let stock {
                Toggle(L("同时删除全部记录","Also delete everything it recorded"), isOn: $withRecords)
                Text(Self.fate(stock, deleting: withRecords)).foregroundStyle(withRecords ? Color.red : .secondary).fixedSize(horizontal: false, vertical: true)
            } else { ProgressView().controlSize(.small) }
            HStack {
                Spacer()
                Button(L("取消","Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("卸载","Uninstall"), role: .destructive) { if withRecords { asking = true } else { go() } }.disabled(stock == nil)
            }
        }.padding(20).frame(width: 380).task { if stock == nil { stock = await Task.detached { Uninstaller.stock(.real) }.value } }
            .alert(L("永久删除全部记录？","Permanently delete everything?"), isPresented: $asking) {
                Button(L("卸载并删除","Uninstall and Delete"), role: .destructive, action: go)
                Button(L("取消","Cancel"), role: .cancel) {}
            } message: { Text(stock.map { Self.fate($0, deleting: true) } ?? "") }
    }
}

private struct AppScopeSheet: View {
    @ObservedObject var live: Live
    @Environment(\.dismiss) private var dismiss
    @State private var every: Bool
    @State private var excluded: Set<String>
    @State private var listed: Set<String>
    @State private var failed = false
    @State private var rows: [(id: String, name: String)] = []
    /// As it was opened. Only what is different from this is changed.
    private let before: DailyPreferences

    init(live: Live) {
        self.live = live
        let before = live.preferences
        self.before = before
        _every = State(initialValue: live.everyApp)
        _excluded = State(initialValue: live.excludedApps)
        _listed = State(initialValue: before.apps)
    }

    private func on(_ id: String) -> Binding<Bool> {
        Binding(get: { every ? !excluded.contains(id) : listed.contains(id) && !excluded.contains(id) }, set: { value in
            if every {
                if value { excluded.remove(id) } else { excluded.insert(id) }
            } else if value {
                listed.insert(id)
                excluded.remove(id)
            } else {
                // Named once, it stays out, also if everything else is recorded again.
                listed.remove(id)
                excluded.insert(id)
            }
        })
    }

    private func refresh() {
        var ids = excluded.union(listed).union(DailyScope.protected.keys)
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier { ids.insert(id) }
        }
        ids.subtract(DailyScope.system.union([Bundle.main.bundleIdentifier ?? ""]))
        rows = ids.map { ($0, DailyScope.name($0)) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("记录哪些应用").font(.title2.bold())
            Picker("", selection: $every) {
                Text("所有应用，取消勾选的除外").tag(true)
                Text("只记录勾选的应用").tag(false)
            }.pickerStyle(.radioGroup).labelsHidden()
            List(rows, id: \.id) { row in Toggle(row.name, isOn: on(row.id)) }.frame(height: 300)
            HStack {
                Button("添加其他应用…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.applicationBundle]
                    panel.directoryURL = URL(fileURLWithPath: "/Applications")
                    guard panel.runModal() == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier else { return }
                    if every { excluded.insert(id) } else { listed.insert(id) }
                    refresh()
                }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("应用") {
                    let saved = live.edit { next in
                        if every != before.everyApp { next.everyApp = every }
                        next.excludedApps = next.excludedApps.taking(from: before.excludedApps, to: excluded)
                        next.apps = next.apps.taking(from: before.apps, to: listed)
                    }
                    if saved { dismiss() } else { failed = true }
                }.keyboardShortcut(.defaultAction).disabled(!every && listed.isEmpty)
            }
            if failed { Text(live.updateMessage).font(.callout).foregroundStyle(.orange) }
        }.padding(24).frame(width: 455).onAppear(perform: refresh)
    }
}

extension Set {
    /// With what was added and without what was taken away between these two.
    func taking(from old: Self, to new: Self) -> Self { union(new.subtracting(old)).subtracting(old.subtracting(new)) }
}
