import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// New exclusions never turn an allow list into record-all. A list in use
/// before an update is shown read-only alongside its editable exclusions.
struct ScopeEditor: View {
    @ObservedObject var live: Live
    let sites: Bool
    let close: () -> Void
    @State private var initial: DailyPreferences
    @State private var skipped: Set<String>
    @State private var entry = ""
    @State private var problem = ""

    init(live:Live, sites:Bool, close:@escaping ()->Void) {
        self.live = live
        self.sites = sites
        self.close = close
        _initial = State(initialValue:live.preferences)
        _skipped = State(initialValue:sites ? live.sites.omit : live.excludedApps)
    }
    private var limited: Bool { sites ? initial.sites.onlyListed : !initial.everyApp }
    private var title:String { sites ? L("跳过的网站","Excluded Websites") : L("跳过的应用","Excluded Apps") }
    private func label(_ id:String) -> String { sites ? id : App.name(id) }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.directoryURL = URL(fileURLWithPath:"/Applications")
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        problem = ""
        for url in panel.urls {
            guard let id = Bundle(url:url)?.bundleIdentifier else {
                problem = L("无法识别所选应用。","Couldn’t identify the selected app.")
                continue
            }
            skipped.insert(id)
        }
    }
    private func addSites() -> Bool {
        let added = DailySites.domains(entry)
        guard !added.isEmpty else { problem = DomainWords.empty(english:isEnglish); return false }
        var proposed = initial.sites
        proposed.excluded = skipped.union(added).sorted().joined(separator:", ")
        guard proposed.problem == nil else {
            problem = proposed.allowed.utf8.count + proposed.excluded.utf8.count > 4096 ? DomainWords.tooLong(english:isEnglish) : DomainWords.invalid(english:isEnglish)
            return false
        }
        skipped.formUnion(added)
        problem = ""
        entry = ""
        return true
    }
    private func save() {
        if sites && !entry.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && !addSites() { return }
        let current = live.preferences
        guard live.readable, sites ? current.sites == initial.sites :
                current.everyApp == initial.everyApp && current.apps == initial.apps && current.excludedApps == initial.excludedApps else {
            problem = L("范围已在别处修改，请重新打开。","Recording scope changed. Reopen this list.")
            return
        }
        let ok = live.edit { next in
            if sites { next.sites.excluded = skipped.sorted().joined(separator:", ") }
            else { next.excludedApps = skipped }
        }
        if ok { close() } else { problem = live.updateMessage }
    }
    private func list(_ entries:Set<String>, editable:Bool) -> some View {
        Box {
            ForEach(entries.sorted(),id:\.self) { id in
                HStack {
                    if !sites { Icon(app:id,size:20) }
                    Text(verbatim:label(id)).lineLimit(1).truncationMode(.middle).help(id)
                    Spacer()
                    if editable {
                        Button { skipped.remove(id) } label: { Image(systemName:"minus.circle") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel(L("移除 ","Remove ")+label(id))
                    }
                }.padding(.horizontal,12).frame(height:33)
            }
        }
    }
    var body: some View {
        SettingsDetail(title:title,close:close,save:save) {
            if limited {
                let entries = sites ? initial.sites.include : initial.apps
                Text(sites ? L("只记录以下网站，跳过名单优先","Only these websites are included. Exclusions take priority.") : L("只记录以下应用，跳过名单优先","Only these apps are included. Exclusions take priority."))
                    .font(.callout).foregroundStyle(.secondary)
                list(entries,editable:false)
                Text(title).font(.headline)
            }
            HStack {
                if sites {
                    TextField("example.com",text:$entry).onSubmit { _ = addSites() }
                    Button(L("添加","Add")) { _ = addSites() }.disabled(entry.isEmpty)
                } else {
                    Button(action:addApp) { Label(L("添加应用…","Add Apps…"),systemImage:"plus") }
                    Spacer()
                }
            }
            if !problem.isEmpty { Text(problem).font(.callout).foregroundStyle(.orange) }
            if skipped.isEmpty {
                Text(sites ? L("没有跳过的网站","No excluded websites") : L("没有跳过的应用","No excluded apps")).foregroundStyle(.secondary)
            } else { list(skipped,editable:true) }
        }
    }
}

struct RetentionEditor: View {
    @ObservedObject var live: Live
    let close: () -> Void
    @State private var days: Int
    @State private var custom = ""
    @State private var review: Review?
    @State private var working = false
    @State private var problem = ""
    @State private var job: Task<Void,Never>?
    private static let presets = [0,7,30,90,180,365]
    struct Review: Identifiable {
        var id = UUID()
        let days, turn: Int
        let result: Erase.Result
        let cutoff: Date
    }

    init(live:Live,close:@escaping ()->Void) {
        self.live = live
        self.close = close
        let value = live.keepDays ?? 0
        _days = State(initialValue:Self.presets.contains(value) ? value : -1)
        _custom = State(initialValue:value > 0 ? String(value) : "")
    }
    static func label(_ days:Int?) -> String {
        guard let days, days != 0 else { return Words.retention.forever }
        return L("\(days) 天",days == 1 ? "1 day" : "\(days) days")
    }
    private var value: Int? {
        if days != -1 { return days }
        guard let n = Int(custom), (1...Live.longest).contains(n) else { return nil }
        return n
    }
    private func apply(_ days:Int?) {
        do {
            try live.keep(days:days)
            if live.holding {
                problem = L("未能解除清理保护，暂时不会删除。","Couldn’t release the hold. Records won’t be deleted.")
            } else { close() }
        } catch { problem = L("保留期限未保存。","Couldn’t save the retention period.") }
    }
    private func save(_ consent: Review? = nil) {
        guard let value, !working, live.readable else { return }
        guard value != 0 else { apply(nil); return }
        if !live.holding && value >= live.keepDays ?? .max { apply(value); return }
        let root = live.root, turn = live.previews.turn("update_settings")
        working = true
        job = Task {
            let span = Live.expiry(value)
            let result = await Task.detached { Erase.run(root,span,apply:false,expiring:true) }.value
            guard !Task.isCancelled else { return }
            working = false
            guard turn == live.previews.turn("update_settings") else {
                problem = L("记录或设置发生了变化，请重试。","Records or settings changed. Try again.")
                return
            }
            if let consent, consent.days == value, consent.turn == turn, consent.result == result {
                apply(value)
            } else {
                review = Review(days:value,turn:turn,result:result,cutoff:span.upperBound)
            }
        }
    }
    var body: some View {
        SettingsDetail(title:Words.retention.recordRetention,close:close,save:{ save() },disabled:working || value == nil) {
            if live.holding {
                Text(L("重装前的旧记录还留着，要留多久？","Records from before you reinstalled are still here. How long should they stay?"))
            }
            Picker(Words.prefs.keepRecordsFor,selection:$days) {
                ForEach(Self.presets,id:\.self) { n in Text(Self.label(n)).tag(n) }
                Text(L("自定义","Custom")).tag(-1)
            }.pickerStyle(.radioGroup).labelsHidden().frame(maxWidth:.infinity,alignment:.leading).disabled(working)
            if days == -1 {
                HStack {
                    TextField("1–\(Live.longest)",text:$custom).frame(width:110).disabled(working)
                    Text(L("天","days"))
                }
            }
            if working { ProgressView().controlSize(.small) }
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange) }
        }
        .onDisappear { job?.cancel() }
        .alert(item:$review) { plan in
            let date = plan.cutoff.formatted(date:.abbreviated,time:.shortened)
            let rows = plan.result.rows
            let other = plan.result.left.isEmpty ? "" : L("另有部分记录无法核对。","Some records couldn’t be counted. ")
            let message = L("将永久删除 \(date) 前的 \(rows) 条原始记录。", "\(rows) records before \(date) will be permanently deleted. ")
                + other + Words.retention.keepSummaries
            return Alert(title:Text(Words.retention.shortenTo(count:plan.days)),message:Text(message),
                         primaryButton:.destructive(Text(Words.retention.applyDays(count:plan.days))) { save(plan) },
                         secondaryButton:.cancel(Text(Words.common.cancel)))
        }
    }
}

struct AwayControl: View {
    let store: DesktopStore
    @State private var minutes = 3
    @State private var failed = false
    private func reload() { minutes = Statistics.rule(store.live.statistics).minutes }
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            SettingLine(title:L("多久没操作算离开","Away after no input for")) {
                Picker(L("离开时间","Idle time"),selection:Binding(get:{minutes},set:{ next in
                    do {
                        try store.live.setAway(minutes:next)
                        minutes = next
                        failed = false
                    } catch { failed = true }
                })) {
                    ForEach(AwayRule.allowed,id:\.self) { value in Text(L("\(value) 分钟","\(value) min")).tag(value) }
                }.labelsHidden().fixedSize()
            }
            if failed { Text(L("未能保存。","Couldn’t save.")).font(.callout).foregroundStyle(.orange).padding(.horizontal,Look.inset).padding(.bottom,Look.compact) }
        }
        // Live publishes its own changes. An open pane must update even
        // when the window has no other reason to redraw.
        .onReceive(store.live.$outside) { _ in reload() }
    }
}
