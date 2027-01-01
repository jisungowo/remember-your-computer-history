import AppKit
import RecorderCapture
import RecorderStore

/// A handover exists only while the incoming version is running. An update
/// keeps an explicit stop. Opening the app itself starts a new session.
struct DailyUpdate {
    struct Heartbeat: Decodable {
        let pid: Int32
        let state, updatedAt: String
        let needsAccessibility: Bool?
        let reasons: [String]
        /// A dark display or sleep ends by itself, and no such pause is handed on.
        var pausedByUser: Bool { state == "paused" && (reasons.isEmpty || reasons.contains("user")) }
        var time: Date? { ISO8601DateFormatter().date(from: updatedAt) }
    }

    static var appBuild: Int? {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).flatMap(Int.init)
    }

    struct Request {
        let pid: Int32
        let oldBuild: Int
        let previousID: UUID?
        let transaction: String

        init?(_ args: [String], idle: Bool = false) {
            guard args.count == (idle ? 3 : 4), let pid = Int32(args[0]), pid > 1,
                  let build = Int(args[1]), build > 0, let token = args.last,
                  let tx = UUID(uuidString: token), tx.uuidString.lowercased() == token.lowercased()
            else { return nil }
            let run = idle ? nil : UUID(uuidString: args[2])
            guard idle || run != nil else { return nil }
            self.pid = pid
            oldBuild = build
            previousID = run
            transaction = token
        }

        func matches(_ run: Live.Run, pid: Int32, incomingBuild: Int) -> Bool {
            self.pid == pid && previousID == run.id && oldBuild < incomingBuild && run.appBuild == oldBuild
        }

        // The old process may still report its original URL, even after a swap.
        // Inspect the displaced bundle, never the replacement at the live URL.
        func displacedBundle(in apps: URL, old: URL, executable: URL) -> URL? {
            let fixed = apps.appendingPathComponent("Mac History.app")
            let swap = apps.appendingPathComponent(".ch-swap-" + transaction + ".app")
            let oldPath = old.standardizedFileURL.path
            let execPath = executable.standardizedFileURL.path
            guard [fixed, swap].contains(where: { $0.path == oldPath }),
                  [fixed, swap].contains(where: { $0.appendingPathComponent("Contents/MacOS/MacHistory").path == execPath })
            else { return nil }
            return swap
        }

        func receiptURL(parent: URL) throws -> URL {
            let dir = parent.appendingPathComponent("Mac History/Updates")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            var st = stat()
            guard lstat(dir.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR,
                  st.st_uid == getuid(), st.st_mode & 0o022 == 0 else { throw PrivateFile.invalid }
            let url = dir.appendingPathComponent(transaction + ".json")
            guard lstat(url.path, &st) != 0, errno == ENOENT else { throw PrivateFile.invalid }
            return url
        }

        /// `stayed`: the version before was asked to quit and did not.
        func acknowledge(to url: URL, state: String, build: Int, stayed: Bool = false) throws {
            var values: [String: Any] = ["state": state, "pid": getpid(), "appBuild": build]
            if let previousID { values["previousRunID"] = previousID.uuidString }
            if stayed { values["stayed"] = true }
            let data = try JSONSerialization.data(withJSONObject: values)
            let tmp = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
            try PrivateFile.create(data, at: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            guard link(tmp.path, url.path) == 0 else { throw PrivateFile.invalid }
        }
    }

    let previous: Live.Run
    let pid: Int32
    let paused: Bool
    let missingAccessibility: Bool
    var scope: DailyPreferences
    let requested: Date

    // Reserve the live root before asking an idle app to quit. A busy
    // writer, a missing protection bit or any other lock error fails closed.
    static func reserveIdleRoot(_ root: URL) throws -> Int32 {
        try makeRoot(root)
        return try PrivateFile.lock(root)
    }

    /// The folder of the records is inside the one for the data, and that in the one for everything of this app.
    static func makeRoot(_ root: URL) throws {
        for folder in [root.deletingLastPathComponent().deletingLastPathComponent(), root.deletingLastPathComponent(), root] {
            if mkdir(folder.path, 0o700) != 0 && errno != EEXIST { throw PrivateFile.invalid }
        }
    }

    static func writerPresent(_ root: URL) -> Bool {
        do {
            let descriptor = try PrivateFile.lock(root)
            close(descriptor)
            return false
        } catch RecorderStoreError.io(let code) {
            return code == EWOULDBLOCK
        } catch { return false }
    }

    static func tail(_ root: URL, _ id: UUID) throws -> [Heartbeat] {
        let path = root.appendingPathComponent(id.uuidString).appendingPathComponent("health.jsonl")
        let fd = open(path.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw PrivateFile.invalid }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_uid == getuid(), st.st_nlink == 1,
              st.st_mode & S_IFMT == S_IFREG, st.st_mode & 0o077 == 0 else { throw PrivateFile.invalid }
        try file.seek(toOffset: UInt64(max(0, st.st_size - 8192)))
        let data = try file.read(upToCount: 8192) ?? Data()
        guard data.last == 10 else { throw PrivateFile.invalid }
        return try data.split(separator: 10).suffix(3).map { try JSONDecoder().decode(Heartbeat.self, from: Data($0)) }
    }

    init(previous: Live.Run, heartbeat: Heartbeat, now: Date) throws {
        guard previous.mvp == true, previous.bundle == DailyScope.bundle,
              previous.scope != nil, previous.textClipboard != nil, heartbeat.pid > 1,
              let time = heartbeat.time, (-5...90).contains(now.timeIntervalSince(time)),
              ["paused", "running", "limited"].contains(heartbeat.state)
        else { throw PrivateFile.invalid }
        self.previous = previous
        pid = heartbeat.pid
        paused = heartbeat.pausedByUser
        missingAccessibility = heartbeat.state == "limited" && heartbeat.needsAccessibility == true
        requested = now
        scope = try DailyPreferences(run: previous)
    }

    /// Called after the new process owns the writer lock. Old files are
    /// immutable from here on. Never append across an upgrade.
    func finish(_ root: URL, now: Date) throws -> (paused: Bool, gap: Double) {
        let folder = root.appendingPathComponent(previous.id.uuidString)
        let run = try JSONDecoder().decode(Live.Run.self, from: PrivateFile.read(folder.appendingPathComponent("run.json")))
        let tail = try Self.tail(root, previous.id)
        guard run == previous, tail.count == 3, tail.allSatisfy({ $0.pid == pid }),
              ["paused", "running", "limited"].contains(tail[0].state),
              tail[1].state == "stopping", tail[2].state == "stopped",
              let stopping = tail[1].time, let stopped = tail[2].time,
              stopping >= requested.addingTimeInterval(-1), stopped >= stopping,
              (-1...35).contains(now.timeIntervalSince(requested))
        else { throw PrivateFile.invalid }
        let segments = folder.appendingPathComponent("segments")
        let latest = try FileManager.default.contentsOfDirectory(atPath: segments.path)
            .filter { $0.wholeMatch(of: #/[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}-[0-9]{2}-[0-9]{2}Z/#) != nil }.max()
        guard let latest else { throw PrivateFile.invalid }
        let meta = try PrivateFile.read(segments.appendingPathComponent(latest).appendingPathComponent("metadata.json"))
        guard let fields = try JSONSerialization.jsonObject(with: meta) as? [String: Any],
              fields["id"] as? String == latest, fields["endedAt"] is String else { throw PrivateFile.invalid }
        // A pause can have ended meanwhile.
        return (tail[0].pausedByUser, max(0, now.timeIntervalSince(stopping)))
    }
}

@MainActor
extension Live {
    /// Takes the place of the version before. `connect` begins the summaries
    /// and answers AIs, and comes only once a pause is there again. The
    /// answer is how it went.
    func succeed(_ request: DailyUpdate.Request, idle: Bool, connect: () -> Void) async -> String {
        let state: String
        if idle {
            state = await replaceIdle(request) ? "idle" : "error"
            // It was open and not recording, which nobody can choose:
            // something kept it from it. Try again, as every launch does.
            if state == "idle" { open() }
        } else {
            await takeOver(request: request)
            state = phase == .paused ? "paused" : (phase == .recording ? (limited ? "limited" : "running") : "error")
        }
        if state != "error" { connect() }
        return state
    }

    /// This path does not call selectDaily, start or resume. Hold the writer
    /// lock during the wait so the old instance cannot start a new run.
    func replaceIdle(_ request: DailyUpdate.Request) async -> Bool {
        guard request.previousID == nil, !active, !transferring,
              let old = previousInstance(request.pid, request: request),
              let first = try? DailyUpdate.reserveIdleRoot(root) else { return false }
        defer { close(first) }
        guard !old.isTerminated, old.terminate() else { return false }
        for _ in 0..<200 {
            if old.isTerminated { break }
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return false }
        }
        stayed = !old.isTerminated
        guard old.isTerminated, !active, !transferring,
              flock(first, LOCK_UN) == 0,
              let second = try? PrivateFile.lock(root) else { return false }
        close(second)
        moveRecords()
        return true
    }

    /// Do not identify the old process by its name alone. The root lock is
    /// held for the whole session, even when paused.
    func previousInstance(_ pid: Int32, request: DailyUpdate.Request, run: Run? = nil) -> NSRunningApplication? {
        guard pid != getpid(), let old = NSRunningApplication(processIdentifier: pid),
              !old.isTerminated, old.bundleIdentifier == Bundle.main.bundleIdentifier,
              let url = old.bundleURL, let executable = old.executableURL,
              let build = DailyUpdate.appBuild else { return nil }
        let apps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications")
        guard request.pid == pid, request.oldBuild < build,
              let launched = old.launchDate, let currentLaunch = NSRunningApplication.current.launchDate,
              launched <= currentLaunch, let ownID = Bundle.main.bundleIdentifier,
              Bundle.main.bundleURL.standardizedFileURL.path == apps.appendingPathComponent("Mac History.app").path,
              let displaced = request.displacedBundle(in: apps, old: url, executable: executable),
              let info = Bundle(url: displaced)?.infoDictionary,
              info["CFBundleIdentifier"] as? String == ownID,
              info["CFBundleVersion"] as? String == String(request.oldBuild),
              info["CFBundleExecutable"] as? String == "MacHistory"
        else { return nil }
        if let run {
            guard request.matches(run, pid: pid, incomingBuild: build),
                  launched <= run.started.addingTimeInterval(1),
                  info["CFBundleShortVersionString"] as? String == run.appVersion else { return nil }
        } else if request.previousID != nil { return nil }
        return old
    }
}
