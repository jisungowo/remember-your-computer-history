import SwiftUI

struct Tuning {
    let summaryLines = 4
    let summarySize: CGFloat = 13
    let rowPadding: CGFloat = 10
    let edge: CGFloat = 12
    let width: CGFloat = 604
    let prompt = "输入提示词"
}
enum PrefTab:String,CaseIterable {
    case pages = "通用", recording = "记录", ai = "AI"
    var label:String {
        switch self {
        case .pages: return Words.prefs.general
        case .recording: return Words.prefs.recording
        case .ai: return "AI"
        }
    }
}
extension Page {
    static let standard:[Page] = [.summary,.stats,.clips,.ai]
    var key:String {
        switch self {
        case .summary: return "summary"
        case .stats: return "stats"
        case .clips: return "clipboard"
        case .ai: return "ask"
        case .raw: return "records"
        }
    }
    var symbol:String {
        switch self {
        case .summary: return "text.alignleft"
        case .stats: return "chart.bar"
        case .clips: return "list.clipboard"
        case .ai: return "lightbulb"
        case .raw: return "list.bullet.rectangle"
        }
    }
    static func saved(in defaults:UserDefaults) -> [Page] {
        DesktopOptions.navigation(in:defaults).compactMap { key in allCases.first { $0.key == key } }
    }
}
extension DesktopStore {
    var otherPages:[Page] { Page.allCases.filter { !pages.contains($0) } }
    func editPages(_ next:[Page]) {
        guard !next.isEmpty, Set(next).count == next.count else { return }
        if !next.contains(page), pages.contains(page), query.isEmpty, history.isEmpty, reader == nil {
            switchPage(next[0])
        }
        pages = next
        defaults.set(next.map(\.key),forKey:"navigation.v1")
    }
    func togglePage(_ p:Page) {
        if pages.contains(p) { editPages(pages.filter { $0 != p }) } else { editPages(pages+[p]) }
    }
    func movePage(_ p:Page, _ shift:Int) {
        guard let i = pages.firstIndex(of:p), pages.indices.contains(i + shift) else { return }
        var next = pages; next.swapAt(i,i + shift); editPages(next)
    }
    func settings(_ tab:PrefTab = .pages) { prefTab = tab; dialog = .preferences }
    // 从“显示”或“设置”打开的隐藏页面与工具栏切页规则相同。
    func visit(_ p:Page) { switchPage(p) }
}

enum SettingsSize {
    static let row: CGFloat = 38
    static var width: CGFloat { isEnglish ? 452 : 414 }
    static var bodyHeight: CGFloat { min(440, max(230, (NSScreen.main?.visibleFrame.height ?? 800) - 230)) }
}
struct SettingRow:View {
    let title:String
    var value:String = ""
    let action:()->Void
    var body: some View {
        Button(action:action) {
            HStack(spacing:7) {
                Text(title).fixedSize()
                Spacer(minLength:1)
                Text(value).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                Image(systemName:"chevron.right").font(.system(size:10,weight:.semibold)).foregroundStyle(.tertiary)
            }.padding(.horizontal,Look.inset).frame(height:SettingsSize.row).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

extension DesktopStore {
    func refreshOptions() {
        let current = defaults
        let layout = Page.saved(in:current)
        if pages != layout { editPages(layout) }
        let choice = UILanguage(rawValue: current.string(forKey:"ui.language") ?? "") ?? .system
        if choice != language { language = choice }
        let options = RecordsState(current)
        if options.includeTemporary != records.includeTemporary || options.combine != records.combine ||
            options.includeUnavailable != records.includeUnavailable {
            records.includeTemporary = options.includeTemporary
            records.combine = options.combine
            records.includeUnavailable = options.includeUnavailable
            records.pageIndex = 0
            records.deselect()
        }
    }
}

struct PreferencesView: View {
    @ObservedObject var store: DesktopStore
    @ObservedObject var live: Live
    @AppStorage("desktop.hideMenuIcon") private var hidden = false
    @State private var detail: Detail?
    @State private var uninstall = false
    @State private var loginFailed = false
    @State private var keeper: Resident.Keeper = .works
    @State private var needsRepair = false
    @State private var didCheckRetention = false

    private enum Detail { case applications, websites, permissions, retention, about }

    init(store: DesktopStore) {
        self.store = store
        live = store.live
        _hidden = AppStorage(wrappedValue:false,"desktop.hideMenuIcon",store:store.defaults)
    }
    var body: some View {
        Group {
            switch detail {
            case .applications, .websites:
                ScopeEditor(live:live,sites:detail == .websites) { detail = nil }
            case .retention:
                RetentionEditor(live:live) { detail = nil }
            case .permissions:
                SettingsDetail(title:Words.permissions.permissions, close:{ detail = nil }) {
                    PermissionPanel(live:live)
                }
            case .about:
                SettingsDetail(title:Words.retention.about, close:{ detail = nil }) {
                    Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:64,height:64)
                    Text(Words.appMenu.macHistory).font(.title2.bold())
                    let info = Bundle.main.infoDictionary
                    Text((info?["CFBundleShortVersionString"] as? String ?? "—") + " (" + (info?["CFBundleVersion"] as? String ?? "—") + ")").foregroundStyle(.secondary)
                    if Resident.installed {
                        Button(Words.retention.uninstall + "…") { uninstall = true }
                    }
                    Button(L("退出电脑历史","Quit Mac History")) { live.quit() }
                }.sheet(isPresented:$uninstall) { UninstallSheet(live:live) }
            case nil: tabs
            }
        }
        .onAppear {
            guard !didCheckRetention else { return }
            didCheckRetention = true
            if live.holding && live.readable { detail = .retention }
        }
        .disabled(live.transferring)
    }

    private var tabs: some View {
        VStack(spacing:Look.section) {
            HStack(spacing:14) {
                ForEach(PrefTab.allCases,id:\.self) { tab in
                    PrefTabButton(tab:tab,selected:store.prefTab == tab) { store.prefTab = tab }
                }
            }
            ScrollView {
                VStack(alignment:.leading,spacing:Look.section) {
                    switch store.prefTab {
                    case .pages: general
                    case .recording: recording
                    case .ai: DesktopAISettings(live:live)
                    }
                }.frame(maxWidth:.infinity,alignment:.topLeading)
            }.id(store.prefTab).frame(height:SettingsSize.bodyHeight,alignment:.top)
            HStack {
                Spacer()
                Button(Words.common.done) { store.dialog = nil }.keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(width:SettingsSize.width)
        .background { Button("") { store.dialog = nil }.keyboardShortcut(.cancelAction).opacity(0) }
        .onAppear { keeper = live.keeper() }
        .onChange(of: live.outside) { keeper = live.keeper() }
    }

    private var general: some View {
        VStack(alignment:.leading,spacing:Look.section) {
            Box {
                SettingLine(title:Words.prefs.language) {
                    Picker(Words.prefs.language,selection:$store.language) {
                        ForEach(UILanguage.allCases,id:\.self) { language in Text(language.label).tag(language) }
                    }.labelsHidden().fixedSize()
                }
                Line()
                toggle(L("显示菜单栏图标","Show menu bar icon"),!hidden) { shown in
                    hidden = !shown
                    DesktopOptions.changed.send()
                }
            }
            DesktopPageOrder(store:store)
            Box { SettingRow(title:Words.retention.about) { detail = .about } }
        }
    }

    private func toggle(_ name:String,_ enabled:Bool,_ change:@escaping(Bool)->Void) -> some View {
        SettingLine(title:name) {
            Toggle(name,isOn:Binding(get:{enabled},set:change)).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
    /// What the two switches do not say by themselves.
    private var clipboardNote: String {
        live.clipboardEnabled ? L("在跳过的应用、网站或隐身窗口里复制也会记录。开启自动摘要后，这些内容也可能发给写摘要的 AI。","Copies from excluded apps, websites and private windows are recorded too. If you enable automatic summaries, these copies may also be sent to your summary provider.")
            : L("复制的内容如果显示在屏幕上，仍会随界面记下。","Copied text that shows on screen is still recorded with the window.")
    }

    @ViewBuilder private var recording: some View {
        if live.readable {
            VStack(alignment:.leading,spacing:Look.compact) {
                Box {
                    toggle(Words.prefs.computerActivity,live.computer) { value in
                        live.edit { $0.computer = value }
                    }
                    Line()
                    toggle(Words.common.clipboard,live.clipboardEnabled) { value in live.edit { $0.clipboard = value } }
                }
                Text(clipboardNote).font(Look.meta).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true).padding(.horizontal,Look.inset)
            }
            Box {
                SettingRow(title:live.everyApp ? L("跳过的应用","Excluded Apps") : L("只记录指定应用","Only Listed Apps"),
                           value:live.everyApp ? "\(live.excludedApps.count)" : "\(live.selectedApps.count)") { detail = .applications }
                Line()
                SettingRow(title:live.sites.onlyListed ? L("只记录指定网站","Only Listed Websites") : L("跳过的网站","Excluded Websites"),
                           value:"\(live.sites.onlyListed ? live.sites.include.count : live.sites.omit.count)") { detail = .websites }
                Line()
                SettingRow(title:Words.permissions.permissions, value:permissionTitle) { detail = .permissions }
            }
            Box {
                SettingRow(title:Words.prefs.keepRecordsFor, value:RetentionEditor.label(live.keepDays)) { detail = .retention }
                Line()
                SettingLine(title:L("清除最近的记录","Clear recent records")) {
                    Menu(L("选择…","Choose…")) {
                        ForEach([(L("10 分钟","10 minutes"),600.0),(L("1 小时","hour"),3600),(L("24 小时","24 hours"),86400)],id:\.1) { title, seconds in
                            Button(L("最近 \(title)…","Last \(title)…")) { live.clearRecent(title,seconds) }
                        }
                    }.fixedSize()
                }
            }
            Box {
                toggle(L("登录时启动","Open at login"), live.launch.on()) { loginFailed = !live.startAtLogin($0) }
                    .disabled(!Resident.installed)
                Line()
                AwayControl(store:store)
            }
            if keeper != .works || loginFailed {
                Label(keeper == .forbidden ? L("请在系统设置的「登录项」中允许后台运行。","Allow background activity in System Settings > Login Items.") : L("后台启动设置未生效。","Background startup settings couldn’t be applied."),systemImage:"exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            }
            if live.keepsStatistics?.isStuck == true {
                Text(L("统计尚未存好，到期记录暂时保留。","Expired records will be kept until statistics are saved.")).foregroundStyle(.orange)
            }
        } else {
            Text(L("无法读取记录范围。恢复前保持停止记录。","Recording is stopped because your settings could not be read."))
            Button(L("重新设置记录范围…","Reset recording scope…")) { needsRepair = true }
                .alert(L("重设记录范围？","Reset recording scope?"),isPresented:$needsRepair) {
                    Button(L("重设","Reset")) {
                        live.edit { next in
                            next.computer = false
                            next.clipboard = false
                            next.everyApp = true
                            next.sites = DailySites()
                            next.keepDays = nil
                        }
                    }
                    Button(Words.common.cancel,role:.cancel) {}
                } message: {
                    Text(L("将覆盖无法读取的设置。电脑操作与剪贴板保持关闭，原始记录永久保留。请核对跳过名单后再开启。","Replaces the unreadable settings. Both recording switches stay off and existing records are kept. Check exclusions before turning recording on."))
                }
        }
        if !live.updateMessage.isEmpty {
            Text(live.updateMessage).foregroundStyle(live.updateFailed ? Color.orange : .secondary).onDisappear { live.messageSeen() }
        }
    }
    private var permissionTitle:String {
        let p = live.access.read(true)
        return p.accessibilityTrusted && p.inputMonitoring == true ? L("已开启","On") : L("未全部开启","Incomplete")
    }
}

/// A row with its control at the end.
struct SettingLine<Control:View>:View {
    let title:String
    @ViewBuilder let control:Control
    var body: some View {
        HStack(spacing:8) {
            Text(title).fixedSize()
            Spacer(minLength:4)
            control
        }.padding(.horizontal,Look.inset).frame(minHeight:SettingsSize.row)
    }
}

private struct PrefTabButton: View {
    let tab: PrefTab, selected: Bool, action: () -> Void
    private var symbol: String {
        switch tab {
        case .pages: return "gearshape"
        case .recording: return "record.circle"
        case .ai: return "sparkles"
        }
    }
    var body: some View {
        Hover { over in
            Button(action:action) {
                VStack(spacing:4) {
                    Image(systemName:symbol).font(.system(size:17)).frame(height:20).accessibilityHidden(true)
                    Text(tab.label).font(.callout)
                }.foregroundStyle(selected ? Color.accentColor : .secondary)
                    .frame(width:74,height:50).contentShape(Rectangle())
                    .background(Color.primary.opacity(selected ? 0.07 : over ? 0.035 : 0),in:RoundedRectangle(cornerRadius:9))
            }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

/// A page behind one of the rows. It leads back, or saves and leads back.
struct SettingsDetail<Content:View>: View {
    let title: String
    let close: () -> Void
    var save: (() -> Void)? = nil
    var disabled = false
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment:.leading, spacing: Look.section) {
            ZStack {
                Text(title).font(.headline)
                HStack {
                    if save != nil { Button(Words.common.cancel,action:close).keyboardShortcut(.cancelAction) }
                    else {
                        Button(action:close) { Label(Words.common.back,systemImage:"chevron.left").labelStyle(.titleAndIcon) }.keyboardShortcut(.cancelAction)
                    }
                    Spacer()
                    if let save { Button(Words.retention.save,action:save).keyboardShortcut(.defaultAction).disabled(disabled) }
                }
            }.frame(height:24)
            ScrollView {
                VStack(spacing:Look.section) { content }
                    .frame(maxWidth:.infinity).padding(2)
            }.frame(height:SettingsSize.bodyHeight + 62,alignment:.top)
        }.padding(18).frame(width:SettingsSize.width)
    }
}
