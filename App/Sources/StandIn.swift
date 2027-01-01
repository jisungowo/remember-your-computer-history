import Foundation

/// Takes the part of the recorder in the checks of the installer: a process of
/// its own at the installed path, that writes what the installer looks at and
/// records nothing. It only runs in a home made for the checks. What it does
/// wrong on request stands in the file `behaviour` there.
enum StandIn {
    static func open(_ place: InstallPlace) -> ([String], Bool) -> Bool {
        { arguments, _ in
            let process = Process()
            process.executableURL = InstallPlace.program(place.app)
            process.arguments = ["--stand-in", place.home.path] + arguments
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            return (try? process.run()) != nil
        }
    }

    nonisolated(unsafe) private static var asked = false

    static func run(_ arguments: [String]) -> Never {
        guard let home = arguments.first, let place = InstallPlace(synthetic: home) else { exit(2) }
        // Never left behind by a check that failed.
        alarm(600)
        func read(_ name: String) -> String { ((try? String(contentsOf: place.home.appendingPathComponent(name), encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        func write(_ file: URL, _ value: [String: Any]) { try? PrivateFile.replace(file, with: JSONSerialization.data(withJSONObject: value)) }
        let build = ((Bundle(url: place.app)?.infoDictionary ?? [:])["CFBundleVersion"] as? String).flatMap(Int.init) ?? 0
        let given = Array(arguments.dropFirst()), behaviour = read("behaviour")
        var pause: URL { place.records.appendingPathComponent("paused") }
        /// The first time as the check wants it. From then on as it was left.
        var kept = read("state").isEmpty ? "running" : read("state")
        if given.first != nil, kept != "idle" { kept = FileManager.default.fileExists(atPath: pause.path) ? "paused" : "running" }
        var told: (file: URL, value: [String: Any])?
        /// Its session, unless it is only open.
        func record(_ state: String, after previous: String? = nil) {
            guard state != "idle" else { return }
            // One at a time, as long as it runs.
            guard (try? place.folder(place.records)) != nil, (try? PrivateFile.lock(place.records)) != nil else { return }
            if state == "paused" { try? PrivateFile.replace(pause, with: Data("2099-01-01T00:00:00Z\n".utf8)) } else { try? FileManager.default.removeItem(at: pause) }
            let id = UUID().uuidString, folder = place.records.appendingPathComponent(id)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            var run: [String: Any] = ["id": id, "mvp": true, "bundle": DailyScope.bundle, "appBuild": build]
            run["previousRunID"] = previous
            write(folder.appendingPathComponent("run.json"), run)
            told = (folder.appendingPathComponent("health.json"), ["pid": Int(getpid()), "state": state, "needsAccessibility": false, "reasons": state == "paused" ? ["user"] : []])
            beat()
        }
        func beat() { if let (file, value) = told { write(file, value.merging(["updatedAt": ISO8601DateFormatter().string(from: Date())]) { _, new in new }) } }
        func answer(_ step: String, _ state: String, _ previous: String? = nil, build own: Int? = nil, stayed: Bool = false) {
            var value: [String: Any] = ["state": state, "pid": Int(getpid()), "appBuild": own ?? build]
            value["previousRunID"] = previous
            if stayed { value["stayed"] = true }
            write(place.updates.appendingPathComponent(step + ".json"), value)
        }
        switch given.first {
        case "--continue-update"?, "--update-idle"?:
            let recording = given[0] == "--continue-update"
            guard given.count == (recording ? 5 : 4), let old = Int32(given[1]), let step = given.last else { exit(2) }
            let previous = recording ? given[3] : nil
            if behaviour == "refuses" { answer(step, "error", previous); exit(0) }
            if behaviour == "sees it stay" { answer(step, "error", previous, stayed: true); exit(0) }
            kill(old, SIGTERM)
            while kill(old, 0) == 0 { usleep(20_000) }
            let before = place.records
            DataFolder.move(in: place.base)
            if before.path != place.records.path {
                // The fixture must exercise the move before a simulated crash.
                try? Data(String(build).utf8).write(to: place.home.appendingPathComponent("moved"))
            }
            if behaviour == "dies" { exit(1) }
            if behaviour == "hangs" {
                // It got as far as taking the records.
                _ = try? PrivateFile.lock(place.records)
                // It takes its time to go, and looks what stands in its place by then.
                signal(SIGTERM) { _ in StandIn.asked = true }
                while !asked { usleep(20_000) }
                sleep(1)
                try? Data(String((try? Installer(place).version(place.app).build) ?? 0).utf8).write(to: place.home.appendingPathComponent("ended"))
                exit(0)
            }
            let state = behaviour == "forgets the pause" ? "running" : kept
            record(state, after: previous)
            answer(step, recording ? state : "idle", previous, build: behaviour == "says something else" ? build + 1 : nil)
        default: record(kept)
        }
        while true { sleep(10); beat() }
    }
}
