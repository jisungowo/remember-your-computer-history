import Foundation
import RecorderStore

/// What went wrong once with summaries, each by what the one that writes was
/// given and what is there afterwards.
/// Helper
@MainActor
private final class Case {
    let place: URL, script = Script(), settings: UserDefaults
    var now = Date(), paused = false
    init(_ place: URL) throws {
        self.place = place
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let settings = UserDefaults(suiteName: place.appendingPathComponent("settings").path) else { throw PrivateFile.invalid }
        self.settings = settings
    }
    lazy var app = Live(parent: place)
    var live: URL { app.root }
    var memory: URL { place.appendingPathComponent("Memory") }
    var texts = [String]()
    /// Another start of the app.
    func open() -> Summaries {
        let one = Summaries(live: live, memory: memory, instructions: { ("Write.", "test") }, choice: Summaries.stored(in: settings), settings: settings) { [script] _, input in
            script.inputs.append(input)
            await script.during?()
            if let failure = script.failure, script.only.map(input.contains) != false { throw failure }
            return Writing.Answer(text: note, model: "test")
        }
        app.summaries = one
        one.clock = { [unowned self] in now }
        one.held = { [unowned self] in paused }
        one.away = { false }
        return one
    }
    /// The windows that were given, a long one with its length.
    var sent: [String] { script.inputs.map { String($0.components(separatedBy: "Time range: `").last?.dropFirst(8).prefix(8) ?? "") + ($0.contains("`6h`") ? " long" : "") } }
    /// What the files hold that the last request names.
    var handed: String { script.inputs.last?.split(separator: "\n").filter { $0.hasPrefix("| - /") }.compactMap { try? String(contentsOfFile: String($0.dropFirst(4)), encoding: .utf8) }.joined() ?? "" }
    func go(_ one: Summaries) async { one.tick(); while let task = one.task { await task.value } }
    func run(_ one: Summaries, until end: Date) async { while now < end { await go(one); now.addTimeInterval(30) }; await go(one) }
    @discardableResult
    func write(_ file: String, _ rows: [String], in run: UUID = UUID()) throws -> URL {
        let at = live.appendingPathComponent(run.uuidString + "/" + file)
        try Live.Run.made(in: live.appendingPathComponent(run.uuidString))
        try FileManager.default.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PrivateFile.create(Data(rows.map { $0 + "\n" }.joined().utf8), at: at)
        return at
    }
    /// Helper
    static func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: "2026-01-" + text + ":00Z")! }
    /// Helper
    static func row(_ time: String, _ word: String = "Save", until seconds: Int = 0) -> String {
        #"{"id":1,"kind":"mouse.click","timestamp":"2026-01-\#(time):00Z","observed":{"at":"2026-01-\#(time):00Z","tick":0,"until":\#(seconds * 1_000_000)},"app":{"bundleIdentifier":"example.A"},"mouse":{"target":{"role":"AXButton","title":"\#(word)"}}}"#
    }
    func click(_ times: [String]) throws {
        for (name, times) in Dictionary(grouping: times, by: { $0.prefix(7) + "0" }) { try write("segments/2026-01-\(name.replacingOccurrences(of: ":", with: "-"))-00Z/events.jsonl", times.map { Self.row($0) }) }
    }
    func ask(_ method: String, _ sent: [String: Any]) async throws -> String {
        let reply = app.answer(method, try JSONSerialization.data(withJSONObject: sent))
        return try await Task.detached { try reply.checkedText() }.value
    }
}

/// What the window asks before somebody writes, and what it does then.
@MainActor
struct WriterAsk {
    private(set) var draft: WriterDraft
    init(_ writer: SummaryWriter, for summaries: Summaries, key: String? = nil, enable: Bool = true) {
        draft = WriterDraft(summaries)
        if case .service(let service) = writer { draft.set(.init(service: service, key: key), spare: false) } else { draft.set(.init(writer, from: summaries), spare: false) }
        draft.enable = enable
    }
    var message: String { draft.notices.joined(separator: "\n") }
    /// Helper
    func apply(to summaries: Summaries, confirmed: Bool) -> String? { draft.apply(to: summaries, confirmed: confirmed ? draft.destinations : []) }
}

/// Spec: processing.md 什么时候写
/// Spec: privacy.md 承诺和目标
/// Spec: access.md 替你管理
/// Spec: runtime.md 状态, 更新, 卸载
/// Spec: product.md 怎么用
@MainActor
private func checkSelection(in root: URL, _ require: (Bool, Int) throws -> Void) async throws {
    let home = try Case(root.appendingPathComponent("Window")), first = home.open()
    home.now = Case.at("05T09:58")
    try home.click(["05T09:50", "05T10:01", "05T10:20", "05T11:01"])
    let before = first.agreed
    // Looking at a choice, then closing it, cannot select even the default.
    let abandoned = WriterAsk(.codex, for: first)
    try require(abandoned.draft.enable && abandoned.apply(to: first, confirmed: false) != nil, #line)
    try require(first.chose == nil && !first.enabled && !first.skipped && first.agreed == before && home.settings.object(forKey: Summaries.key) == nil, #line)
    first.skip()
    try require(abandoned.apply(to: first, confirmed: true) != nil && first.skipped && first.chose == nil, #line)
    let off = home.open()
    try require(off.skipped && !off.enabled && off.chose == nil, #line)
    let stale = WriterAsk(.codex, for: off)
    off.skip()
    try require(stale.apply(to: off, confirmed: true) != nil && !off.enabled, #line)
    try require(off.choose(nil, .claude) && !off.enabled && off.backup == .claude && off.skipped && off.chose == nil, #line)
    off.language = "en"
    let still = home.open()
    try require(still.skipped && still.backup == .claude && still.language == "en" && !still.enabled && still.chose == nil, #line)
    let start = WriterAsk(.codex, for: still)
    try require(["OpenAI", "Claude Code"].allSatisfy(start.message.contains), #line)
    home.now = Case.at("05T10:07")
    await home.go(still)
    try require(home.sent.isEmpty && start.apply(to: still, confirmed: true) == nil && still.enabled && !still.skipped && still.chose == .codex, #line)
    try require(start.apply(to: still, confirmed: true) != nil, #line)
    let writing = home.open()
    home.paused = true
    home.now = Case.at("05T10:17")
    await home.go(writing)
    try require(home.sent.isEmpty && writing.enabled && writing.chose == .codex && writing.backup == .claude, #line)
    home.paused = false
    await home.go(writing)
    try require(home.sent == ["05T10:00"], #line)
    let switchToBackup = WriterAsk(.claude, for: writing)
    try require(switchToBackup.apply(to: writing, confirmed: false) != nil && writing.chose == .codex && writing.backup == .claude, #line)
    writing.enabled = false
    try require(switchToBackup.apply(to: writing, confirmed: true) != nil && !writing.enabled, #line)
    home.now = Case.at("05T11:07")
    let stopped = home.open()
    await home.go(stopped)
    try require(!stopped.skipped && !stopped.enabled && stopped.chose == .codex && home.sent.count == 1, #line)
    let resume = WriterAsk(.claude, for: stopped)
    try require(resume.apply(to: stopped, confirmed: true) == nil && stopped.enabled && stopped.chose == .claude && stopped.backup == nil, #line)
    home.now = Case.at("05T11:17")
    await home.go(stopped)
    try require(home.sent == ["05T10:00", "05T11:00"], #line)

    // A pending rewrite and a requested backfill follow the new recipient,
    // without picking up any other time when summaries were off.
    let rewrite = Case.at("05T10:00"), plan = stopped.plan(.short, rewrite)
    guard case .write = plan else { throw PrivateFile.invalid }
    stopped.away = { true }
    stopped.fill(Case.at("05T09:45"), rewrite)
    _ = stopped.carryOut(plan, .short, rewrite)
    let notice = try await home.ask("update_settings", ["summaryWriter": "codex"])
    try require(notice.contains("backfills and rewrites") && notice.contains("goes to Codex") && stopped.writer == .claude, #line)
    let swap = WriterAsk(.codex, for: stopped)
    try require(swap.message.contains("OpenAI") && swap.apply(to: stopped, confirmed: true) == nil, #line)
    stopped.away = { false }
    await home.go(stopped)
    try require(home.sent == ["05T10:00", "05T11:00", "05T10:00", "05T09:45"] && stopped.rewriting?.state == .done, #line)
    try require(SummaryFile.list(stopped.resources, reading: true).filter { $0.head?.writer?.hasPrefix("Codex") == true }.count == 2, #line)

    // Through an assistant. A backup (including Codex) can be saved without
    // making anyone the primary. The model names remain in the candidate list.
    let chat = try Case(root.appendingPathComponent("Chat")), waiting = chat.open()
    chat.now = Case.at("05T10:07")
    func set(_ body: [String: Any]) async throws -> String { try await chat.ask("update_settings", body) }
    let initial = try await chat.ask("get_settings", [:])
    let candidates = Records.row(Data(initial.utf8))?["summaryWriters"] as? [[String: String]]
    try require(initial.contains(#""summaryWriter":null"#) && initial.contains(#""summaryModel":null"#) && candidates?.compactMap { $0["model"] } == [Codex.model, ClaudeCode.model, "auto", "default", "auto", "grok-4.7"], #line)
    try require(try await set(["summaryModel": "m"]).contains("No primary writer") && !waiting.enabled, #line)
    let savedBackup = try await set(["summaryBackup": "codex", "summaryLanguage": "en"])
    try require(savedBackup.contains(#""summaryBackup":"codex""#) && savedBackup.contains(#""summaryModel":null"#) && waiting.chose == nil && !waiting.enabled && !waiting.skipped, #line)
    try require(try await set(["summaryBackupModel": "m"]).contains(#""summaryBackupModel":"m""#) && waiting.chose == nil && waiting.backup == .codex && !waiting.enabled, #line)
    try require(try await set(["summaryWriter": "codex", "summaryBackup": "codex"]).hasPrefix("NO"), #line)
    let writer: [String: Any] = ["summaryWriter": "codex", "summaryBackup": "claude-code"]
    let yes = writer.merging(["confirmed": true]) { $1 }
    let denied = try await set(yes)
    let prompt = try await set(writer)
    try require(denied.contains("has not been told") && prompt.contains("OpenAI") && prompt.contains("goes to Claude Code") && !waiting.enabled, #line)
    try require(try await set(["summaries": false]).contains(#""summariesSkipped":true"#) && waiting.skipped, #line)
    try require(try await set(yes).contains("has not been told") && !waiting.enabled, #line)
    let ask = try await set(writer)
    guard let id = ask.components(separatedBy: "and preview ").last?.split(separator: " ").first else { throw PrivateFile.invalid }
    try require(try await set(yes.merging(["preview": String(id)]) { $1 }).contains(#""summariesEnabled":true"#), #line)
    try require(waiting.enabled && !waiting.skipped && waiting.chose == .codex && waiting.backup == .claude && waiting.model(of: .codex) == "m", #line)
    try require(try await set(["summaryWriter": "claude-code", "summaries": false]).contains(#""summariesEnabled":false"#) && waiting.chose == .claude && !waiting.enabled && waiting.backup == nil, #line)
    try require(try await set(["summaryModel": "second"]).contains(#""summaryModel":"second""#) && !waiting.enabled, #line)
    try require(try await set(["summaryWriter": "claude-code"]).contains("Anthropic") && !waiting.enabled, #line)

    // A saved writer is kept. Reinstall clears a refusal too.
    let old = try Case(root.appendingPathComponent("Old"))
    old.settings.set(try JSONEncoder().encode(SummaryWriter.codex), forKey: Summaries.writerKey)
    let saved = old.open()
    try require(!saved.enabled && saved.chose == .codex, #line)
    Resident.forgetChoices(old.settings)
    old.open().skip()
    try require(old.open().skipped, #line)
    Resident.forgetChoices(old.settings)
    try require(!old.open().skipped, #line)
    old.settings.set(true, forKey: Summaries.key)
    // A switch without a writer is on for nobody.
    let nobody = old.open()
    try require(!nobody.enabled && nobody.chose == nil, #line)

    // An existing service can have its model edited while off.
    let ownHome = try Case(root.appendingPathComponent("Own")), service = ownHome.open()
    let own = ModelService(name: "Mine", url: "https://mine.invalid/v1", model: "first")
    var updated = own
    updated.model = "second"
    service.choose(.service(own), nil)
    let edit = WriterAsk(.service(updated), for: service, key: "k", enable: false)
    try require(edit.apply(to: service, confirmed: true) == nil && !service.enabled && service.writer == .service(updated), #line)
}

/// Spec: processing.md 摘要, 什么时候写
/// Spec: privacy.md 承诺和目标, 产品选择
/// Spec: storage.md 承诺和目标, 删除
/// Spec: product.md 怎么用
@MainActor
func checkCases(in root: URL, _ require: (Bool, Int) throws -> Void) async throws {
    let files = FileManager.default, zone = SummaryLevel.zone
    defer { SummaryLevel.zone = zone }
    func at(_ text: String) -> Date { Case.at(text) }
    func new(_ name: String, on: String? = "05T10:00") async throws -> (Case, Summaries) {
        let home = try Case(root.appendingPathComponent(name)), one = home.open()
        if let on { home.now = at(on); one.enabled = true; await home.go(one) }
        return (home, one)
    }

    try await checkSelection(in: root, require)

    // Records are deleted while they are put into words. Nobody gets them any more, and the rest is written.
    for later in [false, true] {
        let (home, one) = try await new("Deleted \(later)")
        one.choose(.claude, nil)
        let words = (0..<300).map { Case.row("05T10:0\($0 % 9)", "Doomed \($0) " + String(repeating: "x", count: 500)) }
        try home.write("segments/2026-01-05T10-00-00Z/events.jsonl", words)
        try home.click(["05T10:12"])
        home.now = at("05T10:20")
        var result: Erase.Result?
        one.ready = {
            one.ready = {}
            let act = { result = home.app.erase(at("05T10:00") ..< at("05T10:10")) }
            if later { Task { @MainActor in act() } } else { act() }
        }
        await home.go(one)
        try require(result?.rows == 300 && result?.left == [] && home.script.inputs.isEmpty, #line)
        await home.go(one)
        try require(home.sent == ["05T10:00"] && !home.script.inputs[0].contains("Doomed") && home.script.inputs[0].contains("button: Save"), #line)
    }
    // One that lasted beyond its window, of which the end is deleted, goes as a whole.
    let (lasting, slow) = try await new("Lasting")
    try lasting.click(["05T10:05"])
    try lasting.write("segments/2026-01-05T10-10-00Z/events.jsonl", [Case.row("05T10:14", "Long drag", until: 240)])
    lasting.now = at("05T10:20")
    lasting.script.during = {
        lasting.script.during = nil
        lasting.texts.append(lasting.handed)
        _ = lasting.app.erase(at("05T10:17") ..< at("05T10:19"))
    }
    await lasting.go(slow)
    try require(lasting.texts[0].contains("Long drag") && slow.writtenForCheck.isEmpty, #line)
    lasting.script.during = {
        lasting.texts.append(lasting.handed)
    }
    await lasting.go(slow)
    try require(lasting.sent.count == 2 && !lasting.texts[1].contains("Long drag") && lasting.texts[1].contains("Save") && slow.writtenForCheck.count == 1, #line)
    // A note from before that is deleted goes with no request any more.
    for registered in [false, true] {
        let (noted, notes) = try await new("Note \(registered)")
        notes.choose(.claude, nil)
        try noted.click(["05T10:01", "05T10:16"])
        await noted.run(notes, until: at("05T10:20"))
        noted.now = at("05T10:32")
        try require(Summaries.before(at("05T10:15"), .short, in:notes.resources).count == 1, #line)
        var deleted: Summaries.Deleted?
        notes.ready = {
            notes.ready = {}
            if registered { Task { @MainActor in deleted = notes.delete(.short, at("05T10:00")) } }
            else { deleted = notes.delete(.short, at("05T10:00")) }
        }
        let before = noted.script.inputs.count
        await noted.go(notes)
        await noted.go(notes)
        try require(deleted == .init() && noted.script.inputs.count == before + 1 &&
                    noted.sent.last == "05T10:15" && !noted.script.inputs.last!.contains("EARLIER NOTE"), #line)
    }

    // A pause between the two sides of prompt assembly. A postponed
    // request is eligible immediately when recording resumes.
    let (delayed, pending) = try await new("Pause before sending")
    try delayed.click(["05T10:01"])
    delayed.now = at("05T10:20")
    pending.ready = {
        pending.ready = {}
        pending.held = {
            pending.held = { delayed.paused }
            delayed.paused = true
            return false
        }
    }
    await delayed.go(pending)
    try require(delayed.paused && delayed.sent.isEmpty && pending.trouble.isEmpty, #line)
    delayed.paused = false
    await delayed.go(pending)
    try require(delayed.sent == ["05T10:00"], #line)

    // The short note is the sole source of an in-flight overview.
    // Deleting it must revoke even a successful model reply.
    let (source, parent) = try await new("Removed child", on:"05T06:00")
    try source.click(["05T10:01"])
    source.now = at("05T10:20")
    await source.go(parent)
    try require(source.sent == ["05T10:00"], #line)
    var removed: Summaries.Deleted?
    source.script.during = {
        source.script.during = nil
        removed = parent.delete(.short, at("05T10:00"))
    }
    source.now = at("05T12:02")
    await source.go(parent)
    try require(removed == .init() && source.sent == ["05T10:00", "05T06:00 long"] &&
                SummaryFile.list(parent.resources).isEmpty, #line)
    await source.go(parent)
    try require(source.sent.count == 2 && SummaryFile.list(parent.resources).isEmpty, #line)

    // They went off, and that could not be kept. After a restart nothing of the time between is written.
    let (kept, on) = try await new("Kept")
    chmod(kept.memory.path, 0o500)
    kept.now = at("05T10:07")
    on.enabled = false
    try kept.write("clipboard.jsonl", [#"{"kind":"clipboard.text","text":"between","foreground":"example.A","timestamp":"2026-01-05T10:21:00Z"}"#])
    kept.now = at("05T11:07")
    on.enabled = true
    chmod(kept.memory.path, 0o700)
    let again = kept.open()
    try kept.click(["05T11:08"])
    kept.now = at("05T11:20")
    await kept.go(again)
    try require(kept.sent == ["05T11:00"], #line)

    // A summary at the edge of a day of the clock there. The long one is written once.
    SummaryLevel.zone = TimeZone(identifier: "Asia/Kathmandu")!
    let (across, once) = try await new("Across", on: "05T13:00")
    try files.createDirectory(at: once.resources, withIntermediateDirectories: true)
    try PrivateFile.create(Data(note.utf8), at: once.resources.appendingPathComponent("2026-01-05T00-00-00-abcd-15min-memory-summary.md"))
    try across.click(["05T02:21"])
    let whole: [String: Any] = ["from": "2026-01-04T18:15:00Z", "to": "2026-01-05T06:15:00Z"]
    try require(try await across.ask("write_summaries", whole).hasPrefix("NO Nothing was sent yet."), #line)
    _ = try await across.ask("write_summaries", whole.merging(["confirmed": true]) { $1 })
    await across.go(once)
    await across.go(once)
    try require(across.sent == ["05T02:15", "05T00:15 long", "04T18:15 long"], #line)
    SummaryLevel.zone = zone

    // The user agreed to these windows and these receivers, and to no others.
    let (bound, fill) = try await new("Bound")
    try bound.click(["04T08:10", "04T08:16", "04T08:21", "04T12:01"])
    let odd: [String: Any] = ["from": "2026-01-04T08:14:00Z", "to": "2026-01-04T08:21:30Z"], yes = odd.merging(["confirmed": true]) { $1 }
    let told = try await bound.ask("write_summaries", odd)
    try require(told.contains("From 2026-01-04T08:00:00Z to 2026-01-04T08:30:00Z, in whole windows, 2 summaries of a quarter of an hour and 0 of six hours"), #line)
    fill.choose(.claude, nil)
    try require(try await bound.ask("write_summaries", yes).contains("has not been told") && bound.sent.isEmpty, #line)
    try require(try await bound.ask("write_summaries", odd).contains("Claude Code"), #line)
    fill.choose(.claude, .codex)
    try require(try await bound.ask("write_summaries", yes).contains("has not been told"), #line)
    _ = try await bound.ask("write_summaries", ["all": true])
    try bound.click(["04T12:16"])
    try require(try await bound.ask("write_summaries", ["all": true, "confirmed": true]).contains("has not been told"), #line)
    _ = try await bound.ask("write_summaries", odd)
    try require(try await bound.ask("write_summaries", yes).contains("started"), #line)
    await bound.go(fill)
    try require(bound.sent == ["04T08:15", "04T08:00"], #line)
    // Only a copy, only a second file of the window, and only a long one that is missing. A deleted one is not.
    try bound.write("clipboard.jsonl", [#"{"kind":"clipboard.text","text":"copied","foreground":"example.A","timestamp":"2026-01-04T09:18:00Z"}"#])
    let copy = await fill.missing(at("04T09:15"), at("04T09:30")), long = await fill.missing(at("04T06:00"), at("04T09:00"))
    try require(copy?.short == [at("04T09:15")] && copy?.long == [] && long?.isEmpty == true, #line)
    let day = await fill.missing(at("04T06:00"), at("04T12:00"))
    try require(day?.long == [at("04T06:00")] && day?.short == [at("04T09:15")], #line)
    _ = fill.delete(.short, at("04T08:00"))
    let gone = await fill.missing(at("04T08:00"), at("04T08:15"))
    try require(gone?.isEmpty == true, #line)

    // In a pause, what was asked for goes on after a restart as well.
    let (pause, held) = try await new("Pause")
    try pause.click(["04T08:01", "05T10:01"])
    (pause.paused, pause.now) = (true, at("05T10:20"))
    pause.script.failure = Writing.Failure.signedOut
    held.fill(at("04T08:00"), at("04T08:15"))
    await pause.go(held)
    pause.script.failure = nil
    pause.script.inputs = []
    let after = pause.open()
    await pause.go(after)
    try require(pause.sent == ["04T08:00"], #line)
    // Taken away and installed again: what was asked for then is asked about again.
    after.fill(at("04T09:00"), at("04T09:15"))
    try pause.click(["04T09:01"])
    Resident.forgetChoices(pause.settings)
    pause.paused = false
    pause.now = at("05T11:05")
    let fresh = pause.open()
    await pause.go(fresh)
    fresh.enabled = true
    await pause.go(fresh)
    pause.now = at("05T11:20")
    await pause.go(fresh)
    try require(!pause.sent.contains("04T09:00"), #line)

    // After it could not be used, the latest one is still the first.
    let (order, latest) = try await new("Order")
    try order.click(["05T10:01", "05T10:16"])
    (order.now, order.script.failure) = (at("05T10:32"), Writing.Failure.signedOut)
    await order.go(latest)
    (order.now, order.script.failure) = (at("05T10:34"), nil)
    await order.go(latest)
    try require(order.sent == ["05T10:15", "05T10:15", "05T10:00"], #line)
    // Until when is known. Nothing is sent before that, not even by a wish, and choosing again tries at once.
    try order.click(["05T10:31"])
    (order.now, order.script.failure) = (at("05T10:50"), Writing.Failure.failed("HTTP 429 retry-after: 3600 {}"))
    order.script.inputs = []
    await order.run(latest, until: at("05T11:40"))
    if case .write = latest.plan(.short, at("05T10:00")) { _ = latest.carryOut(latest.plan(.short, at("05T10:00")), .short, at("05T10:00")) }
    await order.go(latest)
    try require(order.sent == ["05T10:30"] && latest.trouble.contains("暂时限制了请求的次数") && latest.trouble.contains("1-5 11:50 恢复") && latest.rewriting?.state == .failed, #line)
    latest.choose(.claude, nil)
    order.script.failure = nil
    await order.go(latest)
    try require(order.sent == ["05T10:30", "05T10:30"], #line)

    // Too much at the moment, with a backup: until then nobody gets it. Where
    // nobody says until when, or it is an error of the service, it is tried
    // three times more, and then the backup writes.
    let codex = "earlier summaries at `", second = SummaryWriter.service(ModelService(name: "Spare", url: "https://spare.invalid/v1", model: "s"))
    for (index, (failure, known)) in [("HTTP 429 retry-after: 1200 {}", true), ("HTTP 503 retry-after: 1200 {}", true), ("HTTP 429 {}", false), ("HTTP 502 {}", false), ("API Error: 529 Overloaded", false),
                             ("HTTP 429 retry-after: 1200 Rate limit reached for requests per minute", true), ("HTTP 429 Rate limit reached for requests per minute", false), (#"API Error: 429 {"type":"rate_limit_error"}"#, false)].enumerated() {
        let (brief, spared) = try await new("Brief \(index)")
        func got(_ first: Bool) -> Int { brief.script.inputs.filter { $0.contains(codex) == first }.count }
        spared.choose(.codex, second)
        try brief.click(["05T10:01"])
        (brief.script.failure, brief.script.only) = (Writing.Failure.failed(failure), codex)
        brief.now = at("05T10:20")
        await brief.run(spared, until: at("05T10:26"))
        try require(got(true) == (known ? 1 : 3) && got(false) == 0 && !spared.isHelped && spared.trouble.contains("摘要先停着"), #line)
        await brief.run(spared, until: at("05T10:39"))
        try require(got(true) == (known ? 1 : 4) && got(false) == (known ? 0 : 1) && spared.writtenForCheck.count == (known ? 0 : 1) && spared.isHelped != known, #line)
        brief.script.failure = nil
        await brief.run(spared, until: at("05T10:42"))
        try require(got(true) == (known ? 2 : 4) && got(false) == (known ? 0 : 1) && spared.writtenForCheck.count == 1, #line)
    }
    // Again and again in a minute: that is still a word about when. Nobody says that the backup writes, though it once did.
    let (often, asked) = try await new("Often")
    asked.choose(.codex, second)
    try often.click(["05T10:01"])
    (often.script.failure, often.script.only, often.now) = (Writing.Failure.signedOut, codex, at("05T10:20"))
    await often.go(asked)
    try require(asked.isHelped, #line)
    try often.click(["05T10:16"])
    often.script.failure = Writing.Failure.failed("HTTP 429 retry-after: 60 {}")
    often.script.inputs = []
    await often.run(asked, until: at("05T10:50"))
    try require(often.script.inputs.count > 6 && often.script.inputs.allSatisfy { $0.contains(codex) } && !asked.isHelped && asked.trouble.contains("摘要先停着"), #line)
    // What was said about when counts beyond a restart, and is no try that failed.
    let (rest, waited) = try await new("Rest")
    waited.choose(.codex, second)
    try rest.click(["05T10:01"])
    (rest.script.failure, rest.script.only, rest.now) = (Writing.Failure.failed("HTTP 429 retry-after: 1200 {}"), codex, at("05T10:20"))
    await rest.go(waited)
    let afterwards = rest.open()
    await rest.run(afterwards, until: at("05T10:39"))
    try require(rest.script.inputs.count == 1 && afterwards.trouble.contains("1-5 10:40 恢复") && !afterwards.isHelped, #line)
    // Choosing again tries at once, and nothing of it is left.
    afterwards.choose(.claude, second)
    try require(afterwards.trouble.isEmpty && rest.open().first.down == nil, #line)
    let (mixed, both) = try await new("Mixed")
    both.choose(.codex, second)
    func gave() -> Int { mixed.script.inputs.filter { !$0.contains(codex) }.count }
    try mixed.click(["05T10:01"])
    (mixed.script.failure, mixed.script.only, mixed.now) = (Writing.Failure.failed("HTTP 429 retry-after: 60 {}"), codex, at("05T10:20"))
    await mixed.run(both, until: at("05T10:24"))
    mixed.script.failure = Writing.Failure.failed("HTTP 502 {}")
    await mixed.run(both, until: at("05T10:28"))
    try require(gave() == 0 && mixed.script.inputs.count >= 6, #line)
    await mixed.run(both, until: at("05T10:36"))
    try require(gave() == 1, #line)
    // The time that it says need not be right. Once an hour it gets the latest window, also after a restart, and the backup nothing for that.
    for (index, (failure, spare)) in [("You’ve hit your usage limit. Try again at Jan 6th, 2026 8:58 AM.", nil), ("HTTP 429 retry-after: 86400 {}", second)].enumerated() {
        let (hourly, early) = try await new("Hourly \(index)", on: "05T06:00")
        early.choose(.codex, spare)
        try hourly.click(["05T06:01", "05T06:31", "05T07:31"])
        (hourly.script.failure, hourly.now) = (Writing.Failure.failed(failure), at("05T06:20"))
        await hourly.run(early, until: at("05T08:50"))
        try require(hourly.sent == ["05T06:00", "05T06:30", "05T07:30"], #line)
        let restarted = hourly.open()
        await hourly.run(restarted, until: at("05T09:19"))
        try require(hourly.sent.count == 3 && restarted.trouble.contains("恢复"), #line)
        await hourly.run(restarted, until: at("05T11:30"))
        try require(hourly.sent.count == 6 && hourly.script.inputs.allSatisfy { $0.contains(codex) } && !restarted.isHelped, #line)
        // It is back long before that, and all that waited is written, the latest first.
        hourly.script.failure = nil
        await hourly.run(restarted, until: at("05T12:19"))
        try require(hourly.sent.count == 6, #line)
        await hourly.run(restarted, until: at("05T12:25"))
        try require(hourly.sent.dropFirst(6) == ["05T07:30", "05T06:30", "05T06:00", "05T06:00 long"] && restarted.trouble.isEmpty, #line)
    }
    // Being too much with a time is not counted, and being too much is not counted with an error of its own.
    let (counted, apart) = try await new("Counted")
    apart.choose(.codex, second)
    try counted.click(["05T10:01"])
    (counted.script.failure, counted.script.only, counted.now) = (Writing.Failure.failed("HTTP 429 retry-after: 60 {}"), codex, at("05T10:20"))
    await counted.run(apart, until: at("05T10:24"))
    counted.script.failure = Writing.Failure.failed("HTTP 429 {}")
    await counted.run(apart, until: at("05T10:26"))
    counted.script.failure = Writing.Failure.failed("HTTP 502 {}")
    await counted.run(apart, until: at("05T10:33"))
    try require(counted.script.inputs.count >= 8 && counted.script.inputs.allSatisfy { $0.contains(codex) } && apart.writtenForCheck.isEmpty, #line)
    // Both said until when. A restart asks neither before that.
    let (pair, neither) = try await new("Pair")
    neither.choose(.codex, second)
    try pair.click(["05T10:01"])
    (pair.script.failure, pair.now) = (Writing.Failure.failed("HTTP 429 retry-after: 1200 insufficient quota"), at("05T10:20"))
    await pair.go(neither)
    let reopened = pair.open()
    try require(pair.script.inputs.count == 2 && reopened.first.down?.until == at("05T10:40") && reopened.second.down?.until == at("05T10:40"), #line)
    await pair.run(reopened, until: at("05T10:39"))
    try require(pair.script.inputs.count == 2, #line)
    // An error of its own four times, though it says each time that a minute is enough.
    let (hollow, promised) = try await new("Hollow")
    promised.choose(.codex, second)
    try hollow.click(["05T10:01"])
    (hollow.script.failure, hollow.script.only, hollow.now) = (Writing.Failure.failed("HTTP 500 retry-after: 60 {}"), codex, at("05T10:20"))
    await hollow.run(promised, until: at("05T10:22"))
    try require(hollow.script.inputs.count == 3 && promised.writtenForCheck.isEmpty, #line)
    await hollow.run(promised, until: at("05T10:24"))
    try require(hollow.script.inputs.count == 5 && promised.writtenForCheck.count == 1 && promised.isHelped, #line)
    // What a session says about itself is damaged, gone, or another one. Its records are used all the same, by all who read them. Only a trial stays out.
    let spoilt: [@Sendable (URL) throws -> Void] = [{ file in try PrivateFile.replace(file, with: Data("{".utf8)) }, { try FileManager.default.removeItem(at: $0) },
                            { try PrivateFile.replace($0, with: JSONSerialization.data(withJSONObject: (Records.row(PrivateFile.read($0)) ?? [:]).merging(["mvp": false]) { $1 })) },
                            { try PrivateFile.replace($0, with: JSONSerialization.data(withJSONObject: (Records.row(PrivateFile.read($0)) ?? [:]).merging(["id": UUID().uuidString]) { $1 })) }]
    for (index, change) in spoilt.enumerated() {
        let (doubt, careful) = try await new("Doubt \(index)"), odd = UUID()
        try doubt.write("segments/2026-01-05T10-00-00Z/events.jsonl", [Case.row("05T10:01", "All the same")], in: odd)
        try doubt.write("segments/2026-01-05T10-10-00Z/events.jsonl", [Case.row("05T10:16", "All the same")], in: odd)
        try doubt.write("clipboard.jsonl", [#"{"kind":"clipboard.text","text":"All the same","timestamp":"2026-01-05T10:31:00Z"}"#], in: odd)
        try doubt.click(["05T10:02"])
        let about = doubt.live.appendingPathComponent(odd.uuidString + "/run.json")
        try change(about)
        var given = ""
        doubt.script.during = { given += doubt.handed }
        await doubt.run(careful, until: at("05T10:50"))
        let trial = index == 2
        try require(doubt.sent == (trial ? ["05T10:00"] : ["05T10:00", "05T10:15", "05T10:30"]) && given.contains("Save") && given.contains("All the same") != trial, #line)
        // Query recovery keeps the folder ID even when the metadata disagrees.
        let found = try Query(root: doubt.live, summaries: doubt.place).answer("find", ["text": "All the same"])
        let recovered = Query.run(in: about.deletingLastPathComponent())
        try require(recovered?.id == odd && recovered?.isDaily == !trial, #line)
        try require((found["results"] as? [Any])?.count == (trial ? 0 : 3) && found["issues"] == nil, #line)
        let hour = at("05T10:00") ..< at("05T11:00"), held = doubt.live.appendingPathComponent(odd.uuidString + "/clipboard.jsonl")
        try require(try SummaryRecords.files(doubt.live, hour).contains { $0.path.contains(odd.uuidString) } != trial && SummaryRecords.copy([held], hour, from: doubt.live, to: doubt.place.appendingPathComponent("Copy")).files.isEmpty == trial, #line)
    }
    // What can still be read of it counts, and a folder with nothing in it is no session.
    let bits = root.appendingPathComponent("Bits/" + UUID().uuidString)
    try PrivateFile.create(Data("{}".utf8), at: { try files.createDirectory(at: bits, withIntermediateDirectories: true); return bits.appendingPathComponent("run.json") }())
    try require(Query.run(in: bits) == nil, #line)
    try PrivateFile.create(Data(#"{"kind":"clipboard.text","text":"x","timestamp":"2026-01-05T10:31:00Z"}"#.utf8 + [10]), at: bits.appendingPathComponent("clipboard.jsonl"))
    try PrivateFile.replace(bits.appendingPathComponent("run.json"), with: Data(#"{"content":false,"textClipboard":false,"started":"?"}"#.utf8))
    let partly = Query.run(in: bits)
    try require(partly?.started == at("05T10:31") && partly?.content == false && partly?.textClipboard == false && partly?.isDaily == true, #line)
    try PrivateFile.replace(bits.appendingPathComponent("run.json"), with: Data(#"{"mvp":false,"started":"?"}"#.utf8))
    try require(Query.run(in: bits)?.isDaily == false, #line)
    // Something was only copied in a time from before. That counts for an Agent as it does in the window.
    let (copied, chooser) = try await new("Copied", on: nil)
    try copied.write("clipboard.jsonl", [#"{"kind":"clipboard.text","text":"x","timestamp":"2026-01-04T10:01:00Z"}"#])
    copied.now = at("05T10:00")
    let sure = await chooser.missing(at("04T00:00"), at("05T10:00"))
    try require(chooser.roughly()() == 1 && sure?.short.count == 1, #line)
    try require(try await copied.ask("update_settings", ["summaries": true]).contains("about 1 quarters"), #line)

    // What each of them says, in their own words.
    for (text, kind) in [("You’ve hit your usage limit. Purchase more credits or try again at 8:58 AM.", Writing.Failure.Kind.spent), ("5-hour limit reached ∙ resets 3pm", .spent), ("You've hit your limit · resets 9am", .spent), ("HTTP 402 {}", .spent), (#"HTTP 429 {"code":"insufficient_quota"}"#, .spent), ("HTTP 429 You exceeded your current quota, please check your plan", .spent), ("HTTP 429 余额不足", .spent),
                         ("Rate limit reached for gpt in organization on tokens per min (TPM): Limit 30000", .busy), ("HTTP 429 Quota exceeded for requests per minute", .busy), ("Too Many Requests", .busy), ("API Error: 529 {}", .busy), ("HTTP 500 cannot balance the load", .broken), ("API Error: 503 upstream", .broken), ("Bad Gateway", .broken),
                         ("error sending request for url", .away), ("no such model", .other)] { try require(Writing.Failure.failed(text).kind == kind, #line) }

    // Used up is used up, also where it is said until when.
    let (spent, helper) = try await new("Spent")
    helper.choose(.codex, second)
    try spent.click(["05T10:01"])
    (spent.script.failure, spent.script.only, spent.now) = (Writing.Failure.failed("HTTP 429 retry-after: 1200 insufficient quota"), codex, at("05T10:20"))
    await spent.go(helper)
    try require(spent.script.inputs.count == 2 && helper.writtenForCheck.count == 1 && helper.isHelped, #line)

    // The fallback still gets its own view of the window. Cursor can read,
    // while Copilot receives the same window as text without file access.
    let (limited, backup) = try await new("CLI backup")
    backup.choose(.assistant(.cursor), .assistant(.copilot))
    try limited.click(["05T10:01"])
    (limited.script.failure, limited.script.only, limited.now) = (AssistantCLI.failure("usage limit"), "access: the records and earlier summaries included in this request", at("05T10:20"))
    await limited.go(backup)
    try require(limited.script.inputs.count == 2 && limited.script.inputs.last?.contains("access: no local files") == true && backup.isHelped &&
                SummaryFile.list(backup.resources, reading: true).first?.head?.writer == "GitHub Copilot (test)", #line)

    // The one that the user wants is the one that is being written. It is asked for once and there is one of it.
    let (same, wish) = try await new("Same")
    try same.click(["05T10:01"])
    same.now = at("05T10:20")
    same.script.during = {
        same.script.during = nil
        let plan = wish.plan(.short, at("05T10:00"))
        _ = wish.carryOut(plan, .short, at("05T10:00"))
    }
    await same.go(wish)
    try require(same.sent == ["05T10:00"] && SummaryFile.list(wish.resources).count == 1 && wish.rewriting?.state == .done, #line)

    // It fails. Then it is not tried once more by itself for the same wish.
    try same.click(["05T10:16"])
    (same.now, same.script.inputs, same.script.failure) = (at("05T10:32"), [], Writing.Failure.invalid)
    same.script.during = { same.script.during = nil; _ = wish.carryOut(wish.plan(.short, at("05T10:15")), .short, at("05T10:15")) }
    await same.go(wish)
    try require(same.sent == ["05T10:15"] && wish.rewriting?.state == .failed, #line)

    // Who writes was saved, and cannot be read. Nobody gets anything until the user has chosen again.
    let (torn, whose) = try await new("Torn")
    whose.choose(.claude, nil)
    try torn.click(["05T10:01"])
    torn.now = at("05T10:20")
    torn.settings.set(Data("{}".utf8), forKey: Summaries.writerKey)
    let nobody = torn.open()
    try torn.click(["04T10:00"])
    nobody.fill(at("04T10:00"), at("04T10:15"))
    await torn.go(nobody)
    try require(torn.sent.isEmpty && nobody.enabled && nobody.unread && nobody.trouble.contains("请重新选一次"), #line)
    try require(!nobody.choose(nil, nil) && nobody.unread && nobody.chose == nil, #line)
    try require(try await torn.ask("update_settings", ["summaryBackup": "claude-code"]).hasPrefix("NO") && nobody.unread, #line)
    try require(try await torn.ask("update_settings", ["summaryLanguage": "en"]).contains(#""summaryWriter":null"#) && nobody.unread, #line)
    let repair = WriterAsk(.claude, for: nobody)
    try require(repair.message.contains("Anthropic") && repair.apply(to: nobody, confirmed: true) == nil, #line)
    await torn.go(nobody)
    try require(torn.sent == ["05T10:00"] && nobody.trouble.isEmpty, #line)

    // The list of what the user deleted cannot be read. Nothing comes back.
    let (list, deleted) = try await new("List")
    try list.click(["05T10:01"])
    await list.run(deleted, until: at("05T10:20"))
    try require(deleted.delete(.short, at("05T10:00")) == .init(), #line)
    let lost = list.memory.appendingPathComponent(Summaries.leftOutFile)
    chmod(lost.path, 0)
    list.script.inputs = []
    let blind = list.open()
    await list.go(blind)
    try require(list.sent.isEmpty && blind.trouble.contains("清单读不出来"), #line)
    chmod(lost.path, 0o600)
    await list.go(blind)
    try require(list.sent.isEmpty && blind.trouble.isEmpty, #line)

    // A file of another time that cannot be read. This one is written all the same.
    let (other, fine) = try await new("Other")
    let old = UUID(), clips = try other.write("clipboard.jsonl", [#"{"kind":"clipboard.text","text":"old","foreground":"example.A","timestamp":"2025-09-01T10:21:00Z"}"#], in: old)
    try files.setAttributes([.modificationDate: at("01T00:00")], ofItemAtPath: clips.path)
    chmod(clips.path, 0)
    try other.click(["05T10:01"])
    other.now = at("05T10:20")
    await other.go(fine)
    chmod(clips.path, 0o600)
    try require(other.sent == ["05T10:00"] && fine.writtenForCheck.count == 1, #line)

    // One that lasted more than ten minutes is in a much later file.
    let (drag, found) = try await new("Drag")
    try drag.write("segments/2026-01-05T10-30-00Z/events.jsonl", [Case.row("05T10:14", until: 960)])
    drag.now = at("05T10:32")
    await drag.go(found)
    try require(drag.sent == ["05T10:00"], #line)
    // Also where all that is near that file is written already.
    try drag.click(["05T11:31", "05T11:46"])
    await drag.run(found, until: at("05T12:02"))
    drag.script.inputs = []
    try drag.write("segments/2026-01-05T11-40-00Z/events.jsonl", [Case.row("05T11:14", until: 1600)])
    await drag.go(found)
    try require(drag.sent.first == "05T11:00", #line)
    try require(try Summaries.job(.short, SummaryLevel.short.window(at("05T10:00")), live: drag.live, resources: found.resources) != nil, #line)

    // A manual request including an adjacent segment can uncover an
    // older long action missed by the automatic scan. Preview and write
    // must agree even after the two-day late-event search has narrowed.
    for extra in [false, true] {
        let (older, previous) = try await new("Long drag in an old segment \(extra)", on:"04T08:00")
        let first = at("04T08:00"), later = at("04T09:00"), end = at("04T09:15")
        older.now = at("04T08:15")
        previous.enabled = false
        let rows = [Case.row("04T08:14","Drag",until:2820)] + (extra ? [Case.row("04T09:02")] : [])
        try older.write("segments/2026-01-04T09-00-00Z/events.jsonl", rows)
        older.now = at("08T10:00")
        previous.enabled = true
        await older.go(previous)
        // The other quarter must never appear in this preview, even
        // though its only row was stored in the requested segment.
        let narrow = await previous.missing(later, end)
        try require(narrow?.from == later && narrow?.to == end && narrow?.short == (extra ? [later] : []), #line)
        let preview = await previous.missing(first, end)
        try require(older.sent.isEmpty && preview?.short == (extra ? [first, later] : [first]) && preview?.long.isEmpty == true, #line)
        // When the drag was alone, the approved range ends at 08:15.
        // A fresh process must still find that row in the 09:00 file.
        older.paused = true
        if let preview { previous.fill(preview.from, preview.to) }
        previous.finish()
        await previous.task?.value
        let restarted = older.open()
        await older.go(restarted)
        try require(older.sent == (extra ? ["04T09:00", "04T08:00"] : ["04T08:00"]), #line)
    }

    // What a query holds back or masks, the writer does not get either.
    let (masked, writer) = try await new("Masked", on: nil)
    let run = UUID()
    try masked.write("segments/2026-01-04T10-00-00Z/events.jsonl", [
        #"{"id":1,"kind":"keyboard.text_input","timestamp":"2026-01-04T10:01:00Z","app":{"bundleIdentifier":"example.A","secureInput":true},"keyboard":{"text":"hidden-one"}}"#,
        #"{"id":2,"kind":"window.changed","timestamp":"2026-01-04T10:02:00Z","app":{"bundleIdentifier":"example.A"},"window":{"title":"password: hidden-two and more"}}"#,
        #"{"id":3,"kind":"window.changed","timestamp":"2026-01-04T10:03:00Z","app":{"bundleIdentifier":"example.A"},"window":{"title":"Plain"}}"#], in: run)
    let part = try SummaryRecords.copy(try SummaryRecords.files(masked.live, SummaryLevel.short.window(at("04T10:00"))), SummaryLevel.short.window(at("04T10:00")), from: masked.live, to: masked.place.appendingPathComponent("copy"))
    let given = try String(contentsOf: part.files[0], encoding: .utf8)
    try require(!given.contains("hidden-one") && !given.contains("hidden-two") && given.contains("REDACTED") && given.contains("Plain") && part.rows.count == 2, #line)
    // A window with nothing else does not keep the ones before it.
    masked.now = at("04T09:00")
    writer.enabled = true
    try masked.write("segments/2026-01-04T10-20-00Z/events.jsonl", [#"{"id":1,"kind":"keyboard.text_input","timestamp":"2026-01-04T10:21:00Z","app":{"bundleIdentifier":"example.A","secureInput":true},"keyboard":{"text":"hidden-one"}}"#])
    masked.now = at("04T10:32")
    await masked.go(writer)
    try require(masked.sent == ["04T10:00"] && writer.waiting == 0, #line)

    // A minute that was deleted, and a pause of half of one, are told.
    let (beats, _) = try await new("Beats", on: nil)
    func beat(_ second: Int) -> String {
        let state = (300..<330).contains(second) ? #""state":"paused","reasons":["user"]"# : #""state":"running","routes":{"interface":"recording","clipboard":"recording"}"#
        return #"{"observed":{"at":"2026-01-05T10:\#(String(format: "%02d:%02d", second / 60, second % 60)).000Z","tick":1},"updatedAt":"2026-01-05T10:00:00Z",\#(state)}"#
    }
    try beats.write("health.jsonl", stride(from: 0, through: 930, by: 30).map(beat))
    func gaps() -> [String] { SummaryRecords.gaps(beats.live, at("05T10:00") ..< at("05T10:15")).map { SummaryInput.stamp($0.from).suffix(6).prefix(5) + "-" + SummaryInput.stamp($0.to).suffix(6).prefix(5) + " " + $0.why } }
    try require(gaps() == ["05:00-05:30 the user had paused recording"], #line)
    _ = beats.app.erase(at("05T10:08") ..< at("05T10:09"))
    try require(gaps() == ["05:00-05:30 the user had paused recording", "08:00-09:00 nothing was recorded, or it was deleted"], #line)

    // In another zone a long one still ends when it ended, is found by its time, and can be written again.
    SummaryLevel.zone = TimeZone(identifier: "Australia/Sydney")!
    func clock(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }
    let (moved, there) = try await new("Moved", on: nil)
    moved.now = clock("2026-04-04T13:00:00Z")
    there.enabled = true
    await moved.go(there)
    try moved.write("segments/2026-04-04T19-30-00Z/events.jsonl", [Case.row("05T10:00").replacingOccurrences(of: "2026-01-05T10:00", with: "2026-04-04T19:31")])
    moved.now = clock("2026-04-04T20:30:00Z")
    await moved.go(there)
    let hours = SummaryFile.list(there.resources).last { $0.level == .long }
    try require(hours?.end == clock("2026-04-04T20:00:00Z") && hours?.parts == [clock("2026-04-04T19:30:00Z")], #line)
    SummaryLevel.zone = TimeZone(identifier: "Asia/Tokyo")!
    let query = Query(root: moved.live, summaries: there.resources)
    try require(SummaryFile.list(there.resources).last { $0.level == .long }?.end == clock("2026-04-04T20:00:00Z") && query.answer("summaries", ["since": "2026-04-04T19:40:00Z", "before": "2026-04-04T19:59:00Z"])["matches"] as? Int == 2, #line)
    let count = moved.script.inputs.count
    let confirmation = try await moved.ask("rewrite_summary", ["level": "6h", "start": "2026-04-04T13:00:00Z"])
    try require(confirmation.contains("this is replaced") && confirmation.contains("14 days") && confirmation.contains("quota"), #line)
    _ = try await moved.ask("rewrite_summary", ["level": "6h", "start": "2026-04-04T13:00:00Z", "confirmed": true])
    await moved.go(there)
    try require(moved.script.inputs.count == count + 1 && moved.script.inputs.last!.contains("`2026-04-04T13:00:00Z to 2026-04-04T20:00:00Z`") && SummaryFile.list(there.resources).filter { $0.level == .long }.count == 1, #line)
    SummaryLevel.zone = zone

    // A short one that comes late is shown until the long one is written once more, with it. One that is written again changes nothing.
    let (late, last) = try await new("Late", on: "05T06:00")
    try late.click(["05T10:01", "05T10:16"])
    (late.script.failure, late.script.only) = (Writing.Failure.invalid, "05T10:00:00Z to")
    await late.run(last, until: at("05T14:30"))
    try require(late.sent.last == "05T06:00 long" && last.writtenForCheck.map(\.level) == [.long], #line)
    let name = last.writtenForCheck[0].id
    late.script.failure = nil
    late.script.inputs = []
    last.ready = { if last.writtenForCheck.count == 2 { last.enabled = false } }
    await late.run(last, until: at("05T16:00"))
    let visibleLevels = last.writtenForCheck.map(\.level)
    try require(late.sent == ["05T10:00"] && (visibleLevels == [.long, .short] || visibleLevels == [.short, .long]), #line)
    last.ready = {}
    last.enabled = true
    await late.run(last, until: at("05T16:10"))
    try require(late.sent == ["05T10:00", "05T06:00 long"] && last.writtenForCheck.map(\.id) == [name] && last.writtenForCheck[0].parts?.count == 2, #line)
    _ = last.carryOut(last.plan(.short, at("05T10:00")), .short, at("05T10:00"))
    await late.run(last, until: at("05T18:00"))
    try require(late.sent == ["05T10:00", "05T06:00 long", "05T10:00"], #line)
    // Nobody writes what is only headings.
    // Sources that were not there go, and one of which a part is missing or a guess is put right.
    let two: Set = ["2026-01-05T10-00-00-abcd-15min-memory-summary.md", "2026-01-05T10-15-00-efgh-15min-memory-summary.md"], file = "/S/segments/2026-01-05T10-00-00Z/events.jsonl"
    let listed = SummaryFile.cited("Not 2026-01-05T09-00-00-zzzz-15min-memory-summary.md\n## Citations\n\n- `/x/2026-01-05T10-00-00-abcd-15min-memory-summary.md`\n- 2026-01-05T10-15-00-15min-memory-summary.md\n- 2026-01-05T10-15-00-*-15min-memory-summary.md\n- 2026-01-05T09-00-00-zzzz-15min-memory-summary.md\n- /L\(file)\n- /L/S/segments/2026-01-05T09-00-00Z/events.jsonl\n- notes.txt", notes: two, records: [file])
    try require(listed == "Not 2026-01-05T09-00-00-zzzz-15min-memory-summary.md\n## Citations\n\n- `/x/2026-01-05T10-00-00-abcd-15min-memory-summary.md`\n- 2026-01-05T10-15-00-efgh-15min-memory-summary.md\n- 2026-01-05T10-15-00-efgh-15min-memory-summary.md\n- /L\(file)\n- notes.txt", #line)
    try require(!SummaryFile.valid("---\ntitle: A\ndescription: B\napplications: []\n---\n## Memory summary\n## Recording summary\n## Citations") && SummaryFile.valid(note), #line)

    // Exercise the actual window index and folding path with 12,000
    // headings. Check the time boundaries as well as the result count.
    let year = (0..<12_000).map { index -> SummaryFile in
        let level = index % 24 == 0 ? SummaryLevel.long : .short, start = Date(timeIntervalSince1970: 1_767_225_600 + Double(index) * 900)
        return SummaryFile(URL(fileURLWithPath: "/x/" + SummaryFile.name(level, level.start(start))))!
    }.map { file in var file = file; file.head = .init(title: "A", detail: "B", apps: []); return file }
    let yearNotes = year.reversed().map { Note(file: $0, readable: true) }
    let began = Date()
    let index = NoteIndex(newestFirst: yearNotes)
    let shown = Notes.timeline(index.overlapping(year[0].start ..< year[year.count - 1].end))
    let elapsed = Date().timeIntervalSince(began)
    try require(shown.count == 500 && shown.allSatisfy(\.long) && shown.last?.id == year[0].id && elapsed < 1, #line)
}

extension Live.Run {
    /// What a session of the installed app says about itself, for one that was made up.
    /// Helper
    static func made(in folder: URL) throws {
        let file = folder.appendingPathComponent("run.json")
        guard let id = UUID(uuidString: folder.lastPathComponent), !FileManager.default.fileExists(atPath: file.path) else { return }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PrivateFile.create(JSONEncoder().encode(Live.Run(id: id, started: Date(timeIntervalSince1970: 1_767_225_600), label: "Synthetic", bundle: DailyScope.bundle, content: true, actions: true, mvp: true, scope: DailyScope.every)), at: file)
    }
}
