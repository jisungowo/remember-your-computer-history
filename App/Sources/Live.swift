import AppKit
import Combine
import ApplicationServices
import IOKit.hid
import RecorderCapture
import RecorderStore
import SwiftUI

@MainActor
final class Live: ObservableObject {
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
        case statisticsRemoved(Range<Date>)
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
    // Returning to the app can change startup, inactivity and assistant
    // settings. Only open controls that read those settings need to refresh.
    @MainActor @Observable fileprivate final class ExternalSettings {
        var version = 0
    }
    private let external = ExternalSettings()
    var outside: Int { external.version }
    func changedOutside() {
        changed(.settings)
        external.version += 1
    }
    /// Whether it comes back after an unexpected end. Only the checks put something else here.
    var keeper: @Sendable () -> Resident.Keeper = { Resident.keeper }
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
    var agents: @Sendable () -> Agents? = { Agents.installed }
    /// Loading the installed skill also examines previous installations.
    /// Take the provider on the main actor, run the entire probe off it.
    func inspectAgents<T: Sendable>(_ read: @escaping @Sendable (Agents?) -> T) async -> T {
        await Task.detached(priority: .userInitiated) { [agents] in read(agents()) }.value
    }
    /// An edit outlives the tab that started it. Keep the readback and
    /// the lock on connection controls together for all windows of this app.
    @MainActor @Observable final class AssistantEdits {
        // A slow directory lookup can outlive the tab. Keep at most one
        // automatic listing in flight. Cancelled tasks waiting in line
        // skip the filesystem. Edit readback and control requests stay independent.
        actor Listings {
            func read(_ agents: Agents) -> Agents.Seen? {
                guard !Task.isCancelled else { return nil }
                return Agents.Seen(agents)
            }
        }
        let listings = Listings()
        var busy = false
        var last: Agents.Seen?
        var readbackVersion: Int?
    }
    let assistantEdits = AssistantEdits()
    // The window and local control requests both update the same files and
    // receipts. Serialize just those writes, never status or list reads.
    let assistantWrites = DispatchQueue(label: "settings.assistants", qos: .userInitiated)
    func editAssistants(_ edit: @escaping @Sendable () -> Agents.Report) async -> Agents.Report {
        await withCheckedContinuation { reply in
            assistantWrites.async { reply.resume(returning: edit()) }
        }
    }
    /// End of a pause with a time limit.
    @Published private(set) var pauseEnd: PauseEnd?
    var resumeAt: Date? { pauseEnd?.date }
    /// Only the checks put another one here.
    var clock = PauseEnd.Clock()
    /// What the user last chose, to pause or to go on, would be forgotten by a restart.
    @Published private(set) var forgetful = false
    /// The session being written. Every other one can be read meanwhile.
    @Published private(set) var currentRun: Run?
    var current: UUID? { currentRun?.id }
    // Only the open status detail needs the current numbers. Each change
    // used to invalidate every view observing permission or setup state.
    @MainActor @Observable final class SessionCounts {
        var events = 0
        var clips = 0
    }
    let counts = SessionCounts()
    @Published private(set) var limited = false
    /// What should be recorded and is not, in a word for the menu bar.
    @Published private(set) var trouble = ""
    private(set) var statusFile: DailyStatus?
    /// Where the statistics are, next to the summaries.
    var statistics: URL { root.deletingLastPathComponent().appendingPathComponent("Statistics") }
    /// Keeps them while the app runs. Set by the installed app only.
    @Published var keepsStatistics: StatisticsKeeper? { didSet { keepsStatistics?.allowed = { [weak self] in self?.active == true } } }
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
    @Published private(set) var phase = Phase.idle
    @Published private(set) var note = ""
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
    private var session: CaptureSession?
    private var store: SegmentStore?
    private var fd: Int32 = -1
    private var timer: Timer?
    private var blocked = Set<String>()
    var active: Bool { phase != .idle }

    init(parent: URL) {
        base = parent.appendingPathComponent("Mac History")
        root = DataFolder.of(base).appendingPathComponent("Records")
    }

    /// Once the version before has gone. If it cannot be done now, the records
    /// go on where they are.
    func moveRecords() {
        DataFolder.move(in: base)
        root = DataFolder.of(base).appendingPathComponent("Records")
    }

    /// Most starts have saved preferences and don't need to read a
    /// single run. Recovery and handoff must consult the disk each time,
    /// including after the old writer exits.
    func latestRun(for bundle: String? = nil) -> Run? {
        let folders = (try? FileManager.default.contentsOfDirectory(at:root, includingPropertiesForKeys:nil)) ?? []
        var latest: Run?
        for folder in folders where UUID(uuidString:folder.lastPathComponent) != nil {
            guard let run = Query.run(in:folder), run.mvp == true,
                  bundle == nil || run.bundle == bundle else { continue }
            if latest.map({ $0.started < run.started }) ?? true { latest = run }
        }
        return latest
    }

    func selectDaily() {
        guard !active && !daily else { return }
        daily = true
        note = ""
        do {
            if let saved = try DailyPreferences.load(root) {
                apply(saved)
            } else if let previous = latestRun(for:DailyScope.bundle) {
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

    func configuration() throws -> CaptureConfiguration {
        // With the computer group off there is no application to observe.
        guard daily, readable else { throw PrivateFile.invalid }
        return try CaptureConfiguration(bundleIdentifiers:computer ? selectedApps : [],
                                        recordContent:computer, recordActions:computer,
                                        recordKeyboard:computer, recordKeyboardText:computer,
                                        websitePolicy:sites.policy(), everyApplication:computer && everyApp,
                                        excludedBundleIdentifiers:excludedApps.union(DailyScope.system)
                                            .union([Bundle.main.bundleIdentifier ?? ""]),
                                        compactTrees:true, privateTitlesInBrowsersOnly:true,
                                        labelsPasswordFields:true, skipsUnreadableParts:true, settlesBursts:true,
                                        marksShown:true, readsLightly:true)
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
        guard readable else { return }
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

    private var label: String { everyApp ? "所有应用" : String(selectedApps.count) + " 个应用" }

    // The new application is already installed, launched and checked before
    // the outgoing one is asked to quit. No signals or forced termination.
    /// The version before, that is still open. Only the checks put another one here.
    lazy var instance: (Int32, DailyUpdate.Request, Run) -> (isGone: () -> Bool, end: () -> Bool)? = { [unowned self] pid, request, run in
        previousInstance(pid, request: request, run: run).map { old in ({ old.isTerminated }, { old.terminate() }) }
    }

    /// A synthetic old process can account for the timeout without sleeping.
    var waitForExit: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }

    /// The version before was asked to quit and did not.
    var stayed = false

    func takeOver(request: DailyUpdate.Request) async {
        guard !transferring, !active, blocked.isEmpty else { return }
        transferring = true
        defer { transferring = false }
        say("")
        guard let run = latestRun(for:DailyScope.bundle),
              let last = try? DailyUpdate.tail(root, run.id).last,
              var update = try? DailyUpdate(previous: run, heartbeat: last, now: Date()),
              let old = instance(update.pid, request, run) else {
            say("没有可接续的旧版记录。已保留历史，未自动开始。", failed: true)
            return
        }
        selectDaily()
        // The run describes what to collect, not how long to keep it.
        // Applying its scope clears the read error, so check it first.
        guard readable else {
            say("无法恢复原范围，未退出旧版。", failed: true)
            return
        }
        update.scope.keepDays = keepDays
        apply(update.scope)
        guard (try? configuration()) != nil else {
            say("无法恢复原范围，未退出旧版。", failed: true)
            return
        }
        needsAccessibility = computer && !access.read(false).accessibilityTrusted
        guard !needsAccessibility || update.paused || update.missingAccessibility else {
            say("旧版仍在记录。新版还没有辅助功能权限，没有接手。", failed: true)
            return
        }
        let before = root.appendingPathComponent(run.id.uuidString)
        guard latestRun() == run,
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
            await waitForExit(50_000_000)
        }
        stayed = !old.isGone()
        guard !stayed, !active, blocked.isEmpty else {
            say("暂未完成交接。请检查旧版状态，历史仍保留。", failed: true)
            return
        }
        moveRecords()
        // The wait for termination yields to the UI. Restore only the
        // scope associated with this update before preparing the new writer.
        apply(update.scope)
        startSession(after: update)
        guard active else {
            say("旧版已退出，未能确认交接。历史仍保留，请核对范围后手动开始。", failed: true)
            return
        }
        say(phase == .paused ? "更新完成，仍在暂停。" : "更新完成。")
        if computer && access.read(true).inputMonitoring != true {
            updateMessage += "请打开“输入监控”权限。"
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
        guard !active, blocked.isEmpty || begin, daily, readable else { return }
        let permissions = access.read(false)
        let config: CaptureConfiguration
        do { config = try configuration() }
        catch { note = sites.problem ?? "无法应用网站规则。"; return }
        note = ""
        do {
            try DailyUpdate.makeRoot(root)
            fd = try PrivateFile.lock(root)
            let now = Date()
            if let update {
                guard preferences == update.scope,
                      latestRun() == update.previous else { throw PrivateFile.invalid }
                // Retention can change without a new run. The previous
                // writer could still save it until it relinquished this lock.
                if let saved = try DailyPreferences.load(root) { keepDays = saved.keepDays }
            }
            let transition = try update?.finish(root, now: now)
            let paused = transition?.paused ?? begin
            if let update, computer, !paused, !update.missingAccessibility,
               !access.read(false).accessibilityTrusted { throw PrivateFile.invalid }
            var run = Run(id: UUID(), started: now, label: label, bundle: DailyScope.bundle, content: computer, actions: computer)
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
            let folder = root.appendingPathComponent(run.id.uuidString)
            guard mkdir(folder.path, 0o700) == 0 else { throw PrivateFile.invalid }
            try PrivateFile.create(JSONEncoder().encode(run), at: folder.appendingPathComponent("run.json"))
            let sink = try SegmentStore(root: folder.appendingPathComponent("segments"))
            store = sink
            let capture = CaptureSession(configuration: config, sink: sink, source: access.source)
            session = capture
            capture.pasting = { [weak self] in
                guard let self, self.phase == .recording, self.clipboardEnabled else { return }
                self.statusFile?.sampleClipboard()
            }
            try capture.start(at: now, pollingInterval: 0.5, initiallyPaused: paused)
            statusFile = DailyStatus(folder)
            needsAccessibility = computer && !permissions.accessibilityTrusted
            statusFile?.needsAccessibility = needsAccessibility
            limited = needsAccessibility
            trouble = Self.trouble(missingAX: needsAccessibility, keyboard: capture.status.keyboard, unwritten: false)
            keyboardStatus = capture.status.keyboard
            counts.clips = 0
            autoResume = paused && automatic
            pauseEnd = paused ? until ?? keptPause.until : nil
            currentRun = run
            wanted = true
            phase = paused ? .paused : .recording
            describe(statusFile)
            keepPause(pausedByUser)
            watchExpiry()
            if paused { statusFile?.suspend("paused") } else { statusFile?.begin(after: copied) }
            note = needsAccessibility ? accessNote : ""
            counts.events = capture.status.eventCount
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
        if counts.events != session.status.eventCount { counts.events = session.status.eventCount }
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
            if counts.clips != dailyStatus.clips { counts.clips = dailyStatus.clips }
            let warning = warning(missingAX: missingAX, clipError: dailyStatus.clipError)
            let degraded = !warning.isEmpty || dailyStatus.systemError || keyboardStatus == .registrationFailed || keyboardStatus == .inputMonitoringDenied
            if limited != degraded { limited = degraded }
            let trouble = Self.trouble(missingAX: missingAX, keyboard: keyboardStatus,
                                       unwritten: dailyStatus.clipError || dailyStatus.systemError || dailyStatus.healthError)
            if self.trouble != trouble { self.trouble = trouble }
            dailyStatus.needsAccessibility = missingAX
            dailyStatus.capture = session.mouseRegistration.totals
            dailyStatus.sampleIdle()
            describe(dailyStatus)
            // A password and a window that cannot be read come and go. An Agent is told, the user is not.
            dailyStatus.write(degraded || computer && (flags.secureInput != false || gap(session)) ? "limited" : "running")
            retryAfter = 30
            let message = dailyStatus.healthError ? "运行状态写入失败。" : warning
            if note != message { note = message }
        } else if phase == .paused {
            describe(statusFile)
            statusFile?.write("paused")
            if let end = pauseEnd {
                if end.left(clock) <= 0 { resume() } else if end.shown(clock) != end { pauseEnd = end.shown(clock) }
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
    func warning(missingAX: Bool, clipError: Bool) -> String {
        // Nothing goes on while it is paused.
        if phase == .paused { return missingAX ? "缺少辅助功能权限，继续后只能记到应用切换。" : "" }
        let operations = missingAX ? "缺少辅助功能权限，现在只能记到应用切换。" : ""
        return operations + (clipError || statusFile?.clipError == true ? "剪贴板没能存下来。" : "")
    }
    var accessNote: String { warning(missingAX: true, clipError: false) }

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
        note = pausedByUser ? pauseNote() : ""
        refresh()
    }

    private func pauseNote() -> String {
        keepPause(true) ? "" : "暂停没能保存，重新打开应用后会恢复记录。"
    }

    func resume() {
        guard phase == .paused, blocked.isEmpty else { return }
        changed(.pause)
        autoResume = false
        pauseEnd = nil
        keepPause(false)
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
                if phase == .recording { autoResume = true }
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
        currentRun = nil
        pauseEnd = nil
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
            counts.events = capture.status.eventCount
            note = "已停止 · 写入 \(counts.events) 条（含会话标记）"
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
        if let problem = pendingCopy(in: span) {
            unfinished = problem
            say(Self.told(problem), failed: true)
            return problem
        }
        // Files are about to be cut, and what was counted of them no longer holds.
        changed(.records)
        // A running summary may be reading them.
        let untold = summaries?.dropping(span) ?? []
        let present = min(span.upperBound, extent?.taken ?? .distantFuture) > Date().addingTimeInterval(-60), open = current
        let ends = active && (present || open.map { Erase.concerns(root, $0, span, within: extent) } ?? true)
        // What was copied after this time is still to be recorded.
        let goOn = ends ? interrupt(keepingClipboard: !present) : {}
        note = ""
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
        goOn()
        say(Self.told(result), failed: !result.left.isEmpty)
        // One that began before this time went as a whole.
        if result.rows > 0 { desktopDataChanged.send(.records(result.crossed > 0 ? Erase.everything : span)) }
        return result
    }

    /// The last minutes, as a menu means them.
    static func recent(_ seconds: TimeInterval, now: Date = Date()) -> Erase.Span { now.addingTimeInterval(-seconds) ..< now }

    private func pendingCopy(in span: Erase.Span) -> Erase.Result? {
        guard let statusFile, !statusFile.readyForDeletion(span) else { return nil }
        let name = statusFile.folder.lastPathComponent + "/clipboard.jsonl"
        return Erase.Result(left: [Erase.Left(place: name, reason: .notRemoved)])
    }

    /// Record the lengths *after* the last observed copy is on disk. A
    /// copy made later, while the user decides, is outside the preview.
    func deletionExtent(for span: Erase.Span) -> Erase.Extent? {
        guard pendingCopy(in: span) == nil else {
            say(L("有一条剪贴板记录未能保存。没有删除任何记录，请稍后重试。",
                  "A clipboard entry could not be saved. Nothing was deleted. Please try again."), failed: true)
            return nil
        }
        return Erase.extent(root)
    }

    /// What a deletion would do, without doing it.
    func preview(_ span: Erase.Span, within extent: Erase.Extent? = nil, expiring: Bool = false) -> Erase.Result {
        if let problem = pendingCopy(in: span) { return problem }
        return Erase.run(root, span, within: extent, apply: false, expiring: expiring)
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
}
