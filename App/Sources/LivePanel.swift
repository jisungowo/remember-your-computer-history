import SwiftUI

struct MainPanel: View {
    static let size = NSSize(width: 564, height: 674)
    @ObservedObject var live: Live
    @State private var editingSites = false

    var body: some View {
        if !Live.tools {
            DailyPanel(live: live)
        } else {
            VStack(alignment: .leading, spacing: 15) {
                HStack(spacing: 12) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("电脑历史").font(.title2.bold())
                        Text("本机记录 · " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版")).foregroundStyle(.secondary)
                    }
                }
                Divider()
                HStack {
                    Text("记录范围").font(.headline)
                    Spacer()
                    Button("工作应用", action: live.selectDaily)
                    Button("选择应用…", systemImage: "app.dashed", action: live.choose)
                }.disabled(live.active)
                VStack(alignment: .leading, spacing: 6) {
                    Text(live.label).fontWeight(.medium)
                    if live.daily {
                        HStack {
                            Button(live.sites.active ? "网站规则已启用" : "网站范围…") { editingSites = true }
                                .disabled(live.active)
                        }.sheet(isPresented: $editingSites) { WebsiteRulesSheet(live: live) }
                    } else if let id = live.identifier { Text(verbatim: id).foregroundStyle(.secondary) }
                    HStack(spacing: 14) {
                        Toggle("电脑操作", isOn: $live.computer)
                        if live.daily { Toggle("剪贴板 (\(live.clipCount))", isOn: $live.clipboardEnabled) }
                    }.disabled(live.active || (!live.daily && live.target == nil))
                    if live.daily && live.computer {
                        HStack {
                            Text(live.commandLabel).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if live.keyboardStatus == .inputMonitoringDenied {
                                Button("系统设置", action: live.requestKeyboard)
                            }
                        }
                    }
                    Text(live.daily ? "仅所选应用。记录明文保存在本机，可能含敏感内容。密码框不记，但终端里输入的口令可能被记下。" :
                         "范围包含所选应用的所有实例。窗口标题、网址和可见正文可能含敏感信息，明文保存在本机。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Circle().fill(live.phase == .recording ? Color.red : .secondary).frame(width: 9, height: 9)
                    Text(live.phase.rawValue).bold()
                    if live.active { Text("\(live.count) 条").monospacedDigit() }
                    Spacer()
                    if live.active {
                        if live.phase == .paused {
                            Button("继续", systemImage: "play.fill", action: live.resume)
                        } else { Button("暂停", systemImage: "pause.fill", action: { live.pause() }) }
                        Button("停止", systemImage: "stop.fill", action: live.stop).buttonStyle(.borderedProminent)
                    } else {
                        Button("开始记录", systemImage: "record.circle") {
                            if live.daily { live.begin() } else { live.start() }
                            live.requestAccess()
                        }
                            .buttonStyle(.borderedProminent).disabled(live.identifier == nil || live.loading)
                    }
                }.controlSize(.large)
                if !live.updateMessage.isEmpty {
                    HStack {
                        Text(live.updateMessage).font(.callout).fixedSize(horizontal: false, vertical: true)
                        if live.needsAccessibility && !live.active {
                            Button("检查辅助功能", action: live.requestPermission)
                        }
                    }
                }
                if !live.note.isEmpty {
                    HStack {
                        Text(live.note).font(.callout).foregroundStyle(.secondary)
                        if live.daily && live.needsAccessibility {
                            Button("检查辅助功能", action: live.requestPermission)
                        }
                    }
                }
                Divider()
                RunHistory(live: live)
                Divider()
                HStack {
                    Text(live.daily ? "打开即记录，关窗仍运行 · 点菜单栏管理" : "关窗即停止 · 重启后不自动记录").foregroundStyle(.secondary)
                    Spacer()
                    Button("退出") { NSApp.terminate(nil) }.keyboardShortcut("q")
                }
            }.disabled(live.transferring).padding(20).frame(width: 564, height: 674)
                .background(Color(nsColor: .windowBackgroundColor))
        }
    }
}

/// Finished sessions stay readable while the recorder is running.
struct RunHistory: View {
    @ObservedObject var live: Live

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !live.readNote.isEmpty { Text(live.readNote).font(.callout).foregroundStyle(.secondary) }
            HStack {
                Text(live.opened == nil ? "最近会话" : "本段记录").font(.headline)
                Spacer()
                if live.opened != nil { Button("返回会话", systemImage: "list.bullet", action: live.clear) }
            }
            if live.loading {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if live.opened != nil {
                HStack {
                    TextField("搜索窗口标题、网址、界面文字、键入或剪贴板", text: $live.query).textFieldStyle(.roundedBorder)
                    if live.clicks > 0 {
                        Toggle("仅看点击（\(live.clicks)）", isOn: $live.clicksOnly).toggleStyle(.button)
                    }
                }
                let results = live.matches
                if live.found != nil { Text("匹配 \(results.count) 条").font(.callout).foregroundStyle(.secondary) }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 9) {
                        if live.rows.isEmpty { Text("只有会话标记，未见所选应用的记录。") }
                        else if results.isEmpty { Text("没有匹配的记录。") }
                        ForEach(results) { entry in
                            HStack {
                                Text(entry.time).monospacedDigit().foregroundStyle(.secondary)
                                Text(entry.kind).foregroundStyle(.tint)
                                if !entry.targetName.isEmpty { Text(verbatim: entry.targetName).lineLimit(1) }
                                Text(verbatim: entry.title).bold().lineLimit(2)
                            }
                            if !entry.address.isEmpty {
                                Text(verbatim: entry.address).font(.callout).textSelection(.enabled)
                                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                            if entry.incomplete {
                                Text("这一行的整个界面还原不了，只有本行自己的内容。").font(.caption).foregroundStyle(.orange)
                            }
                            if let match = live.found?[entry.id] {
                                Text(match.label).font(.caption).foregroundStyle(.secondary)
                                Text(verbatim: match.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                            if !entry.body.isEmpty && (!live.query.isEmpty || entry.body.utf8.count > 4096) {
                                DisclosureGroup("查看本行原始记录") {
                                    Text(verbatim: entry.body).font(.callout).textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            } else if !entry.body.isEmpty {
                                Text(verbatim: entry.body).font(.callout).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Divider()
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.id(live.clicksOnly)
            } else if live.runs.isEmpty {
                ContentUnavailableView("暂无记录", systemImage: "clock")
            } else {
                ScrollView {
                    LazyVStack {
                        ForEach(live.runs) { run in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(verbatim: run.label).bold()
                                    if run.previousRunID != nil {
                                        Text("更新后接续 · " + (run.appVersion ?? "")).font(.caption)
                                    }
                                    Text(run.started, format: .dateTime.year().month().day().hour().minute().second())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if run.id == live.current {
                                    Text("正在写入").foregroundStyle(.secondary)
                                } else {
                                    Button("打开记录", systemImage: "doc.text.magnifyingglass") { live.open(run) }
                                        .disabled(live.active && !live.daily)
                                }
                            }.padding(.vertical, 5)
                            Divider()
                        }
                    }
                }
            }
        }
    }
}

struct WebsiteRulesSheet: View {
    @ObservedObject var live: Live
    @Environment(\.dismiss) private var dismiss
    @State private var sites: DailySites
    @State private var failed = false
    private let before: DailySites

    init(live: Live) {
        self.live = live
        before = live.sites
        _sites = State(initialValue: live.sites)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("网站范围").font(.title2.bold())
            Text("适用于所选应用中能识别的网址，包含子域名。排除项优先。")
            Toggle("只记录指定网站", isOn: $sites.onlyListed)
            if sites.onlyListed {
                TextField("允许的域名，如 example.com", text: $sites.allowed, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...3)
            }
            Text("排除的网站").font(.headline)
            TextField("留空表示不排除，多个域名用逗号或空格分隔", text: $sites.excluded, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...3)
            if let error = sites.problem(after: before) {
                Text(error).foregroundStyle(.red)
            } else if sites.active {
                Text("读不到网址的网页，网站规则管不到，照应用的规则记录。网站规则也不作用于剪贴板，在这些网站里复制的内容照常记录；不想记就关掉“剪贴板”。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if failed { Text(live.updateMessage).foregroundStyle(.orange) }
            HStack {
                Button("清空规则") { sites = DailySites() }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("应用") {
                    guard live.daily, sites.problem(after: before) == nil else { return }
                    if live.edit({ $0.sites = $0.sites.taking(from: before, to: sites) }) { dismiss() } else { failed = true }
                }.keyboardShortcut(.defaultAction).disabled(sites.problem(after: before) != nil)
            }
        }.padding(24).frame(width: 455)
    }
}
