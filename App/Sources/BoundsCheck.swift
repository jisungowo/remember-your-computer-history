import Foundation
import RecorderStore

/// `--check-session bounds`. What leaves the Mac, what a clearing leaves
/// behind and what an Agent is told. Synthetic records, a scripted writer and
/// a private socket. Runs every part and reports each one.
/// Helper
@MainActor
func checkBounds(in parent: URL) async throws {
    SummaryLevel.zone = .gmt
    var failed = false
    func report(_ name: String, _ problems: [String]) {
        failed = failed || !problems.isEmpty
        print(problems.isEmpty ? "PASS \(name)" : "FAIL \(name): \(problems.joined(separator: "; "))")
    }
    report("a window in which summaries were off all the time or at its end is not written by itself", try await reopened(parent.appendingPathComponent("Reopened")))
    report("rows from before summaries were on stay local, whatever file they are in", try await late(parent.appendingPathComponent("Late rows")))
    report("what one copy of the app switches off, no other sends", try await shared(parent.appendingPathComponent("Shared")))
    report("a pause lets the running summary finish and starts no other", try await held(parent.appendingPathComponent("Held")))
    report("reopening survives quitting before the next run", try await quit(parent.appendingPathComponent("Quit")))
    report("nothing is sent after a pause, a switch-off or a clearing during preparation", try await prepared(parent.appendingPathComponent("Prepared")))
    report("the state files are readable by the owner alone", try modes(parent.appendingPathComponent("Modes")))
    report("status separates not running from not reachable", try status(parent))
    report("a pause and an exclusion last until the user changes them", try choices(parent.appendingPathComponent("Choices")))
    for (name, part) in erasures { report(name, try await part(parent.appendingPathComponent("Erase " + name))) }
    if failed { throw PrivateFile.invalid }
}

/// Helper
func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: "2026-01-01T\(text)Z")! }
private let click = #"{"id":1,"kind":"mouse.click","timestamp":"2026-01-01T00:00:01Z","app":{"bundleIdentifier":"com.example.A"}}"#
let note = """
    ---
    title: Sample
    description: Sample.
    applications: [com.example.A]
    ---
    ## Memory summary
    The user did it.
    ## Recording summary
    It was done.
    ## Citations
    """

final class Script: @unchecked Sendable {
    var inputs = [String]()
    var during: (@MainActor () -> Void)?
    var failure: Error?
    /// It fails only where the request has this in it.
    var only: String?
    /// How it fails otherwise.
    var other: Error?
}

/// Helper
@discardableResult
func segment(_ run: URL, _ name: String, _ text: String? = nil) throws -> URL {
    let folder = run.appendingPathComponent("segments/" + name)
    try Live.Run.made(in: run)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    // In the first minute of its window.
    let row = click.replacingOccurrences(of: "2026-01-01T00:00", with: name.prefix(13) + ":" + name.dropFirst(14).prefix(2))
    try PrivateFile.create(Data(((text ?? row) + "\n").utf8), at: folder.appendingPathComponent("events.jsonl"))
    return folder
}

/// Helper
@MainActor
func pipeline(_ root: URL, _ script: Script) -> Summaries {
    Summaries(live: root.appendingPathComponent("Live"), memory: root.appendingPathComponent("Memory"),
              instructions: { ("Write.", "test") },
              choice: (saved: { true }, save: { _ in })) { _, input in
        script.inputs.append(input)
        await script.during?()
        if let failure = script.failure { throw failure }
        return Writing.Answer(text: note, model: "test")
    }
}

/// Mechanism: where summaries begin after they were off. Waits for processing.md.
@MainActor
private func reopened(_ root: URL) async throws -> [String] {
    let script = Script(), run = root.appendingPathComponent("Live/" + UUID().uuidString)
    let summaries = pipeline(root, script)
    var now = at("00:01:00")
    summaries.clock = { now }
    _ = await summaries.step(now)
    try segment(run, "2026-01-01T00-10-00Z")
    // Off from 00:12 to 00:37, so one window passed meanwhile and one had begun.
    now = at("00:12:00")
    summaries.enabled = false
    for name in ["00-20", "00-30"] { try segment(run, "2026-01-01T\(name)-00Z") }
    now = at("00:37:00")
    await summaries.work()
    summaries.enabled = true
    now = at("01:01:00")
    try segment(run, "2026-01-01T00-50-00Z")
    // A restart agrees.
    let restarted = pipeline(root, script)
    while await restarted.step(now) {}
    while await summaries.step(now) {}
    let sent = script.inputs.map { $0.components(separatedBy: "Time range: `").last?.prefix(20) ?? "" }
    return sent == ["2026-01-01T00:45:00Z", "2026-01-01T00:30:00Z"] ? [] : ["sent: \(sent)"]
}

/// Spec: privacy.md 承诺和目标
/// Spec: product.md 怎么用
@MainActor
private func late(_ root: URL) async throws -> [String] {
    let script = Script(), live = root.appendingPathComponent("Live"), run = live.appendingPathComponent(UUID().uuidString), files = FileManager.default
    let excerpts = root.appendingPathComponent("Memory/request")
    var handed = "", reply = note
    let summaries = Summaries(live: live, memory: root.appendingPathComponent("Memory"), instructions: { ("Write.", "test") },
                              choice: (saved: { true }, save: { _ in })) { _, input in
        script.inputs.append(input)
        await script.during?()
        return Writing.Answer(text: await MainActor.run { reply }, model: "test")
    }
    script.during = {
        guard let path = script.inputs.last?.split(separator: "\n").first(where: { $0.hasPrefix("| - /") })?.dropFirst(4) else { return }
        handed = (try? String(contentsOfFile: String(path), encoding: .utf8)) ?? "nothing"
        reply = note + "\n- " + path + "\n"
    }
    var now = at("00:01:00")
    summaries.clock = { now }
    summaries.enabled = false
    now = at("00:17:00")
    summaries.enabled = true
    func row(_ id: Int, _ seen: String, _ app: String, _ more: String) -> String {
        #"{"app":{"bundleIdentifier":"\#(app)","processIdentifier":7},"id":\#(id),"kind":"local.interface_snapshot","observed":{"at":"2026-01-01T\#(seen).000Z","tick":\#(id)},"timestamp":"2026-01-01T00:15:02Z","window":{"windowID":3},"ax":\#(more)}"#
    }
    // Seen before the first window, and written into its file.
    let rows = ["{damaged", row(1, "00:14:59", "com.example.Before", #"{"mode":"fullTree","text":"0 w\n\t1 earlier"}"#), row(2, "00:14:59", "com.example.A", #"{"mode":"fullTree","text":"0 w\n\t1 shown"}"#),
                row(3, "00:15:02", "com.example.A", #"{"mode":"rowEdits","edits":[{"at":2,"remove":0,"rows":["\tnew"]}]}"#)].joined(separator: "\n")
    let folder = try segment(run, "2026-01-01T00-10-00Z", rows)
    now = at("00:31:00")
    _ = await summaries.step(now)
    var problems = script.inputs.count == 1 ? [] : ["\(script.inputs.count) requests"]
    let input = script.inputs.last ?? ""
    if input.contains("com.example.Before") || input.contains(live.path) || !input.contains("com.example.A: 1") { problems.append("the request tells of earlier rows, or where they are") }
    if handed.contains("Before") || handed.contains("damaged") || handed.split(separator: "\n").count != 1 || !handed.contains("fullTree") || !handed.contains("shown") || !handed.contains("new") { problems.append("handed over: \(handed)") }
    if files.fileExists(atPath: excerpts.path) { problems.append("the copy stays") }
    let text = summaries.writtenForCheck.first.flatMap { try? String(contentsOf: $0.url, encoding: .utf8) } ?? ""
    if !text.contains(folder.path) || text.contains(excerpts.path) { problems.append("the summary refers to a copy that is gone") }
    return problems
}

/// Spec: privacy.md 承诺和目标
@MainActor
private func shared(_ root: URL) async throws -> [String] {
    final class Saved: @unchecked Sendable { var on = true }
    let saved = Saved(), script = Script(), run = root.appendingPathComponent("Live/" + UUID().uuidString)
    func copy() -> Summaries {
        let one = Summaries(live: root.appendingPathComponent("Live"), memory: root.appendingPathComponent("Memory"),
                            instructions: { ("Write.", "test") }, choice: (saved: { saved.on }, save: { saved.on = $0 })) { _, input in
            script.inputs.append(input)
            return Writing.Answer(text: note, model: "test")
        }
        one.clock = { at("00:21:00") }
        return one
    }
    let first = copy(), second = copy()
    _ = await first.step(at("00:00:30"))
    first.enabled = false
    try segment(run, "2026-01-01T00-00-00Z")
    await second.work()
    _ = await second.step(at("00:21:00"))
    return script.inputs.isEmpty && !second.enabled ? [] : ["\(script.inputs.count) requests by the other one"]
}

/// Mechanism: summaries during a pause. Waits for processing.md.
@MainActor
private func held(_ root: URL) async throws -> [String] {
    let script = Script(), run = root.appendingPathComponent("Live/" + UUID().uuidString)
    let summaries = pipeline(root, script)
    _ = await summaries.step(at("00:00:30"))
    for name in ["00-00", "00-20", "00-30"] { try segment(run, "2026-01-01T\(name)-00Z") }
    var paused = false
    summaries.held = { paused }
    summaries.clock = { at("00:46:00") }
    script.during = { paused = true }
    await summaries.work()
    var problems = [String]()
    if script.inputs.count != 1 { problems.append("\(script.inputs.count) summaries started, one was running at the pause") }
    if summaries.writtenForCheck.count != 1 { problems.append("the running summary did not finish") }
    script.during = nil
    await summaries.work()
    if script.inputs.count != 1 { problems.append("a summary started while paused") }
    paused = false
    await summaries.work()
    if script.inputs.count != 3 { problems.append("the held windows did not continue after the pause") }
    return problems
}

/// Mechanism: where summaries begin after they were off. Waits for processing.md.
@MainActor
private func quit(_ root: URL) async throws -> [String] {
    let script = Script(), run = root.appendingPathComponent("Live/" + UUID().uuidString)
    let first = pipeline(root, script)
    var now = at("00:00:30")
    first.clock = { now }
    _ = await first.step(now)
    first.enabled = false
    try segment(run, "2026-01-01T00-10-00Z")
    now = at("00:32:00")
    first.enabled = true
    // The app quits here. The next one looks at the files alone.
    let second = pipeline(root, script)
    while await second.step(at("00:46:00")) {}
    return script.inputs.isEmpty ? [] : ["\(script.inputs.count) windows from while summaries were off were sent"]
}

/// Spec: privacy.md 承诺和目标
@MainActor
private func prepared(_ root: URL) async throws -> [String] {
    var problems = [String]()
    for stop in ["pause", "switch", "clear"] {
        let folder = root.appendingPathComponent(stop), script = Script()
        try segment(folder.appendingPathComponent("Live/" + UUID().uuidString), "2026-01-01T00-10-00Z")
        let summaries = pipeline(folder, script)
        var paused = false
        summaries.held = { paused }
        summaries.clock = { at("00:00:30") }
        _ = await summaries.step(at("00:00:30"))
        // Everything has been chosen and read. The request comes next.
        summaries.ready = {
            switch stop {
            case "pause": paused = true
            case "switch": summaries.enabled = false
            default: summaries.dropping(at("00:05:00") ..< at("00:50:00"))
            }
        }
        _ = await summaries.step(at("00:45:00"))
        if !script.inputs.isEmpty { problems.append("sent after a \(stop)") }
    }
    return problems
}

/// Mechanism: the permission bits of the state files.
@MainActor
private func modes(_ root: URL) throws -> [String] {
    let files = FileManager.default
    try files.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let status = DailyStatus(root)
    status.begin()
    status.write("paused", force: true)
    return try files.contentsOfDirectory(atPath: root.path).compactMap { name in
        let mode = try files.attributesOfItem(atPath: root.appendingPathComponent(name).path)[.posixPermissions] as? Int
        return mode == 0o600 ? nil : "\(name) is \(String(mode ?? 0, radix: 8))"
    }
}

/// Spec: product.md 怎么用
private func status(_ parent: URL) throws -> [String] {
    var problems = [String]()
    // Something listens there but never answers a request.
    let path = parent.appendingPathComponent("s.sock").path
    let silent = Control.Server(path, answer: { _, _ in .failed("closing") })
    guard silent != nil else { return ["no test socket"] }
    chmod(path, 0)
    let pause = Assistant.call("mac_history_pause", [String: Any](), path: path, presence: { Presence(app: .unknown, recording: .unknown) })
    if !pause.failed || pause.text.contains("not running") { problems.append("a control request claims the app is not running") }
    chmod(path, 0o600)
    withExtendedLifetime(silent) {}
    return problems
}
