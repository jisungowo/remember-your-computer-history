import Foundation

/// What can be told about the app from outside while it does not answer. Not
/// reached is not the same as not running, and neither is not recording.
struct Presence: Equatable {
    enum App: String { case running, notRunning = "not running", unknown }
    enum Recording: String { case no, unknown }
    let app: App, recording: Recording
    /// What the recorder last wrote down about itself, and when. It can have changed since.
    var last: (state: String, at: String)? = nil
    static func == (a: Self, b: Self) -> Bool { a.app == b.app && a.recording == b.recording }

    /// `open`: how many copies of the app are seen, nil if nobody can look.
    static func look(_ root: URL, now: Date = Date(), open: () -> Int? = Self.open) -> Presence {
        // Whoever records says so every half minute.
        let beats = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).filter { UUID(uuidString: $0) != nil }.compactMap { name -> DailyUpdate.Heartbeat? in
            (try? PrivateFile.read(root.appendingPathComponent(name + "/health.json"))).flatMap { try? JSONDecoder().decode(DailyUpdate.Heartbeat.self, from: $0) }
        }
        let last = beats.filter { beat in
            guard let time = beat.time, (-5...90).contains(now.timeIntervalSince(time)), beat.pid > 1 else { return false }
            return kill(beat.pid, 0) == 0 || errno == EPERM
        }.max { $0.updatedAt < $1.updatedAt }
        let known = last.flatMap { beat in ["running": "recording", "limited": "recording", "paused": "paused"][beat.state].map { (state: $0, at: beat.updatedAt) } }
        if let known { return Presence(app: .running, recording: .unknown, last: known) }
        let seen = open()
        return Presence(app: seen.map { $0 > 0 ? .running : .notRunning } ?? .unknown, recording: seen == 0 ? .no : .unknown)
    }

    /// Some programs may not look at the processes of this Mac.
    static func open() -> Int? {
        let list = Tool.run("/bin/ps", ["-axww", "-o", "pid=,uid=,comm="], limit: 5)
        guard list.status == 0, list.text.contains("\(getpid()) ") else { return nil }
        return Installer.processes().filter { $0.value.program == Installer.plain(InstallPlace.program(InstallPlace.real.app).path) }.count
    }
}
