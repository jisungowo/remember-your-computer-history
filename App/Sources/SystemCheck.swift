import AppKit
import CoreGraphics
import Foundation
import RecorderCapture

/// `--check-session system`: the state of the computer, and the parts of
/// 没记到或只记到一部分 about pauses and permissions. Every reading is
/// supplied here. The Mac is neither locked nor put to sleep.
/// Spec: capture.md 记录项, 开关, 没记到或只记到一部分
@MainActor
func checkSystem(in parent: URL) throws {
    func require(_ ok: Bool, _ name: String) throws {
        print(ok ? "PASS \(name)" : "FAIL \(name)")
        if !ok { throw PrivateFile.invalid }
    }
    func rows(_ folder: URL, _ name: String) throws -> [[String: Any]] {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { return [] }
        return try data.split(separator: 10).map { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] ?? [:] }
    }
    func folder(_ name: String) throws -> URL {
        let url = parent.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return url
    }
    var session: [String: Any]? = ["kCGSSessionOnConsoleKey": true]
    var display: Bool? = false, broken: CGEventType?
    func source() -> SystemState.Source {
        SystemState.Source(idle: { group, type in type == broken ? -1 : (group == .hidSystemState ? 12.3456 : 7) },
                           session: { session }, displayAsleep: { display })
    }

    // Timers: which group, which kind of input, when, and whether it worked.
    let first = try folder("Timers"), status = DailyStatus(first)
    status.source = source()
    status.begin()
    broken = .scrollWheel
    status.sampleIdle(at: Date().addingTimeInterval(30))
    status.sampleIdle(at: Date().addingTimeInterval(61))
    var found = try rows(first, "system.jsonl").filter { $0["kind"] as? String == "system.idle" }
    let one = found.first?["idle"] as? [String: [String: Any]], two = found.last?["idle"] as? [String: [String: Any]]
    try require(found.count == 2 && one?["hid"]?["any"] as? Double == 12.346 && one?["session"]?["key"] as? Double == 7 &&
                Set(one?["hid"]?.keys.map { $0 } ?? []) == ["any", "key", "click", "move", "scroll"] && found[0]["missing"] == nil,
                "idle timers are kept by group and kind, once a minute")
    let gap = (found[1]["missing"] as? [[String: Any]])?.first
    try require(two?["hid"]?["scroll"] is NSNull && two?["hid"]?["any"] as? Double == 12.346 &&
                gap?["reason"] as? String == "readFailed" && gap?["count"] as? Int == 2, "a timer that fails is null and named, the others stay")
    try require(found.allSatisfy { row in
        let seen = row["observed"] as? [String: Any]
        return seen?["route"] as? String == "system" && seen?["tick"] as? Int != nil && (seen?["at"] as? String)?.count == 24
    }, "a timer reading says when it was read")
    broken = nil

    // A normal desktop has no lock key at all.
    func state(_ folder: URL) throws -> [String: String] {
        try rows(folder, "system.jsonl").last { $0["kind"] as? String == "system.state" }?["state"] as? [String: String] ?? [:]
    }
    try require(try state(first) == ["locked": "unknown", "displayAsleep": "no", "asleep": "no", "userAway": "no"],
                "no word about the lock is unknown, not unlocked")
    session = nil
    display = nil
    let blind = try folder("Blind"), dark = DailyStatus(blind)
    dark.source = source()
    dark.begin()
    try require(try state(blind) == ["locked": "unknown", "displayAsleep": "unknown", "asleep": "no", "userAway": "unknown"],
                "nothing readable is unknown for each state")
    session = ["kCGSSessionOnConsoleKey": true]
    display = false

    // Each state alone, announced on and off.
    for (on, off, name) in [(SystemState.lock, SystemState.unlock, "locked"),
                            (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification, "displayAsleep"),
                            (NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification, "asleep"),
                            (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification, "userAway")] {
        let place = try folder(name), log = DailyStatus(place)
        log.source = source()
        log.begin()
        let before = try state(place)
        log.hear(on)
        let during = try state(place), change = try rows(place, "system.jsonl").last
        log.hear(off)
        let after = try state(place)
        try require(during[name] == "yes" && after[name] == "no" && change?["change"] as? String == name &&
                    change?["announcement"] as? String == on.rawValue &&
                    during.filter { $0.key != name } == before.filter { $0.key != name }, "\(name) is recorded on its own")
    }
    session = ["kCGSSessionOnConsoleKey": true, "CGSSessionScreenIsLocked": true]
    let locked = try folder("LockedAtStart"), late = DailyStatus(locked)
    late.source = source()
    late.begin()
    try require(try state(locked)["locked"] == "yes", "a lock that is reported needs no announcement")
    session = ["kCGSSessionOnConsoleKey": true]

    // A pause by the user records nothing about the computer either, until
    // recording starts again. Stopping and updating come in between.
    let quiet = try folder("Quiet"), paused = DailyStatus(quiet)
    paused.source = source()
    paused.begin()
    let count = try rows(quiet, "system.jsonl").count, before = try rows(quiet, "health.jsonl").count
    paused.reasons = Live.pauseReasons(byUser: true, blocked: [NSWorkspace.willSleepNotification.rawValue])
    paused.quiet = true
    paused.suspend("paused")
    for name in [SystemState.lock, NSWorkspace.screensDidSleepNotification] { paused.hear(name) }
    paused.sampleIdle(at: Date().addingTimeInterval(600))
    paused.write("paused", force: true)
    // As in Live.stop, which has left the paused phase by then.
    paused.reasons = []
    paused.suspend("stopping")
    paused.suspend("stopped")
    let states = try rows(quiet, "health.jsonl").dropFirst(before)
    let final = try JSONSerialization.jsonObject(with: Data(contentsOf: quiet.appendingPathComponent("health.json"))) as? [String: Any]
    try require(try rows(quiet, "system.jsonl").count == count && states.count == 4 && final?["state"] as? String == "stopped" &&
                (states + [final ?? [:]]).allSatisfy { $0["system"] == nil && $0["reasons"] as? [String] == ["user"] },
                "nothing is recorded while the user has paused, nor when the session then ends")
    let again = try folder("Again"), resumed = DailyStatus(again)
    resumed.source = source()
    resumed.begin()
    resumed.hear(SystemState.lock)
    resumed.quiet = true
    resumed.suspend("paused")
    resumed.hear(SystemState.unlock)
    resumed.begin()
    try require(try state(again)["locked"] == "unknown", "what was announced before a pause is not taken for the state after it")

    // One word for a pause does not have to cover all of its causes.
    let user = Live.pauseReasons(byUser: true, blocked: [])
    let causes = [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification]
        .map { Live.pauseReasons(byUser: false, blocked: [$0.rawValue]) }
    try require(user == ["user"] && Live.pauseReasons(byUser: true, blocked: [NSWorkspace.willSleepNotification.rawValue]) == ["user"] && causes == [["asleep"], ["displayAsleep"], ["userAway"]] &&
                Live.pauseReasons(byUser: false, blocked: Set([NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification].map(\.rawValue)))
                    == ["asleep", "displayAsleep"], "each cause of a pause has its own name")
    let named = try folder("Named"), sleeping = DailyStatus(named)
    sleeping.source = source()
    sleeping.begin()
    sleeping.hear(SystemState.lock)
    sleeping.reasons = causes[0]
    sleeping.routes = ["interface": "recording", "typing": "noPermission"]
    sleeping.write("limited")
    let health = try rows(named, "health.jsonl").suffix(2)
    try require(health.last?["reasons"] as? [String] == ["asleep"] &&
                (health.last?["routes"] as? [String: String])?["typing"] == "noPermission" &&
                (health.last?["system"] as? [String: String])?["locked"] == "yes", "the health record names causes, routes and the lock")
    found = try rows(named, "health.jsonl")
    sleeping.write("limited")
    try require(try rows(named, "health.jsonl").count == found.count, "an unchanged state is not written again")

    // The routes themselves, before anything is recorded.
    let live = Live(parent: try folder("Live"))
    live.selectDaily()
    live.computer = false
    try require(live.routes["mouse"] == "off" && live.routes["clipboard"] == "paused" && live.routes["system"] == "paused" && live.routes.count == 7, "each route answers for itself")
}
