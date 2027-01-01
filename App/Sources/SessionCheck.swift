import AppKit
import RecorderCapture
import SwiftUI

/// Helper
extension Control.Reply {
    /// The checks use the same completion path as the socket, including
    /// nested work. A malformed reply must never look like an empty success.
    func checkedRow() throws -> [String: Any] {
        switch whole {
        case .ok(let data):
            guard let row = Records.row(data) else { throw PrivateFile.invalid }
            return row
        case .failed(let text): return ["error": text]
        case .inspect, .later: throw PrivateFile.invalid
        }
    }
    func checkedText(prefix: String = "NO ") throws -> String {
        switch whole {
        case .ok(let data): return String(decoding: data, as: UTF8.self)
        case .failed(let text): return prefix + text
        case .inspect, .later: throw PrivateFile.invalid
        }
    }
}

/// Helper
extension Live {
    var report: [String: Any] {
        (try? answer("status", Data()).checkedRow()) ?? [:]
    }
}

/// Hidden checks of the installed recorder, run with --check-session in a private temporary folder.
/// Helper
@MainActor
func sessionCheck(_ test: String) async throws {
    let parent = URL.currentDirectory()
    Writing.checking = test != "summaries-model"
    switch test {
    case "daily-update":
        try checkUpdate(in: parent)
        try checkMove(in: parent)
        try await checkHandover(in: parent.appendingPathComponent("Handover"))
        try await checkStaying(in: parent.appendingPathComponent("Staying"))
        try await checkQuit()
    case "quit-sheet", "quit-alert": try await openSomething(alert: test == "quit-alert")
    case "daily-scope": try checkDailyScope(parent: parent)
    case "bounds": try await checkBounds(in: parent)
    case "summaries": try await checkSummaries(in: parent)
    case "summaries-model":
        // Run by hand, in a folder with synthetic records. Sends them to the model.
        let summaries = Summaries(live: parent.appendingPathComponent("Live"), memory: parent.appendingPathComponent("Memory"),
                                  choice: (saved: { true }, save: { _ in }))
        while await summaries.step(Date()) {}
        guard summaries.trouble.isEmpty, !summaries.writtenForCheck.isEmpty else { print(summaries.trouble.isEmpty ? "nothing was written" : summaries.trouble); throw PrivateFile.invalid }
    case "mvp":
        try DailyStatus.selfCheck(in: parent)
        try DailyStatus.claimCheck(in: parent)
        let recovery = parent.appendingPathComponent("Recovery")
        try FileManager.default.createDirectory(at: recovery, withIntermediateDirectories: true)
        try DailyStatus.recoveryCheck(in: recovery)
    case "desktop":
        try await checkDesktop(in: parent)
        try await checkRefresh(in: parent)
        try await checkSetup(in: parent.appendingPathComponent("Setup"))
    case "ui":
        try await checkDesktop(in: parent)
        try await checkSetup(in: parent.appendingPathComponent("Setup"))
    case "refresh": try await checkRefresh(in: parent)
    case "settings": try await checkSettings(in: parent)
    case "query": try checkQuery(in: parent)
    case "statistics":
        try await checkStatistics(in: parent)
        try checkAway(in: parent.appendingPathComponent("Away"))
        try await checkRecount(in: parent.appendingPathComponent("Recount"))
        try await checkKept(in: parent.appendingPathComponent("Kept"))
        try await checkFigures(in: parent.appendingPathComponent("Figures"))
    case "install": try checkInstall(in: parent)
    case "package": try checkPackage(in: parent)
    case "agents": try checkAgents(in: parent)
    case "system":
        try checkSystem(in: parent)
        try await checkAccess(parent.appendingPathComponent("Access"))
    default: throw PrivateFile.invalid
    }
}

/// Only used by --check-session daily-scope, which requires a private fixture
/// directory. Configure and decode, without starting a system recorder.
/// Spec: capture.md 开关, 排除, 不记什么
/// Spec: product.md 承诺和目标
/// Spec: runtime.md 安装
@MainActor
private func checkDailyScope(parent: URL) throws {
    func require(_ ok: Bool, line: Int = #line) throws {
        if !ok {
            FileHandle.standardError.write(Data("daily-scope failed at \(line)\n".utf8))
            throw PrivateFile.invalid
        }
    }
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    let first = Live(parent: parent)
    first.selectDaily()
    let bundle = DailyScope.bundle
    // Named commands and typed characters both belong to the daily recorder.
    // Every application by default, with password managers and sign-in surfaces left out.
    let wide = try first.configuration()
    try require(first.everyApp && wide.everyApplication && wide.observes("com.example.unlisted") &&
                !wide.observes("com.apple.Passwords") && !wide.observes("com.apple.SecurityAgent") && !wide.observes(""))
    try require(first.records("com.example.unlisted") && !first.records("com.apple.Passwords"))
    // Signing in to the system, and what it asks permission with. Whatever is chosen, they stay out.
    let surfaces = ["com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent"]
    for surface in surfaces {
        for every in [true, false] {
            let home = parent.appendingPathComponent("Surface \(surface) \(every)"), live = Live(parent: home)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            func out() throws -> Bool { try !live.records(surface) && !live.configuration().observes(surface) }
            live.selectDaily()
            live.everyApp = every
            try require(try out())
            live.setRecorded(surface, true)
            try require(try out() && live.edit { $0.excludedApps = []; $0.apps.insert(surface) })
            try require(try live.selectedApps.contains(surface) && live.excludedApps.isEmpty && out())
            // Also where a file of settings says so.
            let again = Live(parent: home)
            again.selectDaily()
            try require(try again.selectedApps.contains(surface) && !again.records(surface) && !again.configuration().observes(surface) && again.configuration().observes("com.example.unlisted") == every)
        }
    }
    first.setRecorded("com.example.unlisted", false)
    try require(!first.records("com.example.unlisted") && !first.active)
    first.setRecorded("com.example.unlisted", true)
    try require(first.records("com.example.unlisted"))
    first.everyApp = false
    try require(try !first.configuration().observes("com.example.unlisted"))
    try require(first.daily && first.computer && first.clipboardEnabled)
    let all = try first.configuration()
    try require(all.recordContent && all.recordActions && all.recordKeyboard && all.recordKeyboardText)
    // Without the first group nothing is watched, whatever the rules say.
    first.everyApp = true
    first.computer = false
    let none = try first.configuration()
    try require(first.readable && first.preferences.clipboard && !none.observes("com.apple.TextEdit") && !none.recordContent && !none.recordActions)
    try require(first.routes["interface"] == "off" && first.routes["typing"] == "off" && first.routes["clipboard"] == "paused")
    first.computer = true
    first.clipboardEnabled = false
    try require(try first.configuration().observes("com.apple.TextEdit") && first.routes["clipboard"] == "off")
    first.clipboardEnabled = true
    first.everyApp = false
    first.selectedApps = ["com.apple.Safari"]
    first.sites = DailySites(onlyListed: true, allowed: "BOOKS.invalid, a.invalid",
                             excluded: "private.books.invalid")
    let config = try first.configuration()
    try require(config.recordKeyboard && config.bundleIdentifiers == ["com.apple.Safari"])
    try require(first.sites.include == ["books.invalid", "a.invalid"] && first.clipboardEnabled && first.preferences.clipboard)
    try require(DailySites(onlyListed: true).problem != nil)
    try require(DailySites(excluded: "https://books.invalid/a").problem != nil)
    try require(DailySites(excluded: "private.books.invalid").problem == nil)
    // Records without a file of settings.
    try? FileManager.default.removeItem(at: first.root)
    try FileManager.default.createDirectory(at: first.root, withIntermediateDirectories: false,
                                             attributes: [.posixPermissions: 0o700])
    let previous = Live.Run(id: UUID(), started: Date(), label: "Example", bundle: bundle,
                            content: true, actions: true, mvp: true, scope: ["com.apple.TextEdit"], textClipboard: false,
                            keyboardCommands: true, keyboardText: true)
    let before = first.root.appendingPathComponent(previous.id.uuidString)
    try FileManager.default.createDirectory(at: before, withIntermediateDirectories: false)
    try PrivateFile.create(JSONEncoder().encode(previous), at: before.appendingPathComponent("run.json"))
    let next = Live(parent: parent)
    next.selectDaily()
    try require(next.selectedApps == ["com.apple.TextEdit"] && next.computer && !next.clipboardEnabled)
    try require(!next.everyApp && next.records("com.apple.TextEdit") && !next.records("com.apple.Safari"))
    try checkResident(parent)
    let lock = try PrivateFile.lock(first.root)
    defer { close(lock) }
    try next.preferences.save(first.root)
    for choice in [(false, true), (true, false), (true, true)] {
        (first.computer, first.clipboardEnabled) = choice
        try first.preferences.save(first.root)
        let restarted = Live(parent: parent)
        restarted.selectDaily()
        try require(first.preferences == restarted.preferences && restarted.computer == choice.0)
    }
    let path = first.root.appendingPathComponent(DailyPreferences.filename)
    try Data("damaged".utf8).write(to: path)
    let rejected = Live(parent: parent)
    rejected.selectDaily()
    try require((try? rejected.configuration()) == nil && !rejected.clipboardEnabled && !rejected.computer)
    print("PASS daily-scope, every application, exclusions, pause ends, keeper, clearing, and invalid settings")
}

/// Pure rules of the always-on parts. Registers nothing with the system.
/// Spec: runtime.md 承诺和目标, 权限, 常驻, 状态
@MainActor
private func checkResident(_ parent: URL) throws {
    func require(_ ok: Bool, line: Int = #line) throws {
        if !ok {
            FileHandle.standardError.write(Data("resident failed at \(line)\n".utf8))
            throw PrivateFile.invalid
        }
    }
    try require(!Resident.installed)
    // What should be recorded and is not shows in the menu bar.
    let fine = Live.badge(.recording, Live.trouble(missingAX: false, keyboard: .waitingForFocus, unwritten: false))
    try require(fine.title.isEmpty)
    for (missing, keys, unwritten) in [(true, .listening, false), (false, .inputMonitoringDenied, false), (false, .listening, true), (false, .registrationFailed, false)] as [(Bool, KeyboardStatus, Bool)] {
        let shown = Live.badge(.recording, Live.trouble(missingAX: missing, keyboard: keys, unwritten: unwritten))
        try require(shown.symbol != fine.symbol && !shown.title.isEmpty)
    }
    for phase in [Live.Phase.recording, .paused, .idle, .stopping] {
        for trouble in ["", "缺权限"] { try require(NSImage(systemSymbolName: Live.badge(phase, trouble).symbol, accessibilityDescription: nil) != nil) }
        try require(phase == .recording || phase == .stopping || Live.badge(phase, "").symbol != fine.symbol)
    }
    try checkStay(in: parent)
    let agent = Resident.plist("/Example/MacHistory")
    try require(agent["RunAtLoad"] as? Bool == true && agent["ProgramArguments"] as? [String] == ["/Example/MacHistory", "--ensure"])
    let now = Date()
    try require(PauseChoice.open.end(now) == nil && PauseChoice.hour.end(now) == now.addingTimeInterval(3600))
    for hour in [1, 12, 23] {
        let at = Calendar.current.date(bySettingHour: hour, minute: 30, second: 0, of: now)!
        let end = PauseChoice.tomorrow.end(at)!
        try require(Calendar.current.component(.hour, from: end) == 8 &&
                    Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: at),
                                                    to: Calendar.current.startOfDay(for: end)).day == 1)
    }
}

/// A whole session, whose permissions are taken away and come back. It looks
/// at nothing of this Mac: its only application is not there, and the readings
/// are made up.
/// Spec: runtime.md 承诺和目标, 权限, 状态
@MainActor
private func checkAccess(_ parent: URL) async throws {
    var interface = true, keys = true, asked = [String](), unread: Unread?
    let live = Live(parent: parent)
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    func reading(_ withKeys: Bool) -> CapturePermissions { CapturePermissions(accessibilityTrusted: interface, secureInput: false, inputMonitoring: withKeys ? keys : nil) }
    live.access = .init(source: .inProcess(bundleIdentifier: "example.none", permissionProvider: { reading(true) }), read: reading,
                        askForInterface: { asked.append("interface") }, askForKeys: { asked.append("keys"); return keys }, unread: { _ in unread })
    try DailyPreferences(apps: ["example.none"], computer: true, clipboard: false, sites: DailySites(), everyApp: false, excludedApps: []).savedFirst(live.root)
    let started = Live(parent: parent)
    started.access = live.access
    started.open()
    defer { started.finish() }
    func require(_ ok: Bool, _ name: String) throws {
        print(ok ? "PASS \(name)" : "FAIL \(name): \(started.phase), \(started.trouble), \(started.routes), asked \(asked)")
        if !ok { throw PrivateFile.invalid }
    }
    func wait(_ until: () -> Bool) async throws { for _ in 0..<60 where !until() { try await Task.sleep(nanoseconds: 50_000_000) } }
    func icon() -> String { Live.badge(started.phase, started.trouble).symbol }
    let fine = icon(), session = started.current
    try require(started.phase == .recording && started.trouble.isEmpty && asked.isEmpty && started.routes["interface"] == "recording", "with every permission nothing is asked for")
    (interface, keys) = (false, false)
    try await wait { !started.trouble.isEmpty }
    try await Task.sleep(nanoseconds: 1_500_000_000)
    try require(asked.isEmpty && icon() != fine && started.needsAccessibility && started.phase == .recording && started.current == session &&
                started.routes["interface"] == "noPermission" && started.routes["system"] == "recording" && (started.report["problems"] as? [String])?.first?.contains("Accessibility") == true,
                "one that is taken away while recording is shown and not asked for, and the rest goes on")
    (interface, keys) = (true, true)
    try await wait { started.trouble.isEmpty }
    try require(asked.isEmpty && icon() == fine && !started.needsAccessibility && started.routes["interface"] == "recording" && started.current == session, "and once it is back all is well again")
    // The window in front does not answer, or there is none.
    func health() -> [String: Any] { session.flatMap { try? Data(contentsOf: started.root.appendingPathComponent($0.uuidString + "/health.json")) }.flatMap(Records.row) ?? [:] }
    for (why, name, state, told) in [(Unread.failing, "unreadable", "limited", true), (.noWindow, "noWindow", "running", false)] {
        unread = why
        try await wait { (health()["routes"] as? [String: String])?["interface"] == name }
        try require(started.routes["interface"] == name && started.routes["mouse"] == "recording" && started.routes["typing"] == "recording" && health()["state"] as? String == state && !started.limited &&
                    ((started.report["problems"] as? [String])?.contains { $0.contains("cannot be read") } == true) == told && started.note.isEmpty && icon() == fine && asked.isEmpty,
                    "\(name) is told to an Agent as it is, not to the user, and the other routes go on")
    }
    unread = nil
    try await wait { (health()["routes"] as? [String: String])?["interface"] == "recording" }
    try require(started.routes["interface"] == "recording" && health()["state"] as? String == "running" && started.note.isEmpty, "and no longer than it lasts")
    started.finish()
    // Only the start of the app asks.
    (interface, keys) = (false, false)
    let next = Live(parent: parent)
    next.access = live.access
    next.open()
    defer { next.finish() }
    try await Task.sleep(nanoseconds: 600_000_000)
    try require(next.phase == .recording && asked == ["interface"], "the start of the app asks for one that is missing, and not for two at once")
    interface = true
    try await wait { asked.count > 1 }
    try await Task.sleep(nanoseconds: 600_000_000)
    try require(asked == ["interface", "keys"], "the other follows once that is there, and once")
}

private extension DailyPreferences {
    /// Helper
    func savedFirst(_ root: URL) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try save(root)
    }
}

/// What the keeper decides, over logins, crashes and the switch. The times
/// are only names here: nothing is registered and nobody logs out.
/// Spec: runtime.md 常驻
private func checkStay(in parent: URL) throws {
    // In a file there, not among the preferences of the user.
    guard let defaults = UserDefaults(suiteName: parent.appendingPathComponent("choices").path) else { throw PrivateFile.invalid }
    func at(_ session: String) -> Stay { Stay(session: session, defaults: defaults) }
    var failed = false
    func expect(_ about: String, _ session: String, _ open: Bool) {
        if at(session).shouldOpen != open { failed = true; print("FAIL \(about)") }
    }
    expect("it starts with the first login", "1", true)
    at("1").opened()
    expect("it comes back after a crash", "1", true)
    at("1").quitByUser()
    expect("it stays quit", "1", false)
    at("1").opened()
    expect("opened again in the same login, it comes back after a crash", "1", true)
    at("1").quitByUser()
    expect("it starts with the next login after it was quit", "2", true)
    at("2").opened()
    at("2").atLogin = false
    expect("it comes back after a crash without starting at login", "2", true)
    expect("it starts at login although that is off", "3", false)
    at("3").opened()
    at("3").quitByUser()
    expect("it stays quit without starting at login", "3", false)
    expect("and so with the next login", "4", false)
    at("4").opened()
    expect("the user has opened it again", "4", true)
    at("5").atLogin = true
    expect("starting at login is on again", "5", true)
    // Which login it is does not change while it lasts.
    let now = Stay.now.session
    if now != Stay.now.session || now.count < 38 || now.hasSuffix(" 0") { failed = true; print("FAIL the login is called \(now.count) characters") }
    if failed { throw PrivateFile.invalid }
    print("PASS starting at login, coming back after a crash and staying quit are told apart")
}
