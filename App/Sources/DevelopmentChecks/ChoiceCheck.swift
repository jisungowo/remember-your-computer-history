import AppKit

/// A pause and an exclusion last until the
/// user changes them. Real sessions in a private folder, with both groups off,
/// so that nothing but the state of the system is written.
/// Spec: product.md 承诺和目标
/// Spec: capture.md 开关, 没记到或只记到一部分
@MainActor
func choices(_ root: URL) throws -> [String] {
    var problems = [String]()
    func open(_ name: String) throws -> Live {
        let place = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let live = Live(parent: place)
        live.selectDaily()
        return live
    }
    /// The app ends without a word and is started again.
    func again(_ live: Live, _ name: String) throws -> Live {
        let folder = live.root.appendingPathComponent("paused"), kept = try? Data(contentsOf: folder)
        live.finish()
        try? FileManager.default.removeItem(at: folder)
        if let kept { try kept.write(to: folder) }
        let next = try open(name)
        next.open()
        return next
    }
    func rows(_ live: Live) -> [String] {
        guard let id = live.current else { return [] }
        return ((try? String(contentsOf: live.root.appendingPathComponent(id.uuidString + "/system.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    // The last application of the list is taken out.
    let first = try open("List")
    (first.computer, first.clipboardEnabled, first.everyApp, first.selectedApps) = (false, false, false, ["com.example.A"])
    first.start()
    if first.phase != .recording { problems.append("a session without the two groups does not start") }
    first.setRecorded("com.example.A", false)
    if first.phase != .recording || first.routes["system"] != "recording" ||
        !first.selectedApps.isEmpty || !first.excludedApps.contains("com.example.A") {
        problems.append("the last exclusion is missing or an empty list ends the session")
    }
    first.finish()
    let reopened = try open("List")
    if reopened.everyApp || !reopened.selectedApps.isEmpty || !reopened.excludedApps.contains("com.example.A") {
        problems.append("the exclusion is not kept")
    }
    let run = reopened.latestRun()
    let beat = DailyUpdate.Heartbeat(pid: 99, state: "running", updatedAt: ISO8601DateFormatter().string(from: Date()), needsAccessibility: false, reasons: [])
    if run.map({ (try? DailyUpdate(previous: $0, heartbeat: beat, now: Date())) == nil }) ?? true { problems.append("an update cannot go on from an empty list") }

    // The display is dark already when the user pauses.
    let dark = try open("Dark")
    (dark.computer, dark.clipboardEnabled) = (false, false)
    dark.start()
    dark.workspace(NSWorkspace.screensDidSleepNotification)
    if dark.phase != .paused || dark.pausedByUser { problems.append("a dark display is not told from the user") }
    dark.pause()
    let count = rows(dark).count
    dark.workspace(NSWorkspace.screensDidWakeNotification)
    if dark.phase != .paused || !dark.pausedByUser || dark.pauseReasons != ["user"] { problems.append("the display ends the pause of the user") }
    if rows(dark).count != count { problems.append("the state of the display is recorded during a pause") }

    // Ended unexpectedly, or closed.
    let resumed = try again(dark, "Dark")
    if resumed.phase != .paused || !resumed.pausedByUser || resumed.resumeAt != nil || !rows(resumed).isEmpty { problems.append("a restart ends the pause") }
    resumed.change { resumed.everyApp = true }
    if resumed.phase != .paused { problems.append("another option ends the pause") }
    resumed.resume()
    let running = try again(resumed, "Dark")
    if running.phase != .recording { problems.append("the pause comes back after it was ended") }
    let end = Date().addingTimeInterval(3600)
    running.pause(until: end)
    let timed = try again(running, "Dark")
    if timed.phase != .paused || abs(timed.resumeAt?.timeIntervalSince(end) ?? 99) > 1 { problems.append("the end of a pause is lost") }
    timed.pause(until: Date().addingTimeInterval(-1))
    let over = try again(timed, "Dark")
    if over.phase != .recording { problems.append("a pause that is over goes on") }
    over.pause()
    over.finish()
    let asked = try open("Dark")
    asked.begin()
    if asked.phase != .recording { problems.append("the user cannot start again") }
    // A pause that no person made is not kept.
    asked.workspace(NSWorkspace.willSleepNotification)
    let woken = try again(asked, "Dark")
    if woken.phase != .recording { problems.append("sleep is kept as a pause of the user") }
    woken.finish()

    // What does not work is named, and nothing is said of what does.
    let words = try open("Words")
    (words.computer, words.clipboardEnabled) = (true, true)
    if !words.accessNote.contains("辅助功能") || words.accessNote.contains("照常") { problems.append("\(words.accessNote) does not name what is missing, or more than that") }
    words.clipboardEnabled = false
    if words.accessNote.contains("剪贴板") { problems.append("a clipboard that is off is said to be recorded") }

    // The same configured allowlist used by an installed session.
    let single = try open("Single")
    single.everyApp = false
    single.selectedApps = ["com.example.A"]
    single.computer = false
    if try single.configuration().observes("com.example.A") { problems.append("one application is recorded while its group is off") }
    single.computer = true
    let only = try single.configuration()
    if !only.observes("com.example.A") || only.observes("com.example.B") {
        problems.append("recording differs from the chosen application")
    }
    return problems
}
