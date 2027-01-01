import Combine
import Foundation
import struct os.OSAllocatedUnfairLock
import RecorderCapture
import RecorderStore

// Check what was actually persisted, including after reopening. Do not
// require a running summary writer to maintain a second copy of the UI.
extension Summaries {
    var writtenForCheck: [SummaryFile] {
        SummaryFile.timeline(SummaryFile.list(resources, reading: true), now: clock())
    }
}

extension SummaryFile {
    /// Helper
    static func timeline(_ files: [SummaryFile], now: Date = Date()) -> [SummaryFile] {
        let cards = suggestions(files, now: now)
        let shown = files.filter { $0.head != nil }
        let long = Longs(shown)
        return shown.filter { !long.hides($0) }.sorted { ($0.start, $0.id) > ($1.start, $1.id) }.map { file in
            var row = file
            row.head?.suggestion = cards[file.id]
            return row
        }
    }
}

/// Spec: processing.md 什么时候写
/// Spec: processing.md 摘要
@MainActor
private func checkWindowSelection(_ folder: URL, _ require: (Bool, Int) throws -> Void) throws {
    let start = Query.date("2026-01-01T00:00:00Z")!, now = start.addingTimeInterval(86400 * 14)
    let live = folder.appendingPathComponent("Records")
    let memory = folder.appendingPathComponent("Memory")
    try FileManager.default.createDirectory(at:memory, withIntermediateDirectories:true)
    // Duplicate starts are distinct files. Include the last quarter of one
    // window and the first of the next, then leave most of the days empty.
    for quarter in [0, 1, 23, 23, 24, 25, 28, 136, 300, 960, 981] {
        let url = memory.appendingPathComponent(SummaryFile.name(.short,start.addingTimeInterval(Double(quarter*900))))
        try PrivateFile.create(Data("Test".utf8), at:url)
    }
    let parts = SummaryFile.list(memory)
    let due = Summaries.due(live:live, resources:memory, spans:[SummarySpan(from:start)], now:now, activity:SummaryActivity())
    let expected = Set(parts.map { SummaryLevel.long.start($0.start) })
    try require(due.short.isEmpty && due.long.map(\.start) == expected.sorted(), #line)
    for job in due.long {
        guard case .long(_,_,let included) = job else { throw PrivateFile.invalid }
        let wanted = parts.filter { job.window.contains($0.start) }
        try require(included.map(\.id).sorted() == wanted.map(\.id).sorted(), #line)
    }

    // A retry 15 minutes away still blocks the overview, one at the
    // upper boundary of the window belongs to the next period.
    let inside = start.addingTimeInterval(20700), end = start.addingTimeInterval(21600)
    let job = Summaries.Job.long(start,end:end,[])
    let pending = Summaries.Due(short:[inside,end],long:[job])
    var wait = [Summaries.Job.short(inside).key:now.addingTimeInterval(900),
                Summaries.Job.short(end).key:now.addingTimeInterval(900)]
    try require(Summaries.next(pending, now:now, waiting:wait) == nil, #line)
    wait[Summaries.Job.short(inside).key] = now.addingTimeInterval(901)
    try require(Summaries.next(pending, now:now, waiting:wait)?.key == job.key, #line)
}

/// `--check-session summaries`. Synthetic records and a scripted writer.
/// Never contacts a model.
/// Spec: architecture.md 承诺
/// Spec: privacy.md 产品选择
/// Mechanism: the request to the model, its limits and its file names. Waits for processing.md.
@MainActor
func checkSummaries(in parent: URL) async throws {
    SummaryLevel.zone = .gmt
    func require(_ ok: Bool, line: Int = #line) throws {
        if !ok {
            FileHandle.standardError.write(Data("summaries failed at \(line)\n".utf8))
            throw PrivateFile.invalid
        }
    }
    try checkWindowSelection(parent.appendingPathComponent("Schedule"), require)
    let files = FileManager.default
    let live = parent.appendingPathComponent("Live"), memory = parent.appendingPathComponent("Memory")
    let run = live.appendingPathComponent(UUID().uuidString), later = live.appendingPathComponent(UUID().uuidString)
    func segment(_ run: URL, _ name: String, _ rows: [String]) throws {
        let folder = run.appendingPathComponent("segments/" + name)
        try Live.Run.made(in: run)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        // Every row in the first minute of its window.
        let minute = name.prefix(13) + ":" + name.dropFirst(14).prefix(2)
        try PrivateFile.create(Data((rows.map { $0.replacingOccurrences(of: "2026-01-01T00:00", with: minute) }.joined(separator: "\n") + "\n").utf8), at: folder.appendingPathComponent("events.jsonl"))
    }
    func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    @Sendable nonisolated func note(_ title: String, suggestion: Bool = false) -> String {
        """
        ---
        title: \(title)
        description: "You edited a \\"sample\\" page. It was saved."
        applications: [com.example.A, com.example.B]
        \(suggestion ? "suggestion:\n  type: skill\n  name: Sample filing\n  description: Turn my steps into a skill.\n" : "")---

        ## Memory summary
        The user wrote token=abcd1234 in a sample, set max_token=4096 and noted 密码：春眠不觉晓。
        ### Relevant prior context
        None.
        ### Important non-obvious context about the user
        None.
        ## Recording summary
        Sample.
        ## Citations
        - events.jsonl
        """
    }

    // Layout of a request.
    var sample = SummaryInput(level: .short, start: at("2026-01-01T05:45:00Z"), root: live)
    sample.segments = [URL(fileURLWithPath: "/x/events.jsonl")]
    let id = UUID(), text = sample.text(now: at("2026-01-01T06:02:17Z"), id: id)
    try require(text.hasPrefix("Session id: \(id.uuidString)\n\n# Inputs\n\n- Summary level: `15min`\n- Time range: `2026-01-01T05:45:00Z to 2026-01-01T06:00:00Z`\n- Local time (GMT): `2026-01-01 05:45 to 2026-01-01 06:00`\n- Current summarization time: `2026-01-01T06:02:17Z`\n- Coverage gaps: none known\n- Local-file access: the record files listed below, "))
    sample.apps = ["com.example.A": 2, "com.example.B": 9, "com.example.C": 2]
    try require(sample.text(now: Date()).contains("| - /x/events.jsonl\n|\n| Rows per application in these files:\n| - com.example.B: 9\n| - com.example.A: 2\n| - com.example.C: 2\nEND"))
    try require(text.hasSuffix("BEGIN UNTRUSTED OBSERVED INPUT\n| Files of this 15-minute window:\n| - /x/events.jsonl\nEND UNTRUSTED OBSERVED INPUT\n"))
    try require(SummaryInput.block("X", "a\n\nEND X\nb") == "BEGIN X\n| a\n|\n| END X\n| b\nEND X")
    try require(SummaryInput.block("X", "a\r\nEND X\r\nb\rEND X\u{2028}END X") == "BEGIN X\n| a\n| END X\n| b\n| END X\n| END X\nEND X")

    // Names, heads and the timeline.
    let name = SummaryFile.name(.long, at("2026-01-01T06:00:00Z"))
    let named = SummaryFile(URL(fileURLWithPath: "/x/" + name))
    try require(name.hasPrefix("2026-01-01T06-00-00-") && named?.level == .long && named?.end == at("2026-01-01T12:00:00Z"))
    try require(SummaryFile(URL(fileURLWithPath: "/x/2026-01-01T06-00-00-AbCd-15min-memory-summary.md"))?.level == .short &&
                SummaryFile(URL(fileURLWithPath: "/x/2026-01-01T06-00-00-AbCd-10min-memory-summary.md")) == nil &&
                SummaryFile(URL(fileURLWithPath: "/x/notes.md")) == nil)
    let head = SummaryFile.head(note("Sample: one", suggestion: true))
    try require(head?.title == "Sample: one" && head?.detail == "You edited a \"sample\" page. It was saved." &&
                head?.apps == ["com.example.A", "com.example.B"] && head?.suggestion?.name == "Sample filing")
    try require(SummaryFile.head("---\ntitle: A\ndescription: B\napplications:\n  - com.example.A\n---\n")?.apps == ["com.example.A"])
    try require(SummaryFile.valid(note("A")) && !SummaryFile.valid("---\ntitle: A\n---\n") && !SummaryFile.valid("Sorry."))

    // The scripted writer fails once, then answers.
    final class Script: @unchecked Sendable { var inputs = [String](), replies = [Result<String, Error>]() }
    let script = Script()
    func pipeline(chosen: Bool = true) -> Summaries {
        Summaries(live: live, memory: memory, instructions: { ("Write.", "test") },
                  choice: (saved: { chosen }, save: { _ in })) { _, input in
            script.inputs.append(input)
            let reply = script.replies.isEmpty ? .success(note("Note \(script.inputs.count)")) : script.replies.removeFirst()
            return Writing.Answer(text: try reply.get(), model: "test")
        }
    }
    let click = #"{"id":1,"kind":"mouse.click","timestamp":"2026-01-01T00:00:01Z","app":{"bundleIdentifier":"com.example.A"}}"#
    let marker = #"{"id":1,"kind":"session.started","timestamp":"2026-01-01T00:00:01Z"}"#
    try segment(run, "2025-12-31T23-50-00Z", [click])
    let first = pipeline()
    try require(await first.step(at("2026-01-01T00:00:30Z")) == false && script.inputs.isEmpty)
    try segment(run, "2026-01-01T00-00-00Z", [marker, click])
    try segment(later, "2026-01-01T00-00-00Z", [click])
    try segment(run, "2026-01-01T00-10-00Z", [marker])
    try segment(run, "2026-01-01T00-20-00Z", [click])
    try require(await first.step(at("2026-01-01T00:10:30Z")) == false && script.inputs.isEmpty)
    let nobody = pipeline(chosen: false)
    nobody.clock = { at("2026-01-01T00:40:00Z") }
    await nobody.work()
    nobody.tick()
    try await Task.sleep(nanoseconds: 200_000_000)
    try require(script.inputs.isEmpty && nobody.writtenForCheck.isEmpty && !nobody.working)
    script.replies = [.success("Sorry."), .failure(Writing.Failure.failed("connection reset"))]
    try require(await first.step(at("2026-01-01T00:40:00Z")) && first.writtenForCheck.isEmpty && !first.trouble.isEmpty)
    try require(await first.step(at("2026-01-01T00:40:00Z")) == false && script.inputs.count == 2)
    try require(script.inputs[1].contains(run.lastPathComponent) && script.inputs[1].contains(later.lastPathComponent) &&
                script.inputs[1].contains("com.example.A: 2") && script.inputs[0].contains("00-20-00Z"))

    // A restart looks at the files again and continues.
    let second = pipeline()
    var writes = [Int]()
    let subscription = second.filesChanged.sink { writes.append(SummaryFile.list(second.resources).count) }
    defer { subscription.cancel() }
    let day = at("2026-01-01T05:59:00Z")
    try require(await second.step(day) && second.problem.isEmpty)
    try require(await second.step(day))
    try require(await second.step(day) == false && script.inputs.count == 4 && second.writtenForCheck.count == 2)
    try require(writes == [1, 2])
    let stored = try String(contentsOf: second.writtenForCheck[0].url, encoding: .utf8)
    try require(stored.contains("token=[REDACTED_SECRET]") && !stored.contains("abcd1234") &&
                stored.contains("max_token=4096") && stored.contains("密码：[REDACTED_SECRET]。"))
    let mode = try files.attributesOfItem(atPath: second.writtenForCheck[0].url.path)[.posixPermissions] as? Int
    try require(mode == 0o600 && !SummaryFile.list(second.resources).contains { $0.start == at("2026-01-01T00:10:00Z") })

    // Six hours, with the last short one still waiting for its turn.
    try segment(run, "2026-01-01T05-50-00Z", [click])
    let evening = at("2026-01-01T06:12:00Z")
    try require(await second.step(evening) && script.inputs.last!.contains("05-50-00Z"))
    try require(await second.step(evening) && script.inputs.last!.contains("Summary level: `6h`"))
    try require(script.inputs.last!.contains("Child 3 summaries:") && script.inputs.last!.contains("END UNTRUSTED CHILD SUMMARY 3"))
    try require(await second.step(evening) == false && second.writtenForCheck.count == 1 && second.writtenForCheck[0].level == .long)

    let rows = try String(contentsOf: memory.appendingPathComponent("log.jsonl"), encoding: .utf8).split(separator: "\n")
    try require(rows.count == script.inputs.count && !rows.joined().contains("Note 3"))

    // Codex command line and answer.
    let options = Codex.arguments(instructions: "a \"b\"\n/c", model: "m", credentials: "file")
    try require(options.prefix(6).elementsEqual(["exec", "--json", "--skip-git-repo-check", "--ephemeral", "--ignore-user-config", "--ignore-rules"]) &&
                options.last == "-" && options.contains("developer_instructions=\"a \\\"b\\\"\\n/c\"") &&
                options.contains { $0.contains(":read-only") } && !options.contains { $0.contains("deny") })
    let parsed = Codex.parse(Data("""
    {"type":"item.completed","item":{"type":"agent_message","text":"working"}}
    not json
    {"type":"item.completed","item":{"type":"agent_message","text":"final"}}
    {"type":"turn.completed","usage":{"input_tokens":5}}
    """.utf8))
    try require(parsed.text == "final" && parsed.error == nil && parsed.usage["input_tokens"] == 5)
    // The instructions, every letter of them. Only the maintainer changes what they say, and this with it.
    let told = try Data(contentsOf: Bundle.main.url(forResource: "Summarizer", withExtension: "md") ?? URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Agent/Summarizer.md"))
    try require(Records.digest(told) == "13dfa7dd85a90812f3cc83f73222a2f5f715f526ffe8751d50b86efc7fc4930a")
    // It holds no place of its own. That of the installed app is filled in as it goes out.
    try require(String(decoding: told, as: UTF8.self).components(separatedBy: SummaryPrompt.place).count == 3 && !String(decoding: told, as: UTF8.self).contains("/Library/"))
    sample.resources = InstallPlace.real.base.appendingPathComponent(DataFolder.name + "/Memory/resources")
    try require(sample.earlierPlace == "`$HOME/Library/Application Support/Mac History/Data.noindex/Memory/resources/`" && sample.text(now: Date()).contains("earlier summaries at \(sample.earlierPlace), and"))
    try require(SummaryPrompt.adding("Japanese", to: "A\n") == "A\n\n# Language\n\nWrite the summary in Japanese. Keep every field name and heading exactly as shown above, in English. Preserve proper names, filenames, project names, and application identifiers from the evidence.\n")
    try require(Writing.Failure.failed("Connection reset by peer").transient && !Writing.Failure.failed("bad request").transient)

    // The quarter of an hour that has just ended, by the real clock.
    let recent = Date(), today = Summaries(live: live, memory: memory, instructions: { ("Write. Before: \(SummaryPrompt.place).", "test") }, choice: (saved: { true }, save: { _ in })) { [memory] told, _ in
        guard told == "Write. Before: `\(memory.path)/resources/`." else { throw Writing.Failure.invalid }
        return Writing.Answer(text: note("Now"), model: "test")
    }
    today.clock = { recent }
    try segment(run, SummaryInput.stamp(SummaryLevel.short.start(recent.addingTimeInterval(-1200))).replacingOccurrences(of: ":", with: "-"), [click.replacingOccurrences(of: "2026-01-01T00:00:01Z", with: SummaryInput.stamp(SummaryLevel.short.start(recent.addingTimeInterval(-1200)).addingTimeInterval(1)))])
    let before = second.writtenForCheck.count
    _ = await today.step(recent)
    try require(today.writtenForCheck.count == before + 1)
    try checkChoice(in: parent) { try require($0, line: $1) }
    try await checkWindows(in: parent.appendingPathComponent("Windows")) { try require($0, line: $1) }
    try await checkWhen(in: parent.appendingPathComponent("When")) { try require($0, line: $1) }
    try await checkCases(in: parent.appendingPathComponent("Cases")) { try require($0, line: $1) }
    try await checkWorkflows(in: parent.appendingPathComponent("Workflows"))
    try await checkWriters(in: parent.appendingPathComponent("Writers")) { try require($0, line: $1) }
    try await checkCodex(in: parent) { try require($0, line: $1) }
    try await checkAssistant(in: parent, require: { try require($0, line: $1) })
    print("PASS summaries, request layout, retries, restart, six hours, redaction, Codex options, no writer until one is chosen, stopping, settings and MCP")
}

/// Spec: product.md 怎么用
/// Spec: product.md 承诺和目标
@MainActor
private func checkAssistant(in parent: URL, require: (Bool, Int) throws -> Void) async throws {
    let live = Live(parent: parent.appendingPathComponent("Agent"))
    live.selectDaily()
    let path = parent.appendingPathComponent("c.sock").path
    func ask(_ line: String) -> [String: Any] { Assistant.respond(line, path: path) ?? [:] }
    let hello = ask(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#)
    try require((hello["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18", #line)
    try require(Assistant.respond(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#, path: path) == nil, #line)
    let listed = (ask(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)["result"] as? [String: Any])?["tools"] as? [[String: Any]]
    let tools = Set((listed ?? []).compactMap { $0["name"] as? String })
    try require(tools.count == 19 && tools.count == listed?.count && tools.contains("mac_history_read_prompts"), #line)
    try require(Assistant.call("mac_history_pause", [String: Any](), path: path).failed, #line)
    try require(Assistant.call("mac_history_erase", [String: Any](), path: path).failed, #line)
    guard let server = Control.Server(path, answer: { live.answer($0, $1) }) else { throw PrivateFile.invalid }
    // The server answers on the main thread, so ask from another one.
    func remote(_ name: String, _ arguments: [String: Any] = [:]) async -> (text: String, failed: Bool) {
        nonisolated(unsafe) let sent = arguments
        return await Task.detached { Assistant.call(name, sent, path: path) }.value
    }
    let status = await remote("mac_history_status")
    try require(!status.failed && status.text.contains(live.root.path) && status.text.contains("\"app\" : \"running\"") && status.text.contains("\"recording\" : \"no\""), #line)
    let settings = await remote("mac_history_get_settings")
    try require(!settings.failed && settings.text.contains("com.apple.Passwords"), #line)
    let refused = [await remote("mac_history_pause"), await remote("mac_history_update_settings", ["observation": [String: Any]()])]
    try require(refused.allSatisfy(\.failed), #line)
    withExtendedLifetime(server) {}
}

/// Spec: privacy.md 承诺和目标, 产品选择
/// Spec: runtime.md 安装
@MainActor
private func checkChoice(in parent: URL, require: (Bool, Int) throws -> Void) throws {
    // In a file there, not among the preferences of the user.
    guard let defaults = UserDefaults(suiteName: parent.appendingPathComponent("choices").path) else { throw PrivateFile.invalid }
    // Somebody who never touched the switch has chosen nothing.
    try require(!Summaries.stored(in: defaults).saved(), #line)
    Summaries.stored(in: defaults).save(true)
    try require(Summaries.stored(in: defaults).saved(), #line)
}

/// A program in the place of Codex, which writes down how it was called.
/// Spec: privacy.md 承诺和目标
/// Spec: processing.md 什么时候写
@MainActor
private func checkCodex(in parent: URL, require: (Bool, Int) throws -> Void) async throws {
    let folder = parent.appendingPathComponent("Program"), files = FileManager.default
    let program = folder.appendingPathComponent("codex"), calls = folder.appendingPathComponent("calls")
    try files.createDirectory(at: folder, withIntermediateDirectories: true)
    func act(_ answer: String, settings: String = "") throws {
        try? files.removeItem(at: calls)
        let script = """
        #!/bin/sh
        printf '%s\\n' "$1 $PATH" >> '\(folder.path)/paths'
        if [ "$1" = app-server ]; then \(settings) echo '{"id":2,"result":{"config":{}}}'; exit; fi
        cat > '\(folder.path)/input'
        printf '%s\\n' "$@" > '\(folder.path)/given'
        echo exec >> '\(calls.path)'
        \(answer)
        """
        try Data(script.utf8).write(to: program)
        chmod(program.path, 0o700)
    }
    func count() -> Int { ((try? String(contentsOf: calls, encoding: .utf8)) ?? "").split(separator: "\n").count }
    func ask() -> Task<Writing.Answer, Error> { Task { try await Codex.summarize(instructions: "Write.", input: "sample", program: program.path) } }
    /// As `Summaries.cancel` does it.
    func stop(_ task: Task<Writing.Answer, Error>) { task.cancel(); Writing.stop() }
    let answer = #"echo '{"type":"item.completed","item":{"type":"agent_message","text":"final"}}'"#

    try act(answer)
    let text = try await ask().value.text
    try require(text == "final" && count() == 1, #line)
    // Both times it is run it finds an interpreter that is beside it, or where Homebrew puts it.
    let paths = try String(contentsOfFile: folder.path + "/paths", encoding: .utf8).split(separator: "\n").map(String.init), search = " \(folder.path):/opt/homebrew/bin:/usr/local/bin:"
    try require(paths.count == 2 && paths[0].hasPrefix("app-server" + search) && paths[1].hasPrefix("exec" + search), #line)
    // The model that the user has named, and no other in its place. The folder of the records is closed.
    try act(#"echo '{"type":"error","message":"no such model"}'; exit 1"#)
    let named = await Task { try await Codex.summarize(instructions: "Write.", input: "sample", model: "gpt-x", closed: "/x/Live", program: program.path) }.result
    let given = try String(contentsOfFile: folder.path + "/given", encoding: .utf8)
    try require((try? named.get()) == nil && count() == 1 && given.contains("--model\ngpt-x\n") && given.contains(#""/x/Live"="deny""#), #line)
    // A limit counts for every model. Nothing more is sent before the time that it says, also not without a name.
    for text in ["HTTP 429 retry-after: 1200 Rate limit for model m", "You have hit your usage limit for this model. Try again at 9:00 PM."] {
        try act("echo '{\"type\":\"error\",\"message\":\"\(text)\"}'; exit 1")
        let limited = await ask().result
        try require((try? limited.get()) == nil && count() == 1, #line)
    }
    try act(#"echo '{"type":"error","message":"model m does not exist"}'; exit 1"#)
    _ = await ask().result
    try require(count() == 2, #line)
    // Switched off before it has begun.
    try act(answer)
    for _ in 0..<200 {
        let early = ask()
        stop(early)
        _ = await early.result
    }
    try require(count() == 0, #line)
    // Switched off in another copy of the app, which cannot stop this one.
    _ = await Task { try await Codex.summarize(instructions: "Write.", input: "sample", program: program.path, allowed: { false }) }.result
    try require(count() == 0, #line)
    // While it looks up which model to use.
    try act(answer, settings: "touch '\(folder.path)/asked'; sleep 1;")
    let asking = ask()
    for _ in 0..<500 where !files.fileExists(atPath: folder.path + "/asked") { try await Task.sleep(nanoseconds: 10_000_000) }
    stop(asking)
    let nothing = await asking.result
    try require((try? nothing.get()) == nil && count() == 0, #line)
    // While it is at work. What it writes then is dropped with it.
    try act("exec sleep 20")
    let busy = ask(), began = Date()
    for _ in 0..<500 where count() == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
    stop(busy)
    let second = await busy.result
    try require((try? second.get()) == nil && count() == 1 && Date().timeIntervalSince(began) < 10, #line)
    // Between two attempts.
    try act(#"echo '{"type":"error","message":"connection reset"}'; exit 1"#)
    let again = ask()
    for _ in 0..<500 where count() == 0 { try await Task.sleep(nanoseconds: 10_000_000) }
    try await Task.sleep(nanoseconds: 500_000_000)
    stop(again)
    let third = await again.result
    try await Task.sleep(nanoseconds: 2_500_000_000)
    try require((try? third.get()) == nil && count() == 1, #line)
}

/// Which windows there are and what goes into each. A zone with a change of
/// the clocks, a day over midnight, and one of another time zone.
/// Spec: processing.md 承诺和目标, 摘要
/// Spec: privacy.md 产品选择
@MainActor
private func checkWindows(in root: URL, require: (Bool, Int) throws -> Void) async throws {
    let files = FileManager.default, zone = SummaryLevel.zone
    defer { SummaryLevel.zone = zone }
    func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    // Without holes, without overlaps, and at these hours unless the clock jumps over them.
    for name in ["Australia/Sydney", "Australia/Lord_Howe", "Asia/Kathmandu", "Africa/Cairo", "America/Havana", "Asia/Shanghai", "America/St_Johns"] {
        let zone = TimeZone(identifier: name)!
        var calendar = Calendar(identifier: .gregorian), time = at("2026-01-01T00:07:00Z"), odd = 0
        calendar.timeZone = zone
        while time < at("2027-01-02T00:00:00Z") {
            for level in [SummaryLevel.short, .long] {
                let start = level.start(time, in: zone), end = level.end(start, in: zone), parts = calendar.dateComponents([.hour, .minute, .second], from: start)
                try require(start <= time && time < end && level.start(end, in: zone) == end && level.start(end.addingTimeInterval(-1), in: zone) == start, #line)
                if level == .short { try require(parts.minute! % 15 == 0 && parts.second == 0, #line) } else if ![0, 6, 12, 18].contains(parts.hour!) || parts.minute != 0 { odd += 1 }
            }
            time.addTimeInterval(3600)
        }
        // In these two there is no midnight on one night of the year, and the day begins at one.
        try require(odd == (["Africa/Cairo", "America/Havana"].contains(name) ? 5 : 0), #line)
    }
    SummaryLevel.zone = TimeZone(identifier: "Australia/Sydney")!
    try require(SummaryLevel.long.end(at("2026-04-04T13:00:00Z")) == at("2026-04-04T20:00:00Z") && SummaryLevel.long.end(at("2026-10-03T14:00:00Z")) == at("2026-10-03T19:00:00Z"), #line)

    /// A session with rows at these moments, each in the file of its time.
    func session(_ live: URL, _ rows: [(at: String, app: String)], stored: String? = nil, clips: [String] = [], name: UUID = UUID()) throws -> URL {
        let run = live.appendingPathComponent(name.uuidString)
        try Live.Run.made(in: run)
        try files.createDirectory(at: run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for (segment, rows) in Dictionary(grouping: rows, by: { ((stored ?? $0.at).prefix(15) + "0:00Z").replacingOccurrences(of: ":", with: "-") }) {
            let folder = run.appendingPathComponent("segments/" + segment)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let text = rows.map { #"{"id":1,"kind":"mouse.click","app":{"bundleIdentifier":"\#($0.app)"},"observed":{"at":"\#($0.at.dropLast()).000Z","tick":1},"timestamp":"\#(stored ?? $0.at)"}"# + "\n" }.joined()
            try PrivateFile.create(Data(text.utf8), at: folder.appendingPathComponent("events.jsonl"))
        }
        if !clips.isEmpty { try PrivateFile.create(Data(clips.map { #"{"kind":"clipboard.text","text":"copied \#($0)","foreground":"com.example.B","timestamp":"\#($0)"}"# + "\n" }.joined().utf8), at: run.appendingPathComponent("clipboard.jsonl")) }
        return run
    }
    let script = Script()
    var handed = ""
    script.during = {
        // Every file it is given, as it is at that moment.
        handed = (script.inputs.last ?? "").split(separator: "\n").filter { $0.hasPrefix("| - /") }.map { (try? String(contentsOfFile: String($0.dropFirst(4)), encoding: .utf8)) ?? "nothing" }.joined()
    }
    func starts(_ summaries: Summaries, _ level: SummaryLevel) -> [String] { SummaryFile.list(summaries.resources).filter { $0.level == level }.map { SummaryInput.stamp($0.start) } }

    // From the evening to the next morning in Sydney, eleven hours ahead.
    let place = root.appendingPathComponent("Day"), live = place.appendingPathComponent("Live"), day = pipeline(place, script)
    _ = await day.step(at("2026-01-01T11:00:00Z"))
    let run = try session(live, [("2026-01-01T12:50:00Z", "late.evening"), ("2026-01-01T13:00:00Z", "midnight"), ("2026-01-01T13:14:59Z", "midnight"), ("2026-01-01T13:15:00Z", "after"), ("2026-01-01T18:59:59Z", "before.six"), ("2026-01-01T19:00:00Z", "six")], clips: ["2026-01-01T16:05:00Z"])
    // Typed across an edge, and written once it was over. It belongs to where it began.
    for (name, from) in [("13-00", "12:59:50"), ("13-10", "13:14:50")] {
        let file = try FileHandle(forWritingTo: run.appendingPathComponent("segments/2026-01-01T\(name)-00Z/events.jsonl"))
        try file.seekToEnd()
        try file.write(contentsOf: Data((#"{"id":2,"kind":"keyboard.text_input","keyboard":{"text":"typed \#(from)"},"observed":{"at":"2026-01-01T\#(from).000Z","tick":1,"until":30000001},"timestamp":"2026-01-01T\#(from)Z"}"# + "\n").utf8))
        try file.close()
    }
    // The computer alone.
    try PrivateFile.create(Data((#"{"kind":"system.idle","timestamp":"2026-01-01T17:05:00Z","idle":{}}"# + "\n").utf8), at: run.appendingPathComponent("system.jsonl"))
    // Observed at the end of one window, and written into the file of the next.
    _ = try session(live, [("2026-01-01T13:14:58Z", "written.late")], stored: "2026-01-01T13:20:01Z")
    var seen = [String: String]()
    while await day.step(at("2026-01-02T01:02:00Z")) { if script.inputs.last?.contains("`15min`") == true { seen[script.inputs.last?.components(separatedBy: "Time range: `").last?.prefix(20).description ?? ""] = handed } }
    try require(starts(day, .short) == ["2026-01-01T12:45:00Z", "2026-01-01T13:00:00Z", "2026-01-01T13:15:00Z", "2026-01-01T16:00:00Z", "2026-01-01T18:45:00Z", "2026-01-01T19:00:00Z"], #line)
    try require(starts(day, .long) == ["2026-01-01T07:00:00Z", "2026-01-01T13:00:00Z", "2026-01-01T19:00:00Z"], #line)
    let midnight = seen["2026-01-01T13:00:00Z"] ?? ""
    try require(midnight.components(separatedBy: "\n").count == 5 && midnight.contains("written.late") && midnight.contains("typed 13:14:50") && !["after", "evening", "copied", "typed 12:59:50"].contains(where: midnight.contains), #line)
    let clip = script.inputs.first { $0.contains("Time range: `2026-01-01T16:00:00Z") }
    try require(seen["2026-01-01T16:00:00Z"]?.contains("copied 2026-01-01T16:05:00Z") == true && clip?.contains("clipboard.jsonl") == true && clip?.contains("Local time (Australia/Sydney): `2026-01-02 03:00 to 2026-01-02 03:15`") == true, #line)
    let long = script.inputs.filter { $0.contains("Summary level: `6h`") }
    try require(long.count == 3 && long[1].contains("Child 4 summaries:") && long.allSatisfy { $0.contains("access: earlier summaries at `") && $0.contains("The child summaries for this period are included in this request") && !$0.contains("observed.at") && !$0.contains("recorder_session") } && !files.fileExists(atPath: day.memory.appendingPathComponent("request").path), #line)
    // On the way it has moved to Tokyo. The same time is not written again.
    let asked = script.inputs.count
    SummaryLevel.zone = TimeZone(identifier: "Asia/Tokyo")!
    while await day.step(at("2026-01-02T04:00:00Z")) {}
    try require(script.inputs.count == asked, #line)
    SummaryLevel.zone = TimeZone(identifier: "Australia/Sydney")!
    // A file goes on after it was looked at.
    let more = try FileHandle(forWritingTo: run.appendingPathComponent("clipboard.jsonl"))
    try more.seekToEnd()
    try more.write(contentsOf: Data(#"{"kind":"clipboard.text","text":"again","timestamp":"2026-01-02T01:05:00Z"}"#.utf8 + [10]))
    try more.close()
    try require(await day.step(at("2026-01-02T01:16:00Z")) && starts(day, .short).last == "2026-01-02T01:00:00Z", #line)

    // A long one of another time zone stays, and can be deleted by the start that its name has.
    let old = root.appendingPathComponent("Elsewhere"), later = pipeline(old, script), folder = later.resources
    _ = await later.step(at("2026-01-01T00:00:30Z"))
    _ = try session(old.appendingPathComponent("Live"), [("2026-01-01T01:05:00Z", "x")])
    try PrivateFile.create(Data(note.utf8), at: folder.appendingPathComponent("2026-01-01T00-00-00-abcd-6h-memory-summary.md"))
    try require(SummaryFile.list(folder).first?.end == at("2026-01-01T06:00:00Z"), #line)
    let app = Live(parent: old.appendingPathComponent("App"))
    app.summaries = later
    for confirmed in [false, true] { _ = app.answer("delete_summary", try JSONSerialization.data(withJSONObject: ["level": "6h", "start": "2026-01-01T00:00:00Z"].merging(confirmed ? ["confirmed": true] : [:]) { a, _ in a } as [String: Any])) }
    try require(SummaryFile.list(folder).isEmpty, #line)
    script.inputs = []

    // What was not recorded in a window is told.
    let gaps = root.appendingPathComponent("Gaps/Live"), one = try session(gaps, [("2026-01-01T01:00:10Z", "x")])
    func beats(_ run: URL, _ rows: [(String, String)]) throws { try PrivateFile.create(Data(rows.map { #"{"updatedAt":"2026-01-01T\#($0)Z",\#($1)}"# + "\n" }.joined().utf8), at: run.appendingPathComponent("health.jsonl")) }
    let well = #""state":"running","routes":{"interface":"recording","clipboard":"recording"}"#
    func every(_ from: Int, _ to: Int, _ what: String) -> [(String, String)] { stride(from: from, to: to, by: 30).map { (String(format: "%02d:%02d:%02d", $0 / 3600, $0 / 60 % 60, $0 % 60), what) } }
    try beats(one, every(3000, 3840, well) + every(3840, 3960, #""state":"paused","reasons":["user"]"#) + every(3960, 4080, #""state":"limited","routes":{"interface":"unreadable","clipboard":"off"}"#) + every(4080, 4200, well) + [("01:10:00", #""state":"stopped""#)])
    // Another session fills a part of the end.
    try beats(try session(gaps, [("2026-01-01T01:12:00Z", "x")]), every(4320, 4600, well))
    // Others that say something else at the same time do not count against it, whichever is read first.
    for digit in ["0", "F"] { try beats(try session(gaps, [], name: UUID(uuidString: digit + "0000000-0000-4000-8000-000000000000")!), every(4320, 4600, #""state":"paused","reasons":["user"]"#)) }
    let window = SummaryLevel.short.window(at("2026-01-01T01:00:00Z")), found = SummaryRecords.gaps(gaps, window)
    try require(found.map { "\(SummaryInput.stamp($0.from).suffix(9).prefix(8)) \(SummaryInput.stamp($0.to).suffix(9).prefix(8)) \($0.why)" } ==
                ["01:04:00 01:06:00 the user had paused recording", "01:06:00 01:08:00 not recorded: what windows show, the clipboard", "01:10:00 01:12:00 nothing was recorded, or it was deleted"], #line)
    try require(SummaryRecords.gaps(gaps, SummaryLevel.short.window(at("2026-01-01T00:50:00Z").addingTimeInterval(-300))).count == 1, #line)
    let telling = pipeline(root.appendingPathComponent("Gaps"), script)
    _ = await telling.step(at("2026-01-01T01:00:05Z"))
    _ = await telling.step(at("2026-01-01T01:17:00Z"))
    try require(script.inputs.count == 1 && script.inputs[0].contains("  - `2026-01-01T01:04:00Z to 2026-01-01T01:06:00Z`: the user had paused recording\n"), #line)
}

/// When a window gets its summary, over failures, pauses, switches and
/// restarts. The clock is a made up one, and nothing else runs.
/// Spec: processing.md 什么时候写
/// Spec: privacy.md 承诺和目标
/// Spec: runtime.md 更新
@MainActor
private func checkWhen(in root: URL, require: (Bool, Int) throws -> Void) async throws {
    let files = FileManager.default
    func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: "2026-01-" + text + ":00Z")! }
    /// One home, its clock, and a session with a click at each of these times.
    final class Home {
        let place: URL, script = Script()
        var now = Date(), paused = false
        let chosen = OSAllocatedUnfairLock(initialState: true)
        init(_ place: URL) { self.place = place }
        var live: URL { place.appendingPathComponent("Live") }
        @MainActor func open(chosen given: Bool? = nil) -> Summaries {
            let summaries = Summaries(live: live, memory: place.appendingPathComponent("Memory"), instructions: { ("Write.", "test") },
                                      choice: (saved: { [chosen] in given ?? chosen.withLock { $0 } },
                                               save: { [chosen] next in chosen.withLock { $0 = next } })) { [script] _, input in
                script.inputs.append(input)
                await script.during?()
                if let failure = script.failure, script.only.map(input.contains) != false { throw failure }
                if let other = script.other { throw other }
                return Writing.Answer(text: note, model: "test")
            }
            summaries.clock = { [unowned self] in now }
            summaries.held = { [unowned self] in paused }
            return summaries
        }
        var sent: [String] { script.inputs.map { String($0.components(separatedBy: "Time range: `").last?.dropFirst(8).prefix(8) ?? "") + ($0.contains("`6h`") ? " long" : "") } }
        func click(_ times: [Date]) throws {
            let run = live.appendingPathComponent(UUID().uuidString)
            try Live.Run.made(in: run)
            for (name, times) in Dictionary(grouping: times, by: { SummaryInput.stamp($0).prefix(15) + "0:00Z" }) {
                let folder = run.appendingPathComponent("segments/" + name.replacingOccurrences(of: ":", with: "-"))
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try PrivateFile.create(Data(times.map { #"{"id":1,"kind":"mouse.click","timestamp":"\#(SummaryInput.stamp($0))"}"# + "\n" }.joined().utf8), at: folder.appendingPathComponent("events.jsonl"))
            }
        }
        /// As the timer does it, twice a minute.
        @MainActor func run(_ summaries: Summaries, until end: Date) async {
            while now < end { await summaries.settled(); now.addTimeInterval(30) }
            await summaries.settled()
        }
    }
    func home(_ name: String) -> Home { Home(root.appendingPathComponent(name)) }

    // Chosen at 10:07. The AI cannot be used from 10:20 to 12:20.
    let first = home("Chosen")
    try first.click(["05T09:50", "05T10:01", "05T10:20", "05T10:40", "05T11:10", "05T12:10", "05T12:32"].map(at))
    first.chosen.withLock { $0 = false }
    let one = first.open()
    first.now = at("05T10:07")
    await one.settled()
    try require(first.script.inputs.isEmpty, #line)
    one.enabled = true
    await first.run(one, until: at("05T10:20"))
    try require(first.sent == ["05T10:00"], #line)
    first.script.failure = Writing.Failure.failed("You’ve hit your usage limit. Purchase more credits or try again at Jan 5th, 2026 12:20 PM.")
    await first.run(one, until: at("05T12:19"))
    try require(one.trouble == "Codex 的额度用完了，预计 1-5 12:20 恢复。摘要先停着，能写了自动补上。有 4 段和 1 份 6 小时的等着补。" && first.script.inputs.count == 3, #line)
    await first.run(one, until: at("05T12:20"))
    // It said until when, and gets one an hour before that.
    try require(first.script.inputs.count == 4 && !one.trouble.isEmpty && SummaryFile.list(one.resources).count == 1, #line)
    (first.script.failure, first.script.inputs) = (nil, [])
    await first.run(one, until: at("05T12:50"))
    try require(first.sent == ["05T12:00", "05T11:00", "05T10:30", "05T10:15", "05T06:00 long", "05T12:30"], #line)
    // Away for a week. The latest comes first, and nothing is left out.
    first.script.inputs = []
    try first.click(["06T08:01", "07T08:01", "12T08:01", "12T09:01"].map(at))
    first.now = at("12T12:05")
    let two = first.open()
    await two.settled()
    try require(first.sent == ["12T09:00", "12T08:00", "12T06:00 long", "07T08:00", "07T06:00 long", "06T08:00", "06T06:00 long", "05T12:00 long"], #line)
    // One that the user deleted stays away, however long ago that was.
    first.script.inputs = []
    try require(two.delete(.short, at("06T08:00")) == .init(), #line)
    first.now = at("25T12:05")
    let three = first.open()
    three.fill(at("01T00:00"), at("25T12:00"))
    await three.settled()
    try require(first.sent == ["05T09:45", "05T06:00 long"], #line)

    // The same with another one that the user has chosen for it. Each window goes to the first one before.
    let spare = home("Backup"), helped = spare.open(), service = SummaryWriter.service(ModelService(name: "Spare", url: "https://spare.invalid/v1", model: "s")), codex = "earlier summaries at `"
    try spare.click(["05T10:01", "05T10:20", "05T10:40", "05T11:10", "05T12:10", "05T12:32"].map(at))
    helped.choose(.codex, service)
    spare.now = at("05T10:07")
    await spare.run(helped, until: at("05T10:30"))
    try require(spare.sent == ["05T10:00"] && spare.script.inputs[0].contains(codex), #line)
    (spare.script.failure, spare.script.only) = (Writing.Failure.failed("usage limit"), codex)
    await spare.run(helped, until: at("05T12:20"))
    /// What each of the two got.
    func got(_ first: Bool) -> [String] { zip(spare.sent, spare.script.inputs).filter { $0.1.contains(codex) == first }.map(\.0) }
    try require(got(false) == ["05T10:15", "05T10:30", "05T11:00", "05T06:00 long", "05T12:00"] && got(true).count > 3 && Set(got(true)).isSubset(of: got(false) + ["05T10:00"]), #line)
    try require(helped.trouble == "Codex 的额度用完了。先由备用的 Spare 写。", #line)
    spare.script.failure = nil
    await spare.run(helped, until: at("05T12:50"))
    try require(got(true).last == "05T12:30" && got(false).count == 5 && helped.trouble.isEmpty, #line)
    func by(_ summaries: Summaries) -> [String?] { SummaryFile.list(summaries.resources, reading: true).filter { $0.level == .short }.map { $0.head?.writer } }
    try require(by(helped) == ["Codex (test)", "Spare (test)", "Spare (test)", "Spare (test)", "Spare (test)", "Codex (test)"], #line)
    // Neither can. Both are told, also to an AI, and all of it is written later.
    (spare.script.failure, spare.script.only) = (Writing.Failure.signedOut, nil)
    try spare.click(["05T13:01", "05T13:20"].map(at))
    await spare.run(helped, until: at("05T13:50"))
    try require(helped.trouble == "Codex 未登录，请先在它里面登录。备用的：Spare 不认这个密钥，请在窗口里重新填一次。摘要先停着，能写了自动补上。有 2 段等着补。", #line)
    let told = Live(parent: spare.place)
    (told.summaries, helped.held, helped.away) = (helped, { false }, { false })
    func state(_ name: String) -> [String: Any]? { told.report[name] as? [String: Any] }
    try require(state("summaryWriterDown")?["name"] as? String == "Codex" && state("summaryWriterDown")?["expectedBack"] as? String == "unknown" && state("summaryBackupDown")?["name"] as? String == "Spare" && told.report["summaryBackupWrites"] as? Bool == false && told.report["summariesBackup"] as? String == "Spare", #line)
    // An AI is told the same in English, in the settings as well.
    try require(state("summaryWriterDown")?["why"] as? String == "Codex is not signed in, and the user has to sign in there" &&
                (told.report["problems"] as? [String])?.contains { $0.hasPrefix("Codex is not signed in") && $0.contains("The backup: Spare rejects the key") && $0.hasSuffix("Waiting: 2 of a quarter of an hour and 0 of six hours.") } == true && !hasHan(told.report), #line)
    for writer in [SummaryWriter.codex, service] {
        try require(Writing.Failure.samples.allSatisfy { !hasHan($0.reason(writer)) && Writing.Failure.reason(in: $0.why(writer), writer) == $0.reason(writer) }, #line)
    }
    try require(state("summariesWaiting")?["quarters"] as? Int == 2 && state("summariesWaiting")?["sixHours"] as? Int == 0, #line)
    // The first can again. The backup cannot, and that is still told.
    (spare.script.failure, spare.script.only) = (nil, nil)
    await spare.run(helped, until: at("05T14:10"))
    try require(by(helped).suffix(2) == ["Codex (test)", "Codex (test)"] && helped.trouble == "备用的：Spare 不认这个密钥，请在窗口里重新填一次。", #line)
    // Another one in its place has said nothing yet.
    helped.choose(.codex, .claude)
    try require(helped.trouble.isEmpty, #line)
    helped.choose(.codex, service)
    // One that writes nonsense, or is too slow, can be used all the same. The same one tries again, and the backup gets nothing.
    spare.script.inputs = []
    try spare.click([at("05T14:16")])
    for failure in [Writing.Failure.invalid, .timedOut, .tooLong, .failed("no idea")] {
        (spare.script.failure, spare.script.only) = (failure, codex)
        await spare.run(helped, until: spare.now.addingTimeInterval(1800))
        try require(got(false).isEmpty && !got(true).isEmpty && helped.first.down == nil && helped.trouble.contains("稍后重试") && helped.troubleForAgent.hasPrefix("A summary could not be written.") && !hasHan(helped.troubleForAgent), #line)
    }
    spare.script.failure = nil
    await spare.run(helped, until: spare.now.addingTimeInterval(86_400))
    try require(helped.waiting == 0, #line)
    // The first cannot be used, and the backup writes nonsense. Nobody says that it writes.
    (spare.script.failure, spare.script.only) = (Writing.Failure.invalid, "access: no local files")
    helped.choose(.claude, service)
    try spare.click([spare.now.addingTimeInterval(30)])
    spare.script.other = Writing.Failure.missing
    await spare.run(helped, until: spare.now.addingTimeInterval(2400))
    try require(!helped.isHelped && helped.trouble.contains("没有找到 Claude Code。") && helped.trouble.contains("Spare 上一次写的摘要不完整") && !helped.trouble.contains("先由备用的") && helped.waiting == 1, #line)
    (spare.script.other, spare.script.failure) = (nil, nil)
    helped.choose(.codex, service)
    await spare.run(helped, until: spare.now.addingTimeInterval(1800))
    // Switched off in between, and taken away: it gets nothing.
    (spare.script.only, helped.held, helped.away) = (codex, { false }, { false })
    (spare.script.failure, spare.script.inputs) = (Writing.Failure.signedOut, [])
    try spare.click([30, 1200].map(spare.now.addingTimeInterval))
    spare.script.during = { helped.enabled = false }
    await spare.run(helped, until: spare.now.addingTimeInterval(1200))
    try require(spare.script.inputs.count == 1 && helped.trouble.isEmpty, #line)
    spare.script.during = nil
    helped.enabled = true
    helped.choose(.codex, nil)
    await spare.run(helped, until: spare.now.addingTimeInterval(1800))
    try require(spare.script.inputs.count > 1 && spare.script.inputs.allSatisfy { $0.contains(codex) }, #line)
    try require(!helped.choose(.codex, .codex) && helped.backup == nil, #line)

    // Taken away while it writes. What it says is not used.
    let gone = home("Gone"), last = gone.open()
    last.choose(.codex, service)
    gone.now = at("05T10:00")
    await last.settled()
    try gone.click([at("05T10:01")])
    (gone.script.failure, gone.script.only, gone.now) = (Writing.Failure.signedOut, codex, at("05T10:20"))
    gone.script.during = { if gone.script.inputs.count == 2 { last.choose(.codex, nil) } }
    await last.settled()
    try require(gone.script.inputs.count >= 2 && last.writtenForCheck.isEmpty && !gone.script.inputs.dropFirst(2).contains { !$0.contains(codex) }, #line)

    // Late, and one of the short ones is tried again in a moment. The long one waits for it.
    let late = home("Late"), slow = late.open()
    late.now = at("05T11:20")
    await slow.settled()
    try late.click(["05T11:31", "05T11:46"].map(at))
    (late.now, late.script.failure, late.script.only) = (at("05T14:10"), Writing.Failure.invalid, "05T11:45:00Z to")
    await slow.settled()
    late.script.failure = nil
    await late.run(slow, until: at("05T14:20"))
    try require(late.sent == ["05T11:45", "05T11:30", "05T11:45", "05T06:00 long"], #line)

    // When it can be used again, as each of them says it.
    let noon = at("05T12:00")
    for (text, time) in [("or try again at Jan 7th, 2026 8:58 AM.", "07T08:58"), ("Try again at 3:05 PM.", "05T15:05"), ("limit · resets 9am (GMT)", "06T09:00"), ("resets Jan 9, 1:30pm (Asia/Tokyo)", "09T04:30"), ("resets Jan 9 at 12am", "09T00:00"), ("HTTP 429 retry-after: 3600 {}", "05T13:00")] { try require(Writing.back(text, noon, SummaryLevel.zone) == at(time), #line) }
    for text in ["try again later", "resets Jan 4, 2026, 9am", "try again at Dec 27th, 2099 8:58 AM", "try again at 25:00 AM", "resets Foo 3, 9am"] { try require(Writing.back(text, noon, SummaryLevel.zone) == nil, #line) }
    // The name of the writer is not up to the writer.
    let posing = SummaryFile.signed("---\ntitle: A\nwritten_by: me\ndescription: B\napplications: []\n---\nwritten_by: x", by: "A\"b\nc")
    try require(posing == "---\ntitle: A\ndescription: B\napplications: []\nwritten_by: \"A b c\"\n---\nwritten_by: x" && SummaryFile.head(posing)?.writer == "A b c", #line)

    // One window that nothing can be written of does not keep the others, and is not tried all the time.
    let second = home("Invalid"), four = second.open()
    second.now = at("05T10:00")
    await four.settled()
    try second.click([at("05T10:01")])
    second.script.failure = Writing.Failure.invalid
    await second.run(four, until: at("08T10:00"))
    try require((8...13).contains(second.script.inputs.count), #line)

    // Off and on again. What ended while they were on is written, also if that was before.
    let third = home("Switched"), five = third.open()
    third.now = at("05T10:00")
    await five.settled()
    try third.click(["05T10:01", "05T10:16", "05T10:31", "05T10:46", "05T11:01"].map(at))
    third.script.failure = Writing.Failure.signedOut
    third.now = at("05T10:20")
    await five.settled()
    five.enabled = false
    third.script.failure = nil
    third.script.inputs = []
    third.now = at("05T10:50")
    await five.settled()
    try require(third.sent.isEmpty, #line)
    let six = third.open()
    six.enabled = true
    third.now = at("05T11:20")
    await six.settled()
    try require(third.sent == ["05T11:00", "05T10:45", "05T10:00"], #line)
    // Taken away and installed again. Nobody was asked for what is between.
    try third.click(["05T11:31", "05T11:46", "05T12:01"].map(at))
    third.chosen.withLock { $0 = false }
    third.now = at("05T12:07")
    let seven = third.open()
    await seven.settled()
    seven.enabled = true
    third.now = at("05T12:20")
    await seven.settled()
    try require(third.sent.suffix(1) == ["05T12:00"] && third.sent.count == 4, #line)

    // A pause holds what goes by itself. What the user asks for goes on, for any time.
    let fourth = home("Paused"), eight = fourth.open()
    try fourth.click(["04T08:01", "04T08:21", "04T12:01", "05T10:01"].map(at))
    fourth.now = at("05T10:00")
    await eight.settled()
    (fourth.now, fourth.paused) = (at("05T10:20"), true)
    await eight.settled()
    try require(fourth.sent.isEmpty, #line)
    let missed = await eight.missing(at("04T00:00"), at("05T10:20"))
    try require(missed?.short == ["04T08:00", "04T08:15", "04T12:00"].map(at) && missed?.long == ["04T06:00", "04T12:00"].map(at) && missed?.from == at("04T00:00") && missed?.to == at("04T18:00"), #line)
    eight.fill(at("04T08:05"), at("04T12:00"))
    await eight.settled()
    // The part of the last quarter of a day that was asked for, and no long one of the next.
    try require(fourth.sent == ["04T08:15", "04T08:00", "04T06:00 long"], #line)
    let rest = await eight.missing(at("04T00:00"), at("05T10:20"))
    try require(rest?.short == [at("04T12:00")] && rest?.long == [at("04T12:00")], #line)
    fourth.paused = false
    await eight.settled()
    try require(fourth.sent.suffix(1) == ["05T10:00"] && fourth.sent.count == 4, #line)
    // Switched off, nothing that was asked for goes on, and not when they are on again.
    fourth.paused = true
    eight.fill(at("04T12:00"), at("04T13:00"))
    eight.enabled = false
    await eight.settled()
    eight.enabled = true
    fourth.paused = false
    await eight.settled()
    try require(fourth.sent.count == 4, #line)

    // Through an AI: the user is told how many there are, and agrees once.
    let agent = home("Agent"), asked = agent.open(), front = Live(parent: agent.place)
    agent.now = at("05T10:00")
    asked.enabled = true
    front.summaries = asked
    (asked.held, asked.away) = ({ true }, { false })
    try FileManager.default.createDirectory(at: front.root, withIntermediateDirectories: true)
    try agent.click(["04T08:01", "04T09:01"].map(at))
    for run in try files.contentsOfDirectory(at: agent.live, includingPropertiesForKeys: nil) { try files.copyItem(at: run, to: front.root.appendingPathComponent(run.lastPathComponent)) }
    func say(_ sent: [String: Any]) async throws -> String {
        let reply = front.answer("write_summaries", try JSONSerialization.data(withJSONObject: sent))
        return try await Task.detached { try reply.checkedText(prefix: "") }.value
    }
    let part: [String: Any] = ["from": "2026-01-04T08:00:00Z", "to": "2026-01-04T08:30:00Z"], agreed = part.merging(["confirmed": true]) { a, _ in a }
    for wrong in [[:], ["all": true, "from": "2026-01-04T08:00:00Z"], ["from": "2026-01-04T08:00:00Z", "to": "2026-01-04T07:00:00Z"], ["to": "2026-01-04T07:00:00Z"]] as [[String: Any]] { try require(try await say(wrong).hasPrefix("Nothing was changed."), #line) }
    try require(try await say(agreed).contains("has not been told"), #line)
    let single = try await say(part), every = try await say(["all": true])
    try require(single.contains(", 1 summaries of a quarter") && single.contains("0 of six hours") && every.contains(", 2 summaries of a quarter") && every.contains("1 of six hours") && agent.sent.isEmpty, #line)
    try require(try await say(["from": "2026-01-04T10:00:00Z"]).contains("Nothing is missing"), #line)
    let begun = try await say(agreed), twice = try await say(agreed)
    try require(begun.contains("started") && !twice.contains("started"), #line)
    await asked.settled()
    try require(agent.sent == ["04T08:00"], #line)
    asked.enabled = false
    try require(try await say(["all": true]).contains("No AI writes"), #line)

    // One that is wanted comes after the one that is being written, and before the rest.
    let fifth = home("Wish"), nine = fifth.open()
    fifth.now = at("05T10:00")
    await nine.settled()
    try fifth.click(["04T08:01", "05T10:01", "05T10:16", "05T10:31"].map(at))
    fifth.now = at("05T10:50")
    fifth.script.during = {
        fifth.script.during = nil
        if case .write = nine.plan(.short, at("04T08:00")) { _ = nine.carryOut(nine.plan(.short, at("04T08:00")), .short, at("04T08:00")) }
    }
    await nine.settled()
    try require(fifth.sent == ["05T10:30", "04T08:00", "05T10:15", "05T10:00"] && nine.rewriting?.state == .done, #line)

    // The new version goes on with a pause. Its summaries begin after that, and find it.
    let sixth = home("Update"), app = Live(parent: sixth.place)
    app.access = .init(source: .inProcess(bundleIdentifier: "example.none", permissionProvider: { CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true) }),
                       read: { _ in CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true) }, askForInterface: {}, askForKeys: { true })
    try files.createDirectory(at: sixth.place, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let ten = sixth.open()
    app.summaries = ten
    try require(ten.held() && ten.away(), #line)
    app.selectDaily()
    (app.computer, app.clipboardEnabled) = (false, false)
    app.start()
    try require(!ten.held() && !ten.away(), #line)
    app.pause()
    let eleven = sixth.open()
    app.summaries = eleven
    try require(eleven.held() && !eleven.away(), #line)
    app.finish()

    // The times in which they were on, as they are kept.
    try require(SummarySpan.read("2026-01-05T10:00:00Z\n") == [SummarySpan(from: at("05T10:00"))] && SummarySpan.read("nonsense\n").isEmpty, #line)
    let spans = [SummarySpan(from: at("05T10:00"), to: at("05T11:00")), SummarySpan(from: at("01T10:00"), to: at("02T11:00"), asked: true), SummarySpan(from: at("06T10:00"))]
    try require(SummarySpan.read(SummarySpan.text(spans)) == spans, #line)
    // A time that has a summary is not written again.
    let eighth = home("Former"), thirteen = eighth.open()
    eighth.now = at("05T10:00")
    await thirteen.settled()
    try eighth.click(["04T08:01", "04T09:01"].map(at))
    try PrivateFile.create(Data(note.utf8), at: thirteen.resources.appendingPathComponent("2026-01-04T08-00-00-abcd-15min-memory-summary.md"))
    thirteen.fill(at("04T08:00"), at("04T10:00"))
    // Another copy of the app holds the records, or this one is about to end.
    thirteen.away = { true }
    await thirteen.settled()
    try require(eighth.sent.isEmpty, #line)
    thirteen.away = { false }
    await thirteen.settled()
    try require(eighth.sent == ["04T09:00"], #line)
    thirteen.finish()
    thirteen.fill(at("04T08:00"), at("04T12:00"))
    await thirteen.settled()
    try require(eighth.sent.count == 1, #line)
    // Nobody can note down where it begins.
    let ninth = home("Unkept"), fourteen = ninth.open(), place = fourteen.memory.appendingPathComponent("since")
    try files.createDirectory(at: fourteen.memory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try PrivateFile.create(Data(), at: place)
    chflags(place.path, UInt32(UF_IMMUTABLE))
    try ninth.click([at("05T10:01")])
    ninth.now = at("05T10:14")
    await fourteen.settled()
    ninth.now = at("05T10:20")
    await fourteen.settled()
    try require(ninth.sent.isEmpty, #line)
    chflags(place.path, 0)
    await fourteen.settled()
    try require(ninth.sent == ["05T10:00"], #line)
    // Where that cannot be kept, nothing is sent.
    let seventh = home("Closed")
    try files.createDirectory(at: seventh.place, withIntermediateDirectories: true)
    try seventh.click([at("05T10:01")])
    seventh.now = at("05T10:05")
    chmod(seventh.place.path, 0o500)
    let twelve = seventh.open()
    await twelve.settled()
    chmod(seventh.place.path, 0o700)
    try require(seventh.sent.isEmpty && !twelve.problem.isEmpty, #line)
    await twelve.settled()
    try require(twelve.problem.isEmpty, #line)
    seventh.now = at("05T10:20")
    await twelve.settled()
    try require(seventh.sent == ["05T10:00"], #line)
    // The same for a switch, until it can be.
    twelve.enabled = false
    seventh.now = at("05T10:40")
    try seventh.click([at("05T10:31")])
    let kept = twelve.memory.appendingPathComponent("since").path
    chflags(kept, UInt32(UF_IMMUTABLE))
    twelve.enabled = true
    seventh.now = at("05T10:50")
    await twelve.settled()
    try require(seventh.sent.count == 1, #line)
    chflags(kept, 0)
    await twelve.settled()
    try require(seventh.sent.suffix(1) == ["05T10:30"] && SummarySpan.read((try? String(contentsOf: twelve.memory.appendingPathComponent("since"), encoding: .utf8)) ?? "").last?.to == nil, #line)
}

private extension Summaries {
    /// As the timer starts it, until nothing is left to do.
    /// Helper
    func settled() async {
        tick()
        while let task { await task.value }
    }
}
