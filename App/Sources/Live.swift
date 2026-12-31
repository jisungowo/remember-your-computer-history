import AppKit
import Combine
import ApplicationServices
import IOKit.hid
import RecorderCapture
import RecorderStore
import SwiftUI
import UniformTypeIdentifiers

/// One row in the window, read and found as everywhere else.
struct LiveRow: Identifiable, Sendable {
    struct Excerpt: Equatable, Sendable {
        let field, text: String
        private static let names = ["title": "窗口标题", "url": "网址", "screen": "界面", "selected": "选中的文字", "selected_items": "选中的项", "input": "键入", "editor": "输入框",
                                    "clipboard": "剪贴板", "button": "按钮", "command": "快捷键"]
        var label: String { Self.names[field] ?? "本行" }
    }
    let id: String
    let time, kind, title, address, body, targetName: String
    let isClick, incomplete: Bool

    private static let names = ["window.changed": "窗口切换", "local.interface_snapshot": "界面快照",
                                "local.editor_snapshot": "编辑框快照", "local.editor_value": "编辑内容变化",
                                "local.editor_value_changed": "编辑内容变化", "local.editor_edit": "编辑变化",
                                "local.selection_changed": "选区内容变化", "keyboard.shortcut": "快捷键",
                                "keyboard.submit": "回车提交动作", "keyboard.text_input": "键入文字",
                                "mouse.click": "点击", "mouse.drag": "拖动", "mouse.context_menu": "右键菜单",
                                "mouse.scroll": "滚动", "selection.changed": "选区变化", "app.activated": "切入应用",
                                "app.deactivated": "切出应用", "local.front_ended": "离开窗口", "local.interface_returned": "界面回到之前", "clipboard.text": "剪贴板",
                                "clipboard.files": "剪贴板里的文件", "clipboard.other": "剪贴板", "clipboard.empty": "剪贴板被清空"]

    init?(_ hit: Query.Hit, _ line: Data, id: String, lost: Bool) {
        guard let row = Record(line, seen: hit.seen) else { return nil }
        (self.id, incomplete) = (id, lost)
        time = Limits.date(hit.seen.from).formatted(date: .omitted, time: .standard)
        kind = Self.names[row.kind] ?? row.kind
        isClick = row.action == "click"
        // As they are given out.
        let texts = Dictionary(row.texts.map { ($0.name, Redaction.clean($0.text)) }, uniquingKeysWith: { first, _ in first })
        title = texts["title"] ?? ""
        address = texts["url"] ?? ""
        targetName = [texts["command"] ?? "", Redaction.clean(row.target),
                      row.direction.map { ["up": "向上", "down": "向下", "left": "向左", "right": "向右"][$0] ?? $0 } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        let text = ["clipboard", "screen", "editor", "edit", "selected", "selected_items", "input"].lazy.compactMap { texts[$0] }.first ?? ""
        let part = ["diffFromPrevious", "rowEdits"].contains((row.body["ax"] as? [String: Any])?["mode"] as? String) && texts["screen"] != nil
        body = (part ? "界面变化\n" : "") + text
    }
}

@MainActor
final class Live: ObservableObject {
    /// The single-application developer panel, opened with --tools.
    static let tools = CommandLine.arguments.contains("--tools")
    struct Run: Codable, Identifiable, Equatable {
        let id: UUID
        let started: Date
        let label, bundle: String
        let content, actions: Bool
        var appVersion: String? = nil
        var appBuild: Int? = nil
        var previousRunID: UUID? = nil
        var updateBreakSeconds: Double? = nil
        var mvp: Bool? = nil
        var scope: [String]? = nil
        var excludedApps: [String]? = nil
        var textClipboard: Bool? = nil
        var keyboardCommands: Bool? = nil
        var keyboardText: Bool? = nil
        var allowedDomains: [String]? = nil
        var excludedDomains: [String]? = nil
    }
    enum Phase: String { case idle = "未记录", recording = "记录中", paused = "已暂停", stopping = "收尾中" }
    var canQuit: () -> Bool = { true }
    /// What an open window has to read again, and nothing else.
    enum Changed {
        /// Records of this time are gone, and must not be shown any longer.
        case records(Erase.Span)
        case statistics
    }
    let desktopDataChanged = PassthroughSubject<Changed,Never>()
    /// Everything of this app, and in it the records.
    let base: URL
    private(set) var root: URL
    @Published private(set) var transferring = false
    /// What was done, or why it was not. Only the second is a warning.
    @Published private(set) var updateMessage = ""
    @Published private(set) var updateFailed = false
    private func say(_ text: String, failed: Bool = false) { (updateMessage, updateFailed) = (text, failed) }
    /// What went well needs no answer. What did not stays until it is settled.
    func messageSeen() { if !updateFailed { updateMessage = "" } }
    @Published private(set) var daily = false
    /// The two groups that can be switched, see `DailyPreferences`.
    @Published var computer = false
    @Published var clipboardEnabled = false
    @Published var sites = DailySites()
    @Published private(set) var keyboardStatus: KeyboardStatus = .off
    @Published private(set) var needsAccessibility = false
    @Published var selectedApps = Set<String>() { didSet { unreadable = false } }
    /// The saved scope could not be read. Nothing starts until it is set again.
    private var unreadable = false
    @Published var everyApp = true
    @Published var excludedApps = Set(DailyScope.protected.keys)
    /// See `DailyPreferences`.
    @Published private(set) var keepDays: Int?
    private(set) var expiry: Timer?
    /// A time that was set before the app was taken away and installed again.
    /// Records that were kept then do not go by it until the user says so.
    nonisolated static let hold = "expiry-on-hold"
    private var holdFile: URL { root.appendingPathComponent(Self.hold) }
    /// While it is there, nothing goes by age, however little is known yet.
    private func keptStatistics(before time: Date, now: Date) -> Bool {
        if let keepsStatistics {
            if !keepsStatistics.isDone(before: Limits.micros(time)) { keepsStatistics.tick() }
            return keepsStatistics.isDone(before: Limits.micros(time))
        }
        let store = StatisticsStore(folder: statistics)
        return (try? Statistics.keep(root, store, Statistics.pending(root, store, .min / 4 ..< Limits.micros(time) + StatisticsStore.quarter, now: Limits.micros(now)))) != nil
    }

    var holding: Bool { FileManager.default.fileExists(atPath: holdFile.path) }
    /// How many records wait for that word, once they are counted.
    @Published private(set) var heldBack: Int?
    /// Some of them could not be counted.
    @Published private(set) var heldUnclear = false
    private var expired: Date?
    /// The last deletion that left something, for the full list of it.
    private(set) var unfinished: Erase.Result?
    /// What an Agent was told and the user can still agree to, see `answer`.
    let previews = Previews()
    /// What was asked for from outside, and how it went.
    let requests = Control.Log()
    enum Matter { case pause, settings, records }
    private func changed(_ matter: Matter) {
        let methods: Set<String>
        switch matter {
        case .pause: methods = ["pause", "resume"]
        // What going on would record goes by them.
        case .settings: methods = ["pause", "resume", "update_settings"]
        // How many would go is told with a number of days.
        case .records: methods = ["delete_records", "update_settings"]
        }
        previews.drop(methods)
    }
    /// Goes up when something changed that this object does not hold itself:
    /// starting at login, or an AI that was connected.
    @Published private(set) var outside = 0
    func changedOutside() {
        changed(.settings)
        outside += 1
    }
    /// Whether it comes back after an unexpected end. Only the checks put something else here.
    var keeper: () -> Resident.Keeper = { Resident.keeper }
    /// Whether it starts at login. Only the checks put something else here.
    var launch: (on: () -> Bool, set: (Bool) -> Bool) = ({ Resident.enabled }, { Resident.set($0); return Resident.enabled == $0 })
    /// For the window and an Agent alike. False if it stayed as it was.
    func startAtLogin(_ on: Bool) -> Bool {
        defer { changedOutside() }
        return launch.on() == on || launch.set(on)
    }
    /// For the window and an Agent alike. Every figure not kept yet goes by it.
    func setAway(minutes: Int) throws {
        try Statistics.set(AwayRule(minutes: minutes), statistics)
        changedOutside()
        desktopDataChanged.send(.statistics)
    }
    var readable: Bool { !unreadable }
    /// The AIs that may look things up. Only the checks put others here.
    var agents: () -> Agents? = { Agents.installed }
    /// End of a pause with a time limit.
    @Published private(set) var pauseEnd: PauseEnd?
    var resumeAt: Date? { pauseEnd?.date }
    /// Only the checks put another one here.
    var clock = PauseEnd.Clock()
    /// What the user last chose, to pause or to go on, would be forgotten by a restart.
    @Published private(set) var forgetful = false
    /// The session being written. Every other one can be read meanwhile.
    @Published private(set) var current: UUID?
    @Published private(set) var readNote = ""
    @Published private(set) var clipCount = 0
    @Published private(set) var limited = false
    /// What should be recorded and is not, in a word for the menu bar.
    @Published private(set) var trouble = ""
    private var statusFile: DailyStatus?
    /// Where the statistics are, next to the summaries.
    var statistics: URL { root.deletingLastPathComponent().appendingPathComponent("Statistics") }
    /// What the window shows of them.
    lazy var panel = StatisticsPanel(live: root, folder: statistics)
    /// Keeps them while the app runs. Set by the installed app only.
    var keepsStatistics: StatisticsKeeper? { didSet { keepsStatistics?.allowed = { [weak self] in self?.active == true } } }
    /// Set by the installed app only. Development copies never send anything.
    var summaries: Summaries? {
        // Without a session this one does not hold the records, and another copy of the app may.
        didSet {
            summaries?.held = { [weak self] in self.map { $0.pausedByUser || !$0.active } ?? true }
            summaries?.away = { [weak self] in self?.active != true }
        }
    }
    /// A pause for sleep, a dark display or another user ends by itself.
    var pausedByUser: Bool { phase == .paused && !autoResume }
    private var autoResume = false
    /// A daily recorder stays on until the app quits. A session that ended
    /// for another reason is retried, less and less often.
    private var wanted = false
    private var retry: Timer?
    private var retryAfter = 30.0
    @Published var target: URL?
    @Published private(set) var phase = Phase.idle
    @Published private(set) var note = ""
    @Published private(set) var runs = [Run]()
    @Published private(set) var count = 0
    @Published private(set) var rows = [LiveRow]()
    @Published private(set) var opened: UUID?
    @Published private(set) var loading = false
    @Published var query = "" { didSet { if query != oldValue { search() } } }
    /// Where the text is, by row. Nil while nothing is looked for.
    @Published private(set) var found: [String: LiveRow.Excerpt]?
    private var searching: Task<Void, Never>?
    @Published var clicksOnly = false
    var clicks: Int { rows.lazy.filter(\.isClick).count }
    var matches: [LiveRow] {
        rows.filter { (!clicksOnly || $0.isClick) && (found == nil || found?[$0.id] != nil) }
    }
    /// What the system allows, and how it is asked for more. Only the checks
    /// put something else here.
    struct Access {
        var source = CaptureSource.system
        var read: (_ keys: Bool) -> CapturePermissions = { CapturePermissions.current(includingKeyboard: $0) }
        var askForInterface: () -> Void = { _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) }
        // Not CGRequestListenEventAccess, which asks the system only once in the
        // life of a process. This one puts the app in the list each time.
        var askForKeys: () -> Bool = { IOHIDRequestAccess(kIOHIDRequestTypeListenEvent) }
        var unread: @MainActor (CaptureSession) -> Unread? = { $0.unread }
    }
    var access = Access()
    private var reading = UUID()
    private var session: CaptureSession?
    private var store: SegmentStore?
    private var fd: Int32 = -1
    private var timer: Timer?
    private var blocked = Set<String>()
    var active: Bool { phase != .idle }

    init(parent: URL) {
        base = parent.appendingPathComponent("Mac History")
        root = DataFolder.of(base).appendingPathComponent("Records")
        reload()
    }

    /// Once the version before has gone. If it cannot be done now, the records
    /// go on where they are.
    func moveRecords() {
        DataFolder.move(in: base)
        root = DataFolder.of(base).appendingPathComponent("Records")
    }

    private func reload() {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        runs = folders.compactMap { folder -> Run? in
            UUID(uuidString: folder.lastPathComponent) == nil ? nil : Query.run(in: folder)
        }.sorted { $0.started > $1.started }
    }

    func selectDaily() {
        guard !active && !daily else { return }
        daily = true
        target = nil
        note = ""
        do {
            if let saved = try DailyPreferences.load(root) {
                apply(saved)
            } else if let previous = runs.first(where: { $0.mvp == true && $0.bundle == DailyScope.bundle }) {
                apply(try DailyPreferences(run: previous))
            } else {
                everyApp = true
                excludedApps = Set(DailyScope.protected.keys)
                computer = true
                clipboardEnabled = true
            }
        } catch {
            apply(DailyPreferences(apps: [], computer: false, clipboard: false, sites: DailySites(), everyApp: false,
                                   excludedApps: Set(DailyScope.protected.keys)))
            unreadable = true
            note = "无法读取上次的记录范围。请重新选择应用和网站。"
        }
    }

    func apply(_ saved: DailyPreferences) {
        selectedApps = saved.apps
        everyApp = saved.everyApp
        excludedApps = saved.excludedApps
        sites = saved.sites
        computer = saved.computer
        keepDays = saved.keepDays
        clipboardEnabled = saved.clipboard
    }

    var preferences: DailyPreferences {
        DailyPreferences(apps: selectedApps, computer: computer, clipboard: clipboardEnabled, sites: sites,
                         everyApp: everyApp, excludedApps: excludedApps, keepDays: keepDays)
    }

    func records(_ bundle: String) -> Bool {
        !excludedApps.contains(bundle) && !DailyScope.system.contains(bundle) &&
            bundle != Bundle.main.bundleIdentifier && (everyApp || selectedApps.contains(bundle))
    }

    /// Options apply at once. The running session ends and the next one
    /// opens with the new scope, keeping a pause and its time limit.
    func change(_ edit: () -> Void) {
        changed(.settings)
        let goOn = interrupt(keepingClipboard: true)
        edit()
        unreadable = false
        goOn()
    }

    /// Ends the running session. The answer starts the next one as it was.
    private func interrupt(keepingClipboard: Bool) -> () -> Void {
        let running = active, paused = phase == .paused, until = pauseEnd, automatic = autoResume
        // Stopping tries once more to write what is still waiting. What it could not write is for the next one.
        let status = clipboardEnabled && keepingClipboard ? statusFile : nil
        if running { stop() }
        let copied = status?.handedOver
        return { [self] in
            guard running else {
                if wanted { start() }
                return
            }
            startSession(after: nil, paused: paused, automatic: automatic, until: until, copied: clipboardEnabled ? copied : nil)
            if !active { scheduleRetry() }
        }
    }

    /// Never record this application, or record it again.
    func setRecorded(_ bundle: String, _ on: Bool) {
        guard readable else { return }
        edit { next in
            if on {
                next.excludedApps.remove(bundle)
                if !next.everyApp { next.apps.insert(bundle) }
            } else {
                // Named once, it stays out, also if everything else is recorded again.
                next.excludedApps.insert(bundle)
                next.apps.remove(bundle)
            }
        }
    }

    /// What the user changes in the window, and nothing that was there when it
    /// was opened. It is saved first, like a change that an Agent asks for.
    @discardableResult
    func edit(_ change: (inout DailyPreferences) -> Void) -> Bool {
        var next = preferences
        change(&next)
        do { try set(next, byUser: true) } catch {
            say(error is DailyPreferences.TooLong ? "名单太长，没能保存，还是原来的设置。" : "没能保存，还是原来的设置。请检查磁盘空间和记录目录的权限。", failed: true)
            return false
        }
        say("")
        return true
    }

    func configuration(for bundle: String) throws -> CaptureConfiguration {
        // Without the first group the session watches no application at all.
        try CaptureConfiguration(bundleIdentifiers: !computer ? [] : daily ? selectedApps : [bundle],
                                 recordContent: computer, recordActions: computer,
                                 recordKeyboard: daily && computer, recordKeyboardText: daily && computer,
                                 websitePolicy: daily ? sites.policy() : nil,
                                 everyApplication: daily && computer && everyApp,
                                 excludedBundleIdentifiers: daily ? excludedApps.union(DailyScope.system)
                                    .union([Bundle.main.bundleIdentifier ?? ""]) : [],
                                 compactTrees: daily, privateTitlesInBrowsersOnly: daily,
                                 labelsPasswordFields: daily, skipsUnreadableParts: daily, settlesBursts: daily,
                                 marksShown: daily, readsLightly: daily)
    }

    var commandLabel: String {
        switch keyboardStatus {
        case .off: return "没有记录按键。"
        case .suspended: return "键盘记录已暂停"
        case .waitingForFocus: return "等待所选应用的有效焦点"
        case .inputMonitoringDenied: return "缺少输入监控权限，快捷键、回车和键入文字暂未记录。"
        case .registrationFailed: return "键盘监听未就绪，其他记录继续。"
        case .listening: return "键盘监听中 · 回车动作不能证明发送成功"
        }
    }

    /// Opening the app records with the saved or default scope. An explicit
    /// stop lasts until the user starts again or reopens the app. A damaged
    /// scope or another writer leaves it stopped, with the reason shown.
    func open() {
        guard !active, !transferring else { return }
        selectDaily()
        wanted = true
        guard identifier != nil else { return }
        start()
        requestAccess()
    }

    /// The user asks for a recording, which also ends a pause from before.
    func begin() {
        if !active { keepPause(false) }
        open()
    }

    /// A pause of the user lasts until it is ended, also when the app is not
    /// running meanwhile. The file holds its end, or "open".
    private var pauseFile: URL { root.appendingPathComponent("paused") }

    @discardableResult
    private func keepPause(_ on: Bool) -> Bool {
        if on { forgetful = (try? PrivateFile.replace(pauseFile, with: Data((pauseEnd?.text(clock) ?? "open\n").utf8))) == nil } else {
            try? FileManager.default.removeItem(at: pauseFile)
            forgetful = FileManager.default.fileExists(atPath: pauseFile.path)
        }
        return !forgetful
    }

    /// One that cannot be read has no end.
    private var keptPause: (paused: Bool, until: PauseEnd?) {
        guard daily, FileManager.default.fileExists(atPath: pauseFile.path) else { return (false, nil) }
        let end = (try? String(contentsOf: pauseFile, encoding: .utf8)).flatMap { PauseEnd($0, clock) }
        return (end.map { $0.left(clock) > 0 } ?? true, end?.shown(clock))
    }

    /// For the checks: how long the pause on file still holds.
    var pausedFor: TimeInterval? {
        selectDaily()
        return keptPause.until?.left(clock)
    }

    private func scheduleRetry() {
        retry?.invalidate()
        retry = nil
        guard wanted else { return }
        let next = Timer(timeInterval: retryAfter, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.wanted, !self.active, !self.transferring else { return }
                self.start()
                if !self.active { self.scheduleRetry() }
            }
        }
        retryAfter = min(retryAfter * 2, 600)
        retry = next
        RunLoop.main.add(next, forMode: .common)
    }

    /// The app is quitting. Nothing restarts the session in this process.
    func finish() {
        wanted = false
        summaries?.finish()
        scheduleRetry()
        stop()
    }

    /// Ask for what the running options need and do not have. Only at launch:
    /// one that is lost while recording is shown, not asked for. A granted
    /// permission never prompts again: every build keeps one signing identity.
    /// Only the user can turn a switch on.
    func requestAccess() {
        guard phase == .recording, daily, computer else { return }
        // The system shows one question at a time and drops the other, together
        // with the place in the list. What a key does cannot be read without
        // the first permission anyway.
        if !access.read(false).accessibilityTrusted {
            requestPermission()
            keysNext = true
        } else { askForKeysNow() }
    }
    private var keysNext = false
    private func askForKeysNow() {
        keysNext = false
        if access.read(true).inputMonitoring != true { _ = access.askForKeys() }
    }

    func requestPermission() { access.askForInterface() }

    /// Also lists this build in System Settings, where it can be allowed.
    func requestKeyboard() {
        guard !access.askForKeys(),
              let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") else { return }
        NSWorkspace.shared.open(url)
    }

    func choose() {
        guard !active else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "选择此应用"
        guard panel.runModal() == .OK, let url = panel.url,
              let id = Bundle(url: url)?.bundleIdentifier, id != Bundle.main.bundleIdentifier else { return }
        daily = false
        computer = false
        clipboardEnabled = false
        target = url
        note = ""
    }

    var identifier: String? { daily ? (unreadable ? nil : DailyScope.bundle) : target.flatMap { Bundle(url: $0)?.bundleIdentifier } }
    var label: String { daily ? (everyApp ? "所有应用" : String(selectedApps.count) + " 个应用") : target?.deletingPathExtension().lastPathComponent ?? "未选择" }

    // The new application is already installed, launched and checked before
    // the outgoing one is asked to quit. No signals or forced termination.
    /// The version before, that is still open. Only the checks put another one here.
    lazy var instance: (Int32, DailyUpdate.Request, Run) -> (isGone: () -> Bool, end: () -> Bool)? = { [unowned self] pid, request, run in
        previousInstance(pid, request: request, run: run).map { old in ({ old.isTerminated }, { old.terminate() }) }
    }

    func takeOver(request: DailyUpdate.Request) async {
        guard !transferring, !active, !loading, blocked.isEmpty else { return }
        transferring = true
        defer { transferring = false }
        say("")
        reload()
        guard let run = runs.first(where: { $0.mvp == true && $0.bundle == DailyScope.bundle }),
              let last = try? DailyUpdate.tail(root, run.id).last,
              var update = try? DailyUpdate(previous: run, heartbeat: last, now: Date()),
              let old = instance(update.pid, request, run) else {
            say("没有可接续的旧版记录。已保留历史，未自动开始。", failed: true)
            return
        }
        selectDaily()
        update.scope.keepDays = keepDays
        apply(update.scope)
        guard identifier != nil, (try? configuration(for: DailyScope.bundle)) != nil else {
            say("无法恢复原范围，未退出旧版。", failed: true)
            return
        }
        needsAccessibility = computer && !access.read(false).accessibilityTrusted
        guard !needsAccessibility || update.paused || update.missingAccessibility else {
            say("旧版仍在记录。新版还没有辅助功能权限，没有接手。", failed: true)
            return
        }
        let before = root.appendingPathComponent(run.id.uuidString)
        reload()
        guard runs.first(where: { $0.mvp == true }) == run,
              let lastCheck = try? DailyUpdate.tail(root, run.id).last,
              lastCheck.pid == update.pid, lastCheck.state == last.state,
              lastCheck.needsAccessibility == last.needsAccessibility,
              DailyUpdate.writerPresent(root), FileManager.default.isWritableFile(atPath: root.path),
              let data = try? PrivateFile.read(before.appendingPathComponent("run.json")),
              (try? JSONDecoder().decode(Run.self, from: data)) == run,
              !old.isGone(), old.end() else {
            say("旧版未确认退出，请检查旧版状态。", failed: true)
            return
        }
        for _ in 0..<200 {
            if old.isGone() { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard old.isGone(), !active, blocked.isEmpty else {
            say("暂未完成交接。请检查旧版状态，历史仍保留。", failed: true)
            return
        }
        moveRecords()
        // The wait for termination yields to the UI. Restore only the
        // scope associated with this update before preparing the new writer.
        selectDaily()
        apply(update.scope)
        startSession(after: update)
        guard active else {
            say("旧版已退出，未能确认交接。历史仍保留，请核对范围后手动开始。", failed: true)
            return
        }
        say(phase == .paused ? "更新完成，保持暂停。" : "更新完成，已按原范围继续记录。")
        if computer && access.read(true).inputMonitoring != true {
            updateMessage += "快捷键和键入文字需为新版启用输入监控。"
        }
    }

    func start() {
        guard !transferring else { return }
        say("")
        let kept = keptPause
        startSession(after: nil, paused: kept.paused, until: kept.until)
    }

    private func startSession(after update: DailyUpdate?, paused begin: Bool = false, automatic: Bool = false,
                              until: PauseEnd? = nil, copied: Int? = nil) {
        guard !active, daily || !loading, blocked.isEmpty || begin, let bundle = identifier,
              !bundle.isEmpty, bundle != Bundle.main.bundleIdentifier else { return }
        guard daily || target != nil else { return }
        let url = daily ? Bundle.main.bundleURL : target!
        let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers").path + "/"
        guard daily || !url.resolvingSymlinksInPath().path.hasPrefix(helpers) else { return }
        let permissions = access.read(false)
        guard daily || permissions.accessibilityTrusted else {
            note = "尚无辅助功能权限，未启动。请核对系统设置中“隐私与安全性”的辅助功能列表。"
            return
        }
        guard daily || permissions.secureInput == false else { note = "安全输入开启或状态未知，未启动。"; return }
        let config: CaptureConfiguration
        do { config = try configuration(for: bundle) }
        catch { note = sites.problem ?? "无法应用网站规则。"; return }
        clear()
        do {
            try DailyUpdate.makeRoot(root)
            fd = try PrivateFile.lock(root)
            let now = Date()
            if let update {
                reload()
                guard daily, bundle == DailyScope.bundle, preferences == update.scope,
                      runs.first(where: { $0.mvp == true }) == update.previous else { throw PrivateFile.invalid }
            }
            let transition = try update?.finish(root, now: now)
            let paused = transition?.paused ?? begin
            if let update, computer, !paused, !update.missingAccessibility,
               !access.read(false).accessibilityTrusted { throw PrivateFile.invalid }
            var run = Run(id: UUID(), started: now, label: label, bundle: bundle, content: computer, actions: computer)
            if daily {
                run.mvp = true
                run.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
                run.appBuild = DailyUpdate.appBuild
                run.previousRunID = update?.previous.id
                run.updateBreakSeconds = transition?.gap
                run.scope = everyApp ? DailyScope.every : selectedApps.subtracting(DailyScope.every).sorted()
                run.excludedApps = excludedApps.sorted()
                try preferences.save(root)
                run.textClipboard = preferences.clipboard
                run.keyboardCommands = config.recordKeyboard
                run.keyboardText = config.recordKeyboardText
                run.allowedDomains = sites.onlyListed ? sites.include.sorted() : nil
                run.excludedDomains = sites.active ? sites.omit.sorted() : nil
            }
            let folder = root.appendingPathComponent(run.id.uuidString)
            guard mkdir(folder.path, 0o700) == 0 else { throw PrivateFile.invalid }
            try PrivateFile.create(JSONEncoder().encode(run), at: folder.appendingPathComponent("run.json"))
            let sink = try SegmentStore(root: folder.appendingPathComponent("segments"))
            store = sink
            let capture = CaptureSession(configuration: config, sink: sink, source: access.source)
            session = capture
            try capture.start(at: now, pollingInterval: 0.5, initiallyPaused: paused)
            if daily {
                statusFile = DailyStatus(folder)
                statusFile?.needsAccessibility = computer && !permissions.accessibilityTrusted
            }
            needsAccessibility = daily && computer && !permissions.accessibilityTrusted
            limited = needsAccessibility
            trouble = Self.trouble(missingAX: needsAccessibility, keyboard: capture.status.keyboard, unwritten: false)
            keyboardStatus = capture.status.keyboard
            clipCount = 0
            autoResume = paused && automatic
            pauseEnd = paused ? until ?? keptPause.until : nil
            current = run.id
            if daily { wanted = true }
            phase = paused ? .paused : .recording
            describe(statusFile)
            if daily {
                keepPause(pausedByUser)
                watchExpiry()
            }
            if paused { statusFile?.suspend("paused") } else { statusFile?.begin(after: copied) }
            note = needsAccessibility ? accessNote : ""
            count = capture.status.eventCount
            let clock = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
            timer = clock
            RunLoop.main.add(clock, forMode: .common)
        } catch {
            release()
            note = "无法取得私有目录或已有写入者，未启动。"
        }
    }

    private func refresh() {
        guard let session, phase != .stopping else { return }
        if keyboardStatus != session.status.keyboard { keyboardStatus = session.status.keyboard }
        if count != session.status.eventCount { count = session.status.eventCount }
        if session.status.reason == .sinkFailure {
            stop()
            note = "写入出现问题。请保留原目录，收尾未确认。"
        } else if phase == .recording, let dailyStatus = statusFile {
            let flags = access.read(false)
            let missingAX = computer && !flags.accessibilityTrusted
            if needsAccessibility != missingAX { needsAccessibility = missingAX }
            if keysNext, !missingAX { askForKeysNow() }
            if clipboardEnabled { dailyStatus.sampleClipboard() }
            guard statusFile === dailyStatus && phase == .recording else { return }
            if clipCount != dailyStatus.clips { clipCount = dailyStatus.clips }
            let warning = warning(missingAX: missingAX, secure: computer && flags.secureInput != false, clipError: dailyStatus.clipError,
                                  gap: computer && gap(session))
            let degraded = !warning.isEmpty || dailyStatus.systemError || keyboardStatus == .registrationFailed || keyboardStatus == .inputMonitoringDenied
            if limited != degraded { limited = degraded }
            let trouble = Self.trouble(missingAX: missingAX, keyboard: keyboardStatus,
                                       unwritten: dailyStatus.clipError || dailyStatus.systemError || dailyStatus.healthError)
            if self.trouble != trouble { self.trouble = trouble }
            dailyStatus.needsAccessibility = missingAX
            dailyStatus.capture = session.mouseRegistration.totals
            dailyStatus.sampleIdle()
            describe(dailyStatus)
            dailyStatus.write(degraded ? "limited" : "running")
            retryAfter = 30
            let message = dailyStatus.healthError ? "运行状态写入失败。" : warning.isEmpty && computer && access.unread(session) == .noWindow ? "最前面的应用现在没有窗口，所以没有界面可记。" : warning
            if note != message { note = message }
        } else if phase == .paused {
            describe(statusFile)
            statusFile?.write("paused")
            if let end = pauseEnd {
                if end.left(clock) <= 0 { resume() } else if end.shown(clock) != end { pauseEnd = end.shown(clock) }
            }
        } else if phase == .recording {
            let permissions = access.read(false)
            if !permissions.accessibilityTrusted || permissions.secureInput != false {
                pause()
                note = "权限或安全输入状态变化，已暂停。"
            } else {
                let warning = session.status.reason == nil ? "" : "部分界面暂不可读，可能有遗漏。"
                if warning != note { note = warning }
            }
        }
    }

    /// Secure input and a part that cannot be read come and go, and are no
    /// reason to call the user.
    static func trouble(missingAX: Bool, keyboard: KeyboardStatus, unwritten: Bool) -> String {
        if missingAX || keyboard == .inputMonitoringDenied { return "缺权限" }
        if unwritten { return "写入失败" }
        return keyboard == .registrationFailed ? "按键没有记录" : ""
    }

    /// What does not work, and what goes on all the same.
    func warning(missingAX: Bool, secure: Bool, clipError: Bool, gap: Bool) -> String {
        // Nothing goes on while it is paused.
        if phase == .paused { return missingAX ? "辅助功能未授权。继续记录以后，电脑操作只能记录应用切换。" : "" }
        let operations = missingAX ? "辅助功能未授权，电脑操作目前只能记录应用切换。" : secure ? "安全输入开着，按键暂时不记，其他电脑操作照常记录。" : ""
        if clipError || statusFile?.clipError == true { return operations + "剪贴板写入失败，其他记录继续。" }
        if !operations.isEmpty { return operations + (clipboardEnabled ? "剪贴板照常记录。" : "") }
        return gap ? "最前面的窗口暂时读不出来，它的内容有缺口，会一直再试。其他照常记录。" : ""
    }
    var accessNote: String { warning(missingAX: true, secure: false, clipError: false, gap: false) }

    /// What the health record and an Agent are told while it is paused.
    var pauseReasons: [String] {
        phase == .paused ? Self.pauseReasons(byUser: pausedByUser, blocked: blocked) : []
    }

    static func pauseReasons(byUser: Bool, blocked: Set<String>) -> [String] {
        // What the computer does while the user has paused is not recorded.
        byUser ? ["user"] : blocked.compactMap { SystemState.meaning[.init($0)]?.0.rawValue }.sorted()
    }

    /// A window in front that cannot be read. One that fails now and then does not count.
    private func gap(_ session: CaptureSession) -> Bool {
        access.unread(session) == .failing || ![nil, .accessibilityUnavailable].contains(session.status.reason)
    }

    /// Each route by itself: recording, paused, off, noPermission,
    /// secureInput or failed. For the interface also noWindow and unreadable.
    var routes: [String: String] {
        let flags = access.read(false)
        func state(_ needsKeys: Bool = false, _ failed: Bool = false) -> String {
            if !computer { return "off" }
            if phase != .recording { return "paused" }
            if !flags.accessibilityTrusted || (needsKeys && keyboardStatus == .inputMonitoringDenied) { return "noPermission" }
            if needsKeys, flags.secureInput != false { return "secureInput" }
            return failed ? "failed" : "recording"
        }
        let keys = keyboardStatus == .registrationFailed
        let interface = state(), unread = interface == "recording" ? session.flatMap(access.unread) : nil
        return ["interface": unread.map { $0 == .noWindow ? "noWindow" : "unreadable" } ?? interface, "mouse": state(), "shortcuts": state(true, keys), "typing": state(true, keys),
                // Without the permission for the interface it is still seen which application is in front.
                "applications": !computer ? "off" : phase != .recording ? "paused" : "recording",
                "clipboard": !clipboardEnabled ? "off" : phase != .recording ? "paused" : statusFile?.clipError == true ? "failed" : "recording",
                "system": phase != .recording ? "paused" : statusFile?.systemError == true ? "failed" : "recording"]
    }

    private func describe(_ status: DailyStatus?) {
        if pausedByUser { status?.quiet = true }
        status?.reasons = pauseReasons
        status?.routes = routes
    }

    func pause(until end: Date) { pause(.at(end)) }

    func pause(_ end: PauseEnd? = nil) {
        changed(.pause)
        if phase == .paused {
            // It may have stopped by itself. From now on the user decides.
            pauseEnd = end
            autoResume = false
            describe(statusFile)
            statusFile?.suspend("paused")
            note = pauseNote()
        }
        guard phase == .recording else { return }
        pauseEnd = end
        session?.pause()
        statusFile?.capture = session?.mouseRegistration.totals ?? [:]
        phase = .paused
        describe(statusFile)
        statusFile?.suspend("paused")
        note = pausedByUser ? pauseNote() : "休眠、熄屏或切换用户期间不记录，之后自动继续。"
        refresh()
    }

    private func pauseNote() -> String {
        !daily || keepPause(true) ? "暂停期间不补记操作。" : "已暂停，但没能保存下来。应用重新打开后会恢复记录，请检查磁盘空间。"
    }

    func resume() {
        guard phase == .paused, blocked.isEmpty else { return }
        let permissions = access.read(false)
        guard daily || (permissions.accessibilityTrusted && permissions.secureInput == false) else {
            note = "请核对辅助功能权限和安全输入状态。"
            return
        }
        changed(.pause)
        autoResume = false
        pauseEnd = nil
        if daily { keepPause(false) }
        session?.resume()
        phase = .recording
        describe(statusFile)
        statusFile?.begin()
        refresh()
    }

    func workspace(_ notification: Notification.Name) {
        statusFile?.hear(notification)
        let pairs = [(NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
                     (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
                     (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)]
        for (off, on) in pairs {
            if notification == off {
                if daily && phase == .recording { autoResume = true }
                blocked.insert(off.rawValue)
                if phase == .recording { pause() }
            }
            if notification == on {
                blocked.remove(off.rawValue)
                if autoResume && blocked.isEmpty && phase == .paused { resume() }
            }
        }
    }

    private func release() {
        timer?.invalidate()
        timer = nil
        statusFile = nil
        autoResume = false
        session = nil
        store = nil
        if fd >= 0 { close(fd); fd = -1 }
        keyboardStatus = .off
        needsAccessibility = false
        trouble = ""
        phase = .idle
        current = nil
        pauseEnd = nil
        reload()
        if wanted { scheduleRetry() }
    }

    func stop() {
        guard active, phase != .stopping, let capture = session, let store else { return }
        changed(.pause)
        say("")
        phase = .stopping
        describe(statusFile)
        statusFile?.suspend("stopping")
        timer?.invalidate()
        defer { release() }
        let end = Date()
        guard capture.status.reason != .sinkFailure else {
            statusFile?.suspend("error")
            note = "写入失败，收尾未确认。请保留原目录，不要重试写入。"
            return
        }
        do {
            try capture.stop(at: end)
            try store.close(at: end)
            statusFile?.capture = capture.mouseRegistration.totals
            statusFile?.suspend("stopped")
            count = capture.status.eventCount
            note = "已停止 · 写入 \(count) 条（含会话标记）"
        } catch { statusFile?.suspend("error"); note = "已停止观察，文件收尾未确认。请保留原目录。" }
    }

    /// Deletes the records of this time for good, then goes on as before.
    /// Summaries stay as they are. The running session goes on meanwhile,
    /// unless it holds something of that time. Nil during an update. With
    /// `extent`, what was recorded after that moment stays.
    @discardableResult
    func erase(_ span: Erase.Span, within extent: Erase.Extent? = nil, expiring: Bool = false) -> Erase.Result? {
        guard !transferring else {
            say("正在更新，没有删除。", failed: true)
            return nil
        }
        // Files are about to be cut, and what was counted of them no longer holds.
        changed(.records)
        // A running summary may be reading them.
        let untold = summaries?.dropping(span) ?? []
        let present = min(span.upperBound, extent?.taken ?? .distantFuture) > Date().addingTimeInterval(-60), open = current
        let ends = active && (present || open.map { Erase.concerns(root, $0, span, within: extent) } ?? true)
        // What was copied after this time is still to be recorded.
        let goOn = ends ? interrupt(keepingClipboard: !present) : {}
        clear()
        var result: Erase.Result
        if active { result = Erase.run(root, span, within: extent, apply: true, skipping: open, expiring: expiring) }
        else if !FileManager.default.fileExists(atPath: root.path) { result = Erase.Result() }
        else if let lock = try? PrivateFile.lock(root) {
            result = Erase.run(root, span, within: extent, apply: true, expiring: expiring)
            close(lock)
        } else { result = Erase.Result(left: [Erase.Left(place: ".", reason: .unreadable)]) }
        // Said so that nobody takes the hole for a time in which nothing happened.
        if result.rows > 0, (try? Erased.add(span.lowerBound ..< min(span.upperBound, extent?.taken ?? .distantFuture), root, now: Date())) == nil { result.left.append(Erase.Left(place: Erased.file, reason: .notRemoved)) }
        result.left += untold.map { Erase.Left(place: $0, reason: .notRemoved) }
        unfinished = result.left.isEmpty ? nil : result
        reload()
        goOn()
        say(Self.told(result), failed: !result.left.isEmpty)
        // One that began before this time went as a whole.
        if result.rows > 0 { desktopDataChanged.send(.records(result.crossed > 0 ? Erase.everything : span)) }
        return result
    }

    /// The last minutes, as a menu means them.
    static func recent(_ seconds: TimeInterval, now: Date = Date()) -> Erase.Span { now.addingTimeInterval(-seconds) ..< now }

    /// What a deletion would do, without doing it.
    func preview(_ span: Erase.Span, within extent: Erase.Extent? = nil, expiring: Bool = false) -> Erase.Result {
        Erase.run(root, span, within: extent, apply: false, expiring: expiring)
    }

    static func told(_ result: Erase.Result) -> String {
        let crossed = result.crossed == 0 ? "" : "其中 \(result.crossed) 条跨过所选时间的边缘，整条删掉了。"
        let gone = result.rows == 0 ? "" : "已删除 \(result.rows) 条原始记录。"
        guard !result.left.isEmpty else { return (gone.isEmpty ? "这段时间没有原始记录。" : gone) + crossed + "已有的摘要没有动。" }
        let why: [Erase.Left.Reason: String] = [.notRemoved: "删不掉", .unreadable: "读不了", .unknownTime: "判断不了时间", .foreign: "不是这个应用写的，没有动"]
        let shown = result.left.prefix(3).map { ($0.place == "." ? "记录目录" : $0.place) + "（" + (why[$0.reason] ?? "") + "）" }.joined(separator: "、")
        let more = result.left.count > 3 ? "，一共 \(result.left.count) 处，完整清单可以让 AI 查记录状态" : ""
        return "没有删干净，还留着：" + shown + more + "。" + gone + crossed + "可以重试。"
    }

    /// Saves them first, so that nothing is said to be so that a restart
    /// would forget. The session only changes if what it records does.
    func set(_ next: DailyPreferences, byUser: Bool = false) throws {
        guard daily, byUser || !unreadable, !transferring, next.sites.problem == nil else { throw PrivateFile.invalid }
        if active { try next.save(root) } else {
            try DailyUpdate.makeRoot(root)
            let lock = try PrivateFile.lock(root)
            defer { close(lock) }
            try next.save(root)
        }
        var scope = next
        scope.keepDays = keepDays
        if next.keepDays != keepDays { expired = nil }
        changed(.settings)
        if scope == preferences, !unreadable { keepDays = next.keepDays } else { change { apply(next) } }
        watchExpiry()
    }

    /// Nil keeps records for good. Older ones are deleted soon after a change
    /// and once a day from then on.
    func keep(days: Int?) throws {
        var next = preferences
        next.keepDays = days
        try set(next)
        releaseHold()
    }

    /// The user has said what is to become of them.
    func releaseHold() {
        guard holding, (try? FileManager.default.removeItem(at: holdFile)) != nil else { return }
        (heldBack, heldUnclear, expired) = (nil, false, nil)
        changed(.settings)
    }

    nonisolated static func expiry(_ days: Int, now: Date = Date()) -> Erase.Span { .distantPast ..< now.addingTimeInterval(-Double(days) * 86400) }

    private func watchExpiry() {
        expiry?.invalidate()
        guard keepDays != nil else { return }
        // Whoever has to decide is asked at once.
        if holding { expire() }
        let next = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.expire() }
        }
        expiry = next
        RunLoop.main.add(next, forMode: .common)
    }

    /// Only the checks that cannot wait count on the spot.
    var countsAtOnce = false
    private(set) var counting: Task<Void, Never>?

    func expire(now: Date = Date()) {
        guard let keepDays, !transferring, expired.map({ abs(now.timeIntervalSince($0)) >= 86400 }) ?? true else { return }
        if holding {
            expired = now
            func tell(_ old: Erase.Result) { (heldBack, heldUnclear) = (old.rows > 0 || !old.left.isEmpty ? old.rows : nil, !old.left.isEmpty) }
            let span = Self.expiry(keepDays, now: now), root = root
            guard !countsAtOnce else { return tell(preview(span, expiring: true)) }
            counting = Task { [weak self] in
                let old = await Task.detached(priority: .utility) { Erase.run(root, span, apply: false, expiring: true) }.value
                guard let self, holding, self.keepDays == keepDays else { return }
                tell(old)
            }
            return
        }
        let old = (updateMessage, updateFailed)
        // The statistics of that time are kept first. If that takes a while, the records wait for it.
        guard keptStatistics(before: Self.expiry(keepDays, now: now).upperBound, now: now) else { return }
        let result = erase(Self.expiry(keepDays, now: now), expiring: true)
        expired = now
        // Every day the same. Only what stays is worth a word.
        if result?.left.isEmpty != false { say(old.0, failed: old.1) }
    }

    func clear() {
        reading = UUID()
        searching?.cancel()
        rows = []
        query = ""
        found = nil
        clicksOnly = false
        opened = nil
        note = ""
        readNote = ""
    }

    func open(_ run: Run) {
        guard daily || !active, !loading, run.id != current else { return }
        clear()
        let dir = root.appendingPathComponent(run.id.uuidString).appendingPathComponent("segments")
        let token = reading
        loading = true
        Task {
            defer { loading = false }
            do {
                let query = reader
                let (found, issues, ended) = try await Task.detached { () -> ([LiveRow], Query.Issues, Bool) in
                    let check = try SegmentVerifier.verify(root: dir, requireAXBases: true)
                    let name = try SegmentReader(root: dir).segmentNames().last
                    let end = name.flatMap { Records.map(dir.appendingPathComponent($0 + "/events.jsonl")) }.flatMap { Rows($0).reduce(nil) { $1 } }.flatMap { Record($0) }
                    let (rows, issues) = try query.window(run.id.uuidString)
                    return (rows, issues, check.ok && end?.kind == "session.ended")
                }.value
                guard token == reading else { return }
                rows = found
                opened = run.id
                let incomplete = rows.filter(\.incomplete).count
                readNote = ended && issues.json == nil ? "已读回 \(rows.count) 条操作与界面记录" : "结构或结束标记未核实 · 仅显示可读记录"
                if incomplete > 0 { readNote += " · \(incomplete) 条界面未还原" }
            } catch { readNote = "本次分段无法核对，请保留原文件。" }
            if !active { note = readNote }
        }
    }

    /// The same reader as for the command line and MCP. It never runs on the
    /// thread that records.
    private var reader: Query { Query(root: root, summaries: root, trials: true) }

    /// What was typed before this is not looked for any more.
    private func search() {
        searching?.cancel()
        guard let opened, !query.isEmpty else { found = nil; return }
        let term = String(query.prefix(4096)), query = reader, token = reading
        searching = Task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            guard !Task.isCancelled else { return }
            let hits = await Task.detached { (try? query.window(opened.uuidString, find: term)) ?? [:] }.value
            guard !Task.isCancelled, token == reading else { return }
            found = hits
        }
    }
}
