import AppKit
import Foundation
import RecorderCapture
import RecorderStore

/// Called only from the private --check-session fixture. No system source.
/// Spec: runtime.md 更新
/// Spec: product.md 承诺和目标
@MainActor
func checkUpdate(in parent: URL) throws {
    func require(_ ok: Bool, _ line: Int = #line) throws {
        if !ok { print("Update check failed", line); throw PrivateFile.invalid }
    }
    let root = parent.appendingPathComponent("Mac History/Data.noindex/Records")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    let idleTx = UUID().uuidString
    guard let idle = DailyUpdate.Request(["123", "20", idleTx], idle: true) else { throw PrivateFile.invalid }
    try require(idle.previousID == nil && DailyUpdate.Request(["123", "20", idleTx]) == nil)
    let fixedURL = parent.appendingPathComponent("Mac History.app")
    let swappedURL = parent.appendingPathComponent(".ch-swap-" + idleTx + ".app")
    let elsewhere = parent.appendingPathComponent("Mac History 1.app")
    for path in [fixedURL, swappedURL, elsewhere] {
        let exec = path.appendingPathComponent("Contents/MacOS/MacHistory")
        let displaced = idle.displacedBundle(in: parent, old: path, executable: exec)
        try require(path == elsewhere ? displaced == nil : displaced?.path == swappedURL.path)
    }
    let reservation = try DailyUpdate.reserveIdleRoot(root)
    try require((try? DailyUpdate.reserveIdleRoot(root)) == nil)
    close(reservation)
    close(try DailyUpdate.reserveIdleRoot(root))
    let receipt = try idle.receiptURL(parent: parent)
    try idle.acknowledge(to: receipt, state: "idle", build: 21)
    let result = try JSONSerialization.jsonObject(with: Data(contentsOf: receipt)) as? [String: Any]
    try require(result?["state"] as? String == "idle" && result?["previousRunID"] == nil &&
                result?["appBuild"] as? Int == 21 && result?["pid"] as? Int32 == getpid())
    try require(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    let now = Date()
    // In the last one a pause ends by itself while the new version waits.
    for (begin, ends) in [("running", false), ("paused", false), ("limited", false), ("paused", true)] {
        let run = Live.Run(id: UUID(), started: now.addingTimeInterval(-60), label: "Synthetic", bundle: DailyScope.bundle,
                           content: true, actions: true, mvp: true, scope: ["com.apple.TextEdit"], textClipboard: false,
                           keyboardCommands: true, keyboardText: true)
        let tx = UUID().uuidString.lowercased()
        guard let request = DailyUpdate.Request(["123", "20", run.id.uuidString, tx]) else { throw PrivateFile.invalid }
        var incoming = run
        try require(!request.matches(incoming, pid: 123, incomingBuild: 21))
        incoming.appBuild = 20
        try require(request.matches(incoming, pid: 123, incomingBuild: 21))
        try require(!request.matches(incoming, pid: 124, incomingBuild: 21))
        try require(!request.matches(incoming, pid: 123, incomingBuild: 20))
        incoming.appBuild = 19
        try require(!request.matches(incoming, pid: 123, incomingBuild: 21))
        incoming.appBuild = 20
        try require(request.matches(incoming, pid: 123, incomingBuild: 21))
        try require(DailyUpdate.Request(["123", "20", run.id.uuidString, "../invalid"]) == nil)
        let fixed = parent.appendingPathComponent("Mac History.app")
        let swap = parent.appendingPathComponent(".ch-swap-" + tx + ".app")
        for url in [fixed, swap] {
            let executable = url.appendingPathComponent("Contents/MacOS/MacHistory")
            let old = request.displacedBundle(in: parent, old: url, executable: executable)
            try require(old?.path == swap.path)
        }
        try require(request.displacedBundle(in: parent, old: fixed, executable: parent) == nil)
        let receipt = try request.receiptURL(parent: parent)
        try request.acknowledge(to: receipt, state: begin, build: 21)
        let ack = try JSONSerialization.jsonObject(with: Data(contentsOf: receipt)) as? [String: Any]
        try require(ack?["previousRunID"] as? String == run.id.uuidString &&
                    ack?["pid"] as? Int32 == getpid() && ack?["state"] as? String == begin &&
                    ack?["appBuild"] as? Int == 21 && receipt.lastPathComponent == tx + ".json")
        try require((try? request.receiptURL(parent: parent)) == nil)
        let folder = root.appendingPathComponent(run.id.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try PrivateFile.create(JSONEncoder().encode(run), at: folder.appendingPathComponent("run.json"))
        let log = DailyStatus(folder)
        log.capture = ["written": 3, "pinned": 4]
        let lock = try PrivateFile.lock(root)
        let store = try SegmentStore(root: folder.appendingPathComponent("segments"))
        let config = CaptureConfiguration(bundleIdentifiers: ["com.apple.TextEdit"], recordContent: true)
        let capture = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: "com.apple.TextEdit") {
            CapturePermissions(accessibilityTrusted: true, secureInput: false)
        })
        try capture.start(at: now, pollingInterval: nil, initiallyPaused: begin == "paused")
        try require(capture.status.state == (begin == "paused" ? .paused : .running))
        log.needsAccessibility = begin == "limited"
        log.write(begin, force: true)
        try require(DailyUpdate.writerPresent(root))
        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("health.json"))) as? [String: Any]
        try require(saved?["capture"] as? [String: Int] == ["written": 3, "pinned": 4])
        let last = try DailyUpdate.tail(root, run.id).last!
        let plan = try DailyUpdate(previous: run, heartbeat: last, now: now)
        try require((try? DailyUpdate(previous: run, heartbeat: last, now: now.addingTimeInterval(600))) == nil)
        try require(plan.missingAccessibility == (begin == "limited"))
        for (reasons, paused) in [([], true), (["user"], true), (["displayAsleep"], false)] as [([String], Bool)] {
            let beat = DailyUpdate.Heartbeat(pid: last.pid, state: "paused", updatedAt: last.updatedAt, needsAccessibility: false, reasons: reasons)
            try require(try DailyUpdate(previous: run, heartbeat: beat, now: now).paused == paused)
        }
        try require(plan.scope.apps == ["com.apple.TextEdit"] && !plan.scope.clipboard && plan.scope.computer)
        // The incoming session starts only with exactly the restored scope.
        let live = Live(parent: parent.appendingPathComponent("Incoming"))
        live.selectDaily()
        live.apply(plan.scope)
        try require(live.preferences == plan.scope)
        try require((try? plan.finish(root, now: now)) == nil)
        if ends { log.write("running", force: true) }
        log.suspend("stopping")
        try capture.stop(at: now)
        try store.close(at: now)
        log.suspend("stopped")
        close(lock)
        try require(!DailyUpdate.writerPresent(root))
        let result = try plan.finish(root, now: now.addingTimeInterval(1))
        try require(result.paused == (begin == "paused" && !ends) && result.gap >= 0)
        let stop = try DailyUpdate.tail(root, run.id).last!
        try require((try? DailyUpdate(previous: run, heartbeat: stop, now: now)) == nil)
        log.suspend("error")
        try require((try? plan.finish(root, now: now)) == nil)
    }
    print("PASS idle without a run, busy lock refused, update with fixed and swapped paths, receipts, build and PID checks, paused, limited, stale, error, root lock and sealed store")
}

/// The whole way from the version before to the summaries of the new one: a
/// pause is there before they begin, what waits stays, and what the user has
/// asked for goes on.
/// Spec: runtime.md 更新
/// Spec: processing.md 什么时候写
@MainActor
func checkHandover(in parent: URL) async throws {
    func require(_ ok: Bool, _ line: Int = #line) throws {
        if !ok { print("Handover check failed", line); throw PrivateFile.invalid }
    }
    let files = FileManager.default, allowed = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
    for paused in [true, false] {
        // The version before has the records at the old place.
        let home = parent.appendingPathComponent(paused ? "Paused" : "Running"), root = home.appendingPathComponent("Mac History/Records"), now = Date()
        try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let live = Live(parent: home)
        try require(live.root.path == root.path)
        // A click of yesterday and one of an hour ago. The first was asked for, the other waits by itself.
        let yesterday = SummaryLevel.short.start(now.addingTimeInterval(-90_000)), today = SummaryLevel.short.start(now.addingTimeInterval(-3600)), memory = home.appendingPathComponent("Memory")
        for time in [yesterday, today] {
            try segment(root.appendingPathComponent(UUID().uuidString), String(SummaryInput.stamp(time).replacingOccurrences(of: ":", with: "-")), #"{"id":1,"kind":"mouse.click","timestamp":"\#(SummaryInput.stamp(time.addingTimeInterval(1)))","app":{"bundleIdentifier":"example.A"}}"#)
        }
        try files.createDirectory(at: memory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PrivateFile.create(Data(SummarySpan.text([SummarySpan(from: today), SummarySpan(from: yesterday, to: yesterday.addingTimeInterval(900), asked: true)]).utf8), at: memory.appendingPathComponent("since"))

        let run = Live.Run(id: UUID(), started: now.addingTimeInterval(-60), label: "Synthetic", bundle: DailyScope.bundle, content: true, actions: true, mvp: true,
                           scope: ["com.apple.TextEdit"], textClipboard: false, keyboardCommands: true, keyboardText: true)
        let folder = root.appendingPathComponent(run.id.uuidString)
        try files.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try PrivateFile.create(JSONEncoder().encode(run), at: folder.appendingPathComponent("run.json"))
        let log = DailyStatus(folder), lock = try PrivateFile.lock(root), store = try SegmentStore(root: folder.appendingPathComponent("segments"))
        let old = CaptureSession(configuration: CaptureConfiguration(bundleIdentifiers: ["com.apple.TextEdit"], recordContent: true), sink: store, source: .inProcess(bundleIdentifier: "com.apple.TextEdit") { allowed })
        try old.start(at: now, pollingInterval: nil, initiallyPaused: paused)
        log.write(paused ? "paused" : "running", force: true)
        var saved = try DailyPreferences(run: run)
        saved.keepDays = 30
        try saved.save(root)
        var gone = false
        live.instance = { _, _, _ in
            ({ gone }, {
                if !paused {
                    saved.keepDays = nil
                    guard (try? saved.save(root)) != nil else { return false }
                }
                log.suspend("stopping")
                guard (try? old.stop(at: Date())) != nil, (try? store.close(at: Date())) != nil else { return false }
                log.suspend("stopped")
                close(lock)
                gone = true
                return true
            })
        }
        live.access = .init(source: .inProcess(bundleIdentifier: "example.none", permissionProvider: { allowed }), read: { _ in allowed }, askForInterface: {}, askForKeys: { true })

        let script = Script()
        var began = 0
        guard let request = DailyUpdate.Request(["123", "20", run.id.uuidString, UUID().uuidString.lowercased()]) else { throw PrivateFile.invalid }
        let state = await live.succeed(request, idle: false) {
            began += live.active && gone && live.pausedByUser == paused ? 1 : 100
            let next = Summaries(live: live.root, memory: memory, instructions: { ("Write.", "test") }, choice: (saved: { true }, save: { _ in })) { _, input in
                script.inputs.append(input)
                return Writing.Answer(text: note, model: "test")
            }
            live.summaries = next
            next.begin()
        }
        while let task = live.summaries?.task { await task.value }
        let sent = script.inputs.filter { $0.contains("`15min`") }.compactMap { input in [yesterday, today].firstIndex { input.contains("Time range: `" + SummaryInput.stamp($0)) } }
        try require(live.root.path == home.path + "/Mac History/Data.noindex/Records" && !files.fileExists(atPath: root.path))
        try require(began == 1 && state == (paused ? "paused" : "running"))
        let restored = try DailyPreferences.load(live.root)
        try require(live.preferences == saved && restored == saved)
        // It says that the update is done. That is no warning.
        try require(live.updateMessage.hasPrefix("更新完成") && !live.updateFailed && !live.warns)
        try require(sent == (paused ? [0] : [1, 0]))
        // The user goes on, and what waited is written.
        live.resume()
        live.summaries?.tick()
        while let task = live.summaries?.task { await task.value }
        try require(script.inputs.filter { $0.contains("`15min`") }.count == 2)
        live.finish()
    }
    print("PASS the version before hands over a pause first, and then the summaries that wait and those that were asked for")
}

/// What 0.42.0 left one level higher goes into the folder that Spotlight does
/// not read, with everything that is in it, however often it is broken off.
/// Spec: runtime.md 更新
/// Spec: product.md 承诺和目标
func checkMove(in parent: URL) throws {
    func require(_ ok: Bool, _ line: Int = #line) throws {
        if !ok { print("Move check failed", line); throw PrivateFile.invalid }
    }
    let files = FileManager.default, base = parent.appendingPathComponent("Move/Mac History"), new = base.appendingPathComponent(DataFolder.name)
    let time = Date(timeIntervalSince1970: 1_767_225_600), own: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
    for name in ["Records", "Memory/resources"] { try files.createDirectory(at: base.appendingPathComponent(name), withIntermediateDirectories: true, attributes: own) }
    for hour in 0..<3 {
        let at = SummaryInput.stamp(time.addingTimeInterval(Double(hour) * 3600)), folder = base.appendingPathComponent("Records/" + UUID().uuidString)
        try segment(folder, String(at.replacingOccurrences(of: ":", with: "-")), #"{"id":1,"kind":"mouse.click","timestamp":"\#(at)","app":{"bundleIdentifier":"example.A"}}"#)
        try PrivateFile.create(Data("---\ntitle: A\ndescription: B\n---\n\nC\n".utf8), at: base.appendingPathComponent("Memory/resources/2026-01-01T0\(hour)-00-00-abcd-15min-memory-summary.md"))
        try StatisticsStore(folder: base.appendingPathComponent("Statistics")).put([.init(start: Limits.micros(time) + Int64(hour) * StatisticsStore.quarter, minutes: 3, state: .deleted)])
    }
    try SavedPrompt.save([SavedPrompt(id: UUID(), text: "One")], in: base)

    /// Records, summaries, statistics and prompts, and every file with what is in it.
    func counts() throws -> [Int] {
        let data = DataFolder.of(base), rows = Erase.run(data.appendingPathComponent("Records"), Erase.everything, apply: false)
        let lines = try StatisticsStore(folder: data.appendingPathComponent("Statistics")).files.map { try Data(contentsOf: $0).split(separator: 10).count }.reduce(0, +)
        return [rows.rows, rows.left.count, SummaryFile.list(data.appendingPathComponent("Memory/resources")).count, lines, try SavedPrompt.load(in: data).count]
    }
    func contents() throws -> [String: Data] {
        var out = [String: Data]()
        for folder in [base, new] {
            for path in files.enumerator(atPath: folder.path)?.compactMap({ $0 as? String }) ?? [] where !path.hasPrefix(DataFolder.name) {
                var folderToo: ObjCBool = false
                guard files.fileExists(atPath: folder.path + "/" + path, isDirectory: &folderToo), !folderToo.boolValue else { continue }
                try require(out.updateValue(try Data(contentsOf: folder.appendingPathComponent(path)), forKey: path) == nil)
            }
        }
        return out
    }
    let before = try counts(), whole = try contents()
    try require(before == [3, 0, 3, 3, 1] && DataFolder.of(base).path == base.path)

    // Somebody writes: nothing is touched.
    let writer = try PrivateFile.lock(base.appendingPathComponent("Records"))
    try require(!DataFolder.move(in: base) && DataFolder.of(base).path == base.path && !files.fileExists(atPath: new.path))
    close(writer)
    // One step cannot be done: those before it are taken back.
    chflags(base.appendingPathComponent("Records").path, UInt32(UF_IMMUTABLE))
    try require(!DataFolder.move(in: base))
    chflags(base.appendingPathComponent("Records").path, 0)
    try require(DataFolder.of(base).path == base.path && counts() == before)

    // It ends after any of the steps, and the next start goes on. So does the way back.
    for steps in 0...DataFolder.parts.count {
        try files.createDirectory(at: new, withIntermediateDirectories: true, attributes: own)
        for part in DataFolder.parts.prefix(steps) { try files.moveItem(at: base.appendingPathComponent(part), to: new.appendingPathComponent(part)) }
        try require(contents() == whole)
        try require(DataFolder.move(in: base) && DataFolder.of(base).path == new.path && counts() == before && contents() == whole)
        try require(DataFolder.parts.allSatisfy { !files.fileExists(atPath: base.appendingPathComponent($0).path) })
        // Once is enough.
        try require(DataFolder.move(in: base) && counts() == before)
        try require(DataFolder.moveBack(in: base) && DataFolder.of(base).path == base.path && !files.fileExists(atPath: new.path) && counts() == before)
    }
    try require(DataFolder.of(parent.appendingPathComponent("Nobody")).lastPathComponent == DataFolder.name)
    print("PASS records, summaries, statistics and prompts are as many after the move, also when it is broken off, and stay while somebody writes")
}

/// The version before is asked to quit and does not. It goes on, and the
/// installer is told why.
/// Spec: runtime.md 更新
@MainActor
func checkStaying(in parent: URL) async throws {
    func require(_ ok: Bool, _ line: Int = #line) throws { if !ok { print("Staying check failed", line); throw PrivateFile.invalid } }
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let live = Live(parent: parent), allowed = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
    try DailyUpdate.makeRoot(live.root)
    let run = Live.Run(id: UUID(), started: Date().addingTimeInterval(-60), label: "Synthetic", bundle: DailyScope.bundle, content: true, actions: true, mvp: true, scope: ["example.none"], textClipboard: false, keyboardCommands: true, keyboardText: true)
    let folder = live.root.appendingPathComponent(run.id.uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    try PrivateFile.create(JSONEncoder().encode(run), at: folder.appendingPathComponent("run.json"))
    DailyStatus(folder).write("running", force: true)
    let lock = try PrivateFile.lock(live.root)
    defer { close(lock) }
    live.instance = { _, _, _ in ({ false }, { true }) }
    live.access = .init(source: .inProcess(bundleIdentifier: "example.none", permissionProvider: { allowed }), read: { _ in allowed }, askForInterface: {}, askForKeys: { true })
    guard let request = DailyUpdate.Request(["123", "20", run.id.uuidString, UUID().uuidString.lowercased()]) else { throw PrivateFile.invalid }
    // A broken retention setting must not become "keep forever". Leave
    // both the old writer and the unreadable file alone.
    let file = live.root.appendingPathComponent(DailyPreferences.filename)
    let broken = Data("{".utf8)
    try PrivateFile.create(broken, at:file)
    let incoming = Live(parent:parent)
    var askedToQuit = false, started = false
    incoming.instance = { _, _, _ in ({ false }, { askedToQuit = true; return false }) }
    incoming.access = live.access
    let refused = await incoming.succeed(request, idle:false) { started = true }
    let intact = try PrivateFile.read(file)
    try require(refused == "error" && incoming.updateFailed && !incoming.readable &&
                !askedToQuit && !started && !incoming.active && intact == broken)
    try FileManager.default.removeItem(at:file)

    var waited: UInt64 = 0
    live.waitForExit = { waited += $0 }
    var connected = false
    let state = await live.succeed(request, idle: false) { connected = true }
    let receipt = parent.appendingPathComponent("receipt.json")
    try request.acknowledge(to: receipt, state: state, build: 21, stayed: live.stayed)
    let told = Records.row(try PrivateFile.read(receipt))
    try require(waited == 10_000_000_000)
    try require(state == "error" && !connected && !live.active && told?["stayed"] as? Bool == true)
    print("PASS a version that does not quit goes on, and the installer is told that it stayed")
}

/// Another process of ours has a sheet, or an alert, open and is asked to quit
/// as an update, the system or a user does it.
/// Spec: runtime.md 更新
@MainActor
func checkQuit() async throws {
    for name in ["quit-sheet", "quit-alert"] {
        var template = Array("/private/tmp/ch-trial-XXXXXXXX".utf8CString)
        guard let made = mkdtemp(&template) else { throw PrivateFile.invalid }
        let folder = URL(fileURLWithPath: String(cString: made)), process = Process(), ready = folder.appendingPathComponent("open")
        defer { if process.isRunning { process.terminate() }; try? FileManager.default.removeItem(at: folder) }
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--check-session", name]
        process.currentDirectoryURL = folder
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: ready.path) { try await Task.sleep(nanoseconds: 50_000_000) }
        guard FileManager.default.fileExists(atPath: ready.path), let other = NSRunningApplication(processIdentifier: process.processIdentifier), other.terminate() else { print("FAIL \(name) did not open"); throw PrivateFile.invalid }
        for _ in 0..<100 where process.isRunning { try await Task.sleep(nanoseconds: 50_000_000) }
        guard !process.isRunning, process.terminationStatus == 0 else { print("FAIL \(name): asked to quit, it stays"); throw PrivateFile.invalid }
    }
    print("PASS the app quits when it is asked to, also with a sheet or an alert open")
}

/// Helper
@MainActor
func openSomething(alert: Bool) async throws {
    Quit.listen()
    let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
    window.alphaValue = 0
    window.isReleasedWhenClosed = false
    window.orderFrontRegardless()
    let ready = URL.currentDirectory().appendingPathComponent("open")
    if alert {
        let box = NSAlert()
        box.window.alphaValue = 0
        let timer = Timer(timeInterval: 0.3, repeats: false) { _ in try? Data().write(to: ready) }
        RunLoop.main.add(timer, forMode: .common)
        box.runModal()
    } else {
        // One on top of the other, as the settings with an editor.
        let sheets = (0..<2).map { _ in NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.titled], backing: .buffered, defer: false) }
        window.beginSheet(sheets[0]) { _ in }
        sheets[0].beginSheet(sheets[1]) { _ in }
        guard window.attachedSheet != nil, sheets[0].attachedSheet != nil else { throw PrivateFile.invalid }
        try Data().write(to: ready)
    }
    try await Task.sleep(nanoseconds: 30_000_000_000)
    throw PrivateFile.invalid
}
