import AppKit
import Darwin

/// Takes the app away and everything it put elsewhere, in the reverse order of
/// what depends on it. Records, summaries and settings stay unless the user
/// wants them gone as well. What stays is said, whether it was meant to or not.
@MainActor
struct Uninstaller {
    let place: InstallPlace
    let agents: Agents?
    /// Ends the running app. False if it is still there.
    var quit: () -> Bool
    /// Forgets who was chosen to write summaries, and with the records the language as well.
    var forget: (_ withRecords: Bool) -> Void = { _ in }
    /// Takes the keys of the user out of the keychain. False if one stays.
    var dropKeys: () -> Bool = { true }
    /// Whether launchd still has the keeper.
    var registered: () -> Bool = { false }

    static func real(quit: (() -> Bool)? = nil) -> Uninstaller {
        let place = InstallPlace.real
        return Uninstaller(place: place, agents: Agents.of(place.app), quit: quit ?? { Self.end(place) }, forget: { Resident.forgetChoices(all: $0) }, dropKeys: { Keys.own.removeAll() }, registered: { Resident.registered })
    }

    private static func end(_ place: InstallPlace) -> Bool {
        let program = Installer.plain(InstallPlace.program(place.app).path)
        func open() -> [Int32] { Installer.processes().filter { $0.value.program == program }.map(\.key) }
        for pid in open() { NSRunningApplication(processIdentifier: pid)?.terminate() }
        for _ in 0..<100 { if open().isEmpty { return true }; usleep(200_000) }
        return false
    }

    // MARK: What there is

    struct Stock: Sendable {
        let sessions: [String], rows: Int, summaries: Int, unread: Int
        var prompts = 0
        var promptMark = ""
    }
    private var resources: URL { place.data.appendingPathComponent("Memory/resources") }
    func records() -> Stock { Self.stock(place) }
    /// Looks at all of the records, which takes a moment.
    nonisolated static func stock(_ place: InstallPlace) -> Stock {
        let resources = place.data.appendingPathComponent("Memory/resources"), astray = DataFolder.astray(in: place.base)
        // What is behind a link is not looked at.
        if astray.contains(where: { $0.lastPathComponent == DataFolder.name }) { return Stock(sessions: [], rows: 0, summaries: 0, unread: 1, promptMark: "unreadable") }
        let all = Erase.run(place.records, Erase.everything, apply: false)
        let sessions = ((try? FileManager.default.contentsOfDirectory(atPath: place.records.path)) ?? []).filter { UUID(uuidString: $0) != nil }.sorted()
        let saved = try? SavedPrompt.snapshot(in: place.data)
        return Stock(sessions: sessions, rows: all.rows, summaries: SummaryFile.list(resources).count, unread: all.left.count + astray.count,
                     prompts: saved?.prompts.count ?? 0, promptMark: saved?.mark ?? "unreadable")
    }
    /// Shows that somebody has seen what would go. Another session makes another one.
    static func code(_ records: Stock) -> String { String(Records.digest(Data((records.sessions + ["\(records.summaries)", records.promptMark]).joined(separator: " ").utf8)).prefix(8)) }

    private func counted(_ records: Stock) -> String {
        let count = records.promptMark == "unreadable" ? "（无法读取）" : " \(records.prompts) 条"
        return "原始记录 \(records.rows) 条、摘要 \(records.summaries) 份、统计、设置（含界面偏好）和「我的提示词」\(count)，在 \(place.data.path)"
    }
    /// What happens to the records if they go as well.
    func loss(_ records: Stock) -> String {
        "\(counted(records))。删了就找不回来。从现在到应用退出之间新记下的也一起删" + (records.unread > 0 ? "；另有 \(records.unread) 处读不出来，没有算在条数里，也会去删，删不掉的会列出来" : "")
    }
    func plan(_ records: Stock, deleting: Bool = false) -> String {
        let connected = agents.map { agents in agents.found.filter(agents.connected).map(\.name) } ?? []
        return """
        会去掉：
        - 应用 \(place.app.path) 和换下来的旧版本；
        - 登录后自动启动和意外退出后的自动恢复；
        - 写摘要用的模型服务的密钥，如果填过；
        - 给 AI 加的技能和 MCP 登记\(connected.isEmpty ? "（现在一个都没接）" : "：" + connected.joined(separator: "、"))；
        - 应用在全局说明里加的提示\(deleting ? "；\n- " + loss(records) : "")。
        会留下：\(deleting ? "" : "\n- " + counted(records) + (records.unread > 0 ? "（另有 \(records.unread) 处读不出来，没有算在条数里）" : "") + "；")
        - 你在助手配置里自己写的内容，你改过的技能和登记，以及不能确定是这个应用放的东西。
        """
    }

    // MARK: Doing it

    /// `gone`: the app itself. `left`: what is still there although it should
    /// not be. `said`: where the rest is.
    struct Result { let gone: Bool, left: [String], said: [String] }

    private func type(_ file: URL) -> mode_t? {
        var info = stat()
        return lstat(file.path, &info) == 0 ? info.st_mode & S_IFMT : nil
    }
    private func names(_ folder: URL) -> [String] {
        Records.isFolder(folder) ? ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() : []
    }

    func run(withRecords: Bool) -> Result? {
        let files = FileManager.default
        var left = [String](), said = [String]()
        /// Only what is what it should be. A link or something else of that name is somebody else's.
        func remove(_ file: URL, _ expected: mode_t = S_IFREG, _ ours: Bool = true) {
            guard let found = type(file) else { return }
            if found != expected || !ours || (try? files.removeItem(at: file)) == nil { left.append(file.path) }
        }
        /// Copies of the app that updates have put aside.
        func removeApp(_ app: URL) {
            guard let found = type(app) else { return }
            // Out of its place first, so that it is either whole or gone.
            let aside = app.deletingLastPathComponent().appendingPathComponent(".ch-swap-\(UUID().uuidString).app")
            guard found == S_IFDIR, (try? Installer(place).version(app)) != nil, rename(app.path, aside.path) == 0 else { left.append(app.path); return }
            remove(aside, S_IFDIR)
        }
        // Otherwise it opens the app again.
        let keeper = Resident.withdraw(place)
        guard quit() else {
            keeper?()
            return nil
        }
        // A move that was broken off is finished first, so that all of it is in one place.
        if withRecords, Records.isFolder(place.base) {
            let moved = DataFolder.astray(in: place.base).contains { $0.lastPathComponent == DataFolder.name } ? false : DataFolder.move(in: place.base)
            let astray = DataFolder.astray(in: place.base)
            guard moved, astray.isEmpty else {
                keeper?()
                return Result(gone: false, left: (astray.isEmpty ? [place.records] : astray).map(\.path), said: ["记录不在一处，或者那里不是这个应用的文件夹，不能确定该删哪些，所以什么都没有删，也没有卸载。请看一下上面列出的位置，或者选择留下记录再卸载。"])
            }
        }
        let data = place.data, records = data.appendingPathComponent("Records")
        // What a link leads to is not looked into.
        let own = Records.isFolder(place.base), memory = data.appendingPathComponent("Memory")
        if let agents {
            left += agents.disconnect(Agent.allCases).left
            if own { agents.forget() }
        }
        forget(withRecords)
        if !dropKeys() { left.append("钥匙串里的“\(Keys.label)”") }
        let all = self.records()
        for folder in [place.base, place.updates] + (withRecords ? [memory, resources, records] : []) {
            if let found = type(folder), found != S_IFDIR, folder == place.base || own { left.append(folder.path) }
        }
        if withRecords, own, Records.isFolder(records) {
            left += Erase.run(records, Erase.everything, apply: true).left.map { records.path + "/" + $0.place + "（" + Self.why($0.reason) + "）" }
            for name in [DailyPreferences.filename, Erased.file, "paused", Live.hold, ".DS_Store"] { remove(records.appendingPathComponent(name)) }
        }
        if withRecords, own, Records.isFolder(memory) {
            if Records.isFolder(resources) {
                for file in SummaryFile.list(resources) { remove(file.url) }
                remove(resources.appendingPathComponent(".DS_Store"))
            }
            for name in ["log.jsonl", "since", Summaries.leftOutFile, ".DS_Store"] { remove(memory.appendingPathComponent(name)) }
            // Copies of segments, for a request that was broken off.
            let request = memory.appendingPathComponent("request")
            for session in names(request) where UUID(uuidString: session) != nil {
                let folder = request.appendingPathComponent(session), segments = folder.appendingPathComponent("segments")
                if Records.isFolder(folder) {
                    for segment in names(segments).map(segments.appendingPathComponent) where Records.isFolder(segment) {
                        remove(segment.appendingPathComponent("events.jsonl"))
                        rmdir(segment.path)
                    }
                }
                if Records.isFolder(folder) { remove(folder.appendingPathComponent("clipboard.jsonl")) }
                for folder in [segments, folder] { rmdir(folder.path) }
            }
            for folder in [request, resources, memory] { rmdir(folder.path) }
        }
        let figures = data.appendingPathComponent("Statistics")
        if withRecords, own, Records.isFolder(figures) {
            for file in StatisticsStore(folder: figures).files + [Statistics.ruleFile, ".DS_Store"].map(figures.appendingPathComponent) { remove(file) }
            rmdir(figures.path)
        }
        if withRecords, own {
            rmdir(records.path)
            // Whatever else is in there is named, but once.
            let folders = [records] + (Records.isFolder(memory) ? [memory, resources] : [])
            for file in folders.flatMap({ folder in names(folder).map(folder.appendingPathComponent) }) where file.path != resources.path || type(file) != S_IFDIR {
                if !left.contains(where: { $0.hasPrefix(file.path) }) { left.append(file.path) }
            }
        }
        if own {
            remove(place.base.appendingPathComponent("control.sock"), S_IFSOCK)
            remove(FirstLaunch.file(in: place.base), S_IFREG, FirstLaunch.pending(in: place.base))
            if withRecords { remove(data.appendingPathComponent(SavedPrompt.filename), S_IFREG, all.promptMark != "unreadable") }
            for name in names(place.updates) {
                let file = place.updates.appendingPathComponent(name)
                if name == "install.lock" || (name.hasSuffix(".json") && UUID(uuidString: String(name.dropLast(5))) != nil) { remove(file) }
                if UUID(uuidString: name) != nil, Records.isFolder(file) {
                    removeApp(file.appendingPathComponent("Previous.app"))
                    rmdir(file.path)
                }
            }
            rmdir(place.updates.path)
            if withRecords { remove(data.appendingPathComponent(".DS_Store")); rmdir(data.path) }
            let known = ["Records", "Memory", "Signing", DataFolder.name, ".DS_Store", "control.sock"] + (withRecords ? [] : ["Statistics", SavedPrompt.filename])
            left += Set([place.base, data]).sorted { $0.path < $1.path }.flatMap { folder in names(folder).filter { !known.contains($0) }.map { folder.path + "/" + $0 } }.filter { file in !left.contains { $0.hasPrefix(file) } }
        }
        removeApp(place.app)
        if type(place.launchAgent) != nil { left.append(place.launchAgent.path) }
        if registered() { left.append("登录后自动启动的登记 \(Resident.label)，重新登录以后再看一次") }
        let gone = type(place.app) == nil
        if !withRecords {
            said.append("留下了\(counted(all))。")
        } else if type(records) == nil, type(memory) == nil, type(figures) == nil, type(data.appendingPathComponent(SavedPrompt.filename)) == nil {
            said.append("原始记录、摘要、统计、设置和「我的提示词」都删了。")
        } else { said.append("原始记录、摘要、统计、设置和「我的提示词」里，除了上面列出来的都删了。") }
        if files.fileExists(atPath: Signing(place: place).pin.path) {
            said.append("留下了这台 Mac 的签名身份，重新装上时通常可以沿用未撤销的权限。不想留就删掉钥匙串里的“\(Signing.label)”和 \(Signing(place: place).pin.deletingLastPathComponent().path)。")
        }
        said.append("系统设置 › 隐私与安全性里，“辅助功能”和“输入监控”名单中的 Mac History 要你自己去掉。已经开着的 AI 对话，重开以后才不再有这些工具。")
        return Result(gone: gone, left: left, said: said)
    }

    private static func why(_ reason: Erase.Left.Reason) -> String {
        switch reason {
        case .notRemoved: return "没能删掉"
        case .unreadable: return "读不了"
        case .unknownTime: return "时间不明"
        case .foreign: return "不是这个应用写的"
        }
    }

    static func told(_ result: Result?) -> String {
        guard let result else { return "没有卸载：电脑历史没有退出。请先在菜单栏图标里点“退出”，再试一次。" }
        let head = result.left.isEmpty && result.gone ? "已经卸载。" : (result.gone ? "应用已经卸载，" : "没有卸载完，应用还在。") + "下面这些没有动，或者没能去掉：\n" + result.left.map { "- " + $0 }.joined(separator: "\n")
        return head + "\n" + result.said.joined(separator: "\n")
    }

    // MARK: The command

    static func command(_ arguments: [String]) -> Int32 {
        var rest = arguments[...], uninstaller = Uninstaller.real(), yes = false, code: String?
        while let word = rest.popFirst() {
            switch word {
            case "--yes": yes = true
            case "--delete-records": code = rest.popFirst() ?? ""
            case "--in":
                guard let path = rest.popFirst(), let place = InstallPlace(synthetic: path) else { print("--in 只供检查使用。"); return 2 }
                uninstaller = Uninstaller(place: place, agents: nil, quit: { true })
            default:
                print("用法：--uninstall [--yes] [--delete-records 代号]")
                return 2
            }
        }
        guard FileManager.default.fileExists(atPath: uninstaller.place.app.path) else { print("\(uninstaller.place.app.path) 不在，没有可卸载的。"); return 1 }
        let records = uninstaller.records(), own = Self.code(records), asks = isatty(0) != 0 && isatty(1) != 0
        print(uninstaller.plan(records, deleting: code != nil))
        if let code, code != own {
            print("没有改动。代号对不上：先看上面会删什么，再写 --delete-records \(own)。")
            return 1
        }
        var gone = code != nil
        if !yes {
            guard asks else {
                print("""
                没有改动。如果你是替用户卸载的 AI，先把上面这些告诉用户，用户同意后再运行，后面加 --yes。
                \(gone ? "" : "记录默认留下。用户明确要一起永久删除时，再加 --delete-records \(own)，会删掉\(uninstaller.loss(records))。")
                """)
                return 3
            }
            print("卸载吗？[y/N] ", terminator: "")
            guard ["y", "yes", "是", "好"].contains((readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()) else { print("没有改动。"); return 1 }
            if !gone {
                print("记录默认留下。也可以一起永久删除：\(uninstaller.loss(records))。\n要一起删就输入“删除”，留着就直接按回车：", terminator: "")
                gone = readLine()?.trimmingCharacters(in: .whitespaces) == "删除"
            }
        }
        let result = uninstaller.run(withRecords: gone)
        print(told(result))
        return result.map { $0.gone && $0.left.isEmpty ? 0 : 1 } ?? 1
    }
}
