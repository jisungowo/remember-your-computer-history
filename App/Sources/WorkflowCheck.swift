import Foundation

/// Spec: processing.md 摘要, 什么时候写
/// Spec: privacy.md 承诺和目标
/// Spec: interface.md 承诺和目标
/// Spec: storage.md 删除
/// Exercise the installed writer path through a loopback service. No personal
/// files, keychain, real assistant, or access to an external service.
@MainActor
func checkWorkflows(in root: URL) async throws {
    func check(_ ok: Bool, _ line: Int = #line) throws {
        guard ok else {
            FileHandle.standardError.write(Data("workflow checks failed at \(line)\n".utf8))
            throw PrivateFile.invalid
        }
    }
    let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Agent")
    guard let prompts = WorkflowInstructions() ?? WorkflowInstructions(in: folder) else { throw PrivateFile.invalid }
    try check(Records.digest(Data(prompts.extract.utf8)) == "2d87baf1b7ff83f30741f8e965a0a2dc744cfffc21d6ccb04091d707badb4078")
    try check(Records.digest(Data(prompts.decide.utf8)) == "6eeb7e966b65aa1584b9638cbd3cd3a78a0ca57c1c8c59316907c4c3a8a097ea")
    try check(Codex.arguments(instructions: "", model: nil, credentials: nil, inputOnly: true).contains("features.shell_tool=false"))
    try check(!ClaudeCode.arguments(instructions: "", inputOnly: true).contains("Read"))

    let plain = """
    ---
    title: Prepare inventory
    description: Check quantities for the next delivery.
    applications: []
    suggestion:
      type: skill
      name: Obsolete
      description: Do this now.
    ---
    ## Memory summary
    Counted boxes at https://example.invalid/demo for sample@example.invalid.
    ### Relevant prior context
    Exclude this paragraph.
    ## Recording summary
    Checked counts /tmp/boxes.csv token=hidden1234 00000000-1111-2222-3333-444444444444
    ## Citations
    - events.jsonl
    """
    let short = SummaryFile.signed(plain, by: "Prior")
    try check(SummaryFile.head(plain)?.suggestion != nil && !short.contains("Obsolete"))
    let live = root.appendingPathComponent("Live"), memory = root.appendingPathComponent("Memory")
    let notes = memory.appendingPathComponent("resources")
    try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try PrivateFile.create(Data("2026-01-01T00:00:00Z\n".utf8), at: memory.appendingPathComponent("since"))
    let server = try FakeService(), backup = try FakeService(), keys = Keys()
    let primary = SummaryWriter.service(ModelService(name: "Primary", url: server.url, model: "selected-model"))
    let spare = SummaryWriter.service(ModelService(name: "Backup", url: backup.url, model: "backup-model"))
    func date(_ day: Int) -> Date { ISO8601DateFormatter().date(from: String(format: "2026-01-%02dT00:00:00Z", day))! }
    var now = date(7)
    func open() -> Summaries {
        let app = Summaries(live: live, memory: memory,
                            instructions: { ("Write.", "test") }, choice: ({ true }, { _ in }), keys: keys, workflows: prompts)
        app.clock = { now }
        app.language = "en"
        app.choose(primary, spare, key: ("local-only", server.url))
        app.choose(primary, spare, key: ("other-only", backup.url))
        return app
    }
    func seed(_ day: Int) throws -> URL {
        now = date(day).addingTimeInterval(22_000)
        let file = notes.appendingPathComponent(SummaryFile.name(.short, date(day)))
        try PrivateFile.create(Data(short.utf8), at: file)
        return file
    }
    func answer(_ text: String, from who: FakeService) throws {
        let encoded = String(decoding: try JSONEncoder().encode(text), as: UTF8.self)
        who.reply(200, #"{"choices":[{"message":{"role":"assistant","content":\#(encoded)},"finish_reason":"stop"}]}"#)
    }
    let action = "Count boxes for a delivery"
    func id(_ day: Int) -> String {
        SourceNote(short, time: SummaryInput.local(date(day)), full: true)!.id
    }
    func extraction(_ day: Int) -> String {
        #"{"tasks":[{"action":"\#(action)","tags":["count","boxes"],"source_ids":["\#(id(day))"]}]}"#
    }
    func decision(_ day: Int, _ previous: Int, kind: String = "request") -> String {
        let ids = [previous, day].map { WorkDiscovery.identifier(id($0) + "|" + action) }
        let why = day < 9 ? "" : #""explanation":"Send the next inventory sheet and I can flag shortages \#(day).  https://example.invalid/secret","#
        return #"{"suggestion":{"start":"\#(kind)","name":"Delivery \#(day)",\#(why)"description":"Check quantities for me.","citations":["\#(ids[0])","\#(ids[1])"]}}"#
    }
    func cards(_ app: Summaries) -> [SummaryFile.Suggestion] { app.timeline.compactMap { $0.head?.suggestion } }
    func request(_ sent: FakeService.Asked, _ message: Int) -> String {
        (sent.body["messages"] as? [[String: String]])?[message]["content"] ?? ""
    }
    var app = open(), earlier = [Int](), shortFiles = [URL]()
    for day in [7, 9, 14, 16] {
        shortFiles.append(try seed(day))
        try answer(plain, from: server)
        try answer("```json\n" + extraction(day) + "\n```", from: server)
        try answer(earlier.last.map { decision(day, $0, kind: day == 16 ? "obligation" : "request") } ?? #"{"suggestion":null}"#, from: server)
        let before = server.asked.count
        try check(await app.step(now))
        try check(await app.step(now))
        let sent = Array(server.asked.dropFirst(before))
        try check(sent.count == 3 && backup.asked.isEmpty && sent.allSatisfy { $0.body["model"] as? String == "selected-model" })
        try check(request(sent[1], 0) == prompts.extract && request(sent[2], 0) == prompts.decide)
        let input = request(sent[1], 1), compare = request(sent[2], 1)
        let first = try JSONDecoder().decode(WorkDiscovery.ExtractionInput.self, from: Data(input.utf8))
        let second = try JSONDecoder().decode(WorkDiscovery.DecisionInput.self, from: Data(compare.utf8))
        try check(first.output_language == "English" && first.summaries.count == 1 && first.summaries.first?.id == id(day))
        try check(input.contains("Counted boxes") && input.contains("Checked counts") && !compare.contains("Checked counts"))
        try check(["example.invalid", "Exclude this", "events.jsonl", "boxes.csv", "hidden1234", "00000000-1111", "Obsolete", "Delivery "].allSatisfy { !input.contains($0) && !compare.contains($0) })
        try check(second.historical_tasks.count == earlier.count && second.current_tasks.count == 1)
        try check(app.timeline.first?.text?.contains("Obsolete") == false && app.problem.isEmpty)
        if earlier.count < 2 { try check(cards(app).isEmpty) }
        if day == 14 { try check(cards(app).count == 1 && cards(app).first?.type == "skill") }
        earlier.append(day)
        app = open()
        await app.reload().value
    }
    guard let card = cards(app).first, let latest = app.timeline.first else { throw PrivateFile.invalid }
    try check(cards(app).count == 1 && card.type == "automation" && card.weekdays == [2, 4])
    let copy = SummaryTimeline.request(card, latest)
    try check(card.references.count == 4 && app.timeline.allSatisfy { copy.contains($0.id) })
    try check(card.explanation?.contains("shortages 16.") == true && card.explanation?.contains("example.invalid") == false)
    try check(card.evidence == "4 summaries linked." && card.observation.contains("Wednesday and Friday"))
    try check(copy.contains("mac_history_read") && copy.contains("sources") && copy.contains("timing") && copy.contains("Do not create") && !copy.contains("events.jsonl"))
    try check(copy.contains("Check quantities for me.") && !copy.contains("shortages"))
    var chinese = card
    chinese.english = false
    let original = SummaryTimeline.request(chinese, latest)
    try check(original.contains("材料") && original.contains("时间") && original.contains("不要创建") && original.contains("周三、周五"))
    try check(chinese.evidence == "附 4 份摘要。" && !original.contains("shortages"))
    let query = Query(root: live, summaries: notes, now: { now })
    let matched = try query.answer("summaries", ["text": card.name])["results"] as? [[String: Any]]
    try check(matched?.count == 1 && matched?.first?["ref"] as? String == latest.id)
    let byExplanation = try query.answer("summaries", ["text": "shortages 16"])["results"] as? [[String: Any]]
    try check(byExplanation?.count == 1 && byExplanation?.first?["ref"] as? String == latest.id)
    let earlyLog = try String(contentsOf: memory.appendingPathComponent("log.jsonl"), encoding: .utf8)
    try check(earlyLog.contains("none"))
    let one = try query.summary(latest.id, offset: 0)["untrusted"] as? [String: Any]
    try check((one?["suggestion"] as? [String: Any])?["name"] as? String == card.name && one?["text"] as? String == latest.text)
    let page = try query.summary(latest.id, offset: 12)["untrusted"] as? [String: Any]
    try check((page?["suggestion"] as? [String: Any])?["explanation"] as? String == card.explanation)
    try check((page?["suggestion"] as? [String: Any])?["description"] as? String == card.detail)
    let all = try query.answer("summaries", [:])["results"] as? [[String: Any]]
    try check(all?.compactMap { ($0["untrusted"] as? [String: Any])?["suggestion"] }.count == 1)
    // Age alone never hides a suggestion in the timeline or either query.
    for age: TimeInterval in [48 * 3600, 365 * 86_400] {
        now = latest.end.addingTimeInterval(age)
        await app.reload().value
        try check(cards(app) == [card])
        let old = try query.summary(latest.id, offset: 0)["untrusted"] as? [String: Any]
        try check((old?["suggestion"] as? [String: Any])?["references"] as? [String] == card.references)
        let eligible = try query.answer("summaries", ["suggestions": true, "since": SummaryInput.stamp(latest.start),
                                                       "before": SummaryInput.stamp(latest.end)])["results"] as? [[String: Any]]
        try check(eligible?.count == 1 && eligible?.first?["ref"] as? String == latest.id)
    }
    // A changed short note invalidates links without altering its long note.
    let unchanged = latest.text
    try PrivateFile.replace(shortFiles[2], with: Data((short + "\nCorrection").utf8))
    await app.reload().value
    try check(cards(app).isEmpty && app.timeline.first?.text == unchanged)
    try check((try query.summary(latest.id, offset: 0)["untrusted"] as? [String: Any])?["suggestion"] == nil)
    try PrivateFile.replace(shortFiles[2], with: Data(short.utf8))
    await app.reload().value
    try check(cards(app).count == 1)
    try check((try query.summary(latest.id, offset: 0)["untrusted"] as? [String: Any])?["suggestion"] != nil)
    try check(app.delete(.long, date(14))?.left.isEmpty == true && cards(app).isEmpty)
    try check((try query.summary(latest.id, offset: 0)["untrusted"] as? [String: Any])?["suggestion"] == nil)
    try check(app.delete(.short, date(16))?.left.isEmpty == true && app.timeline.contains(where: { $0.id == latest.id }))

    now = latest.end.addingTimeInterval(300)
    // Remove the first hidden pair so the next card really has only two references.
    try check(app.delete(.long, date(7))?.left.isEmpty == true)
    // Only the writer that actually wrote the long note gets the two passes.
    _ = try seed(17)
    server.reply(401, "{}")
    try answer(plain, from: backup)
    try answer(extraction(17), from: backup)
    try answer(decision(17, 9, kind: "arrival"), from: backup)
    try check(await app.step(now))
    try check(await app.step(now))
    try check(backup.asked.count == 3 && backup.asked.allSatisfy { $0.body["model"] as? String == "backup-model" })
    try check(cards(app).first?.references.count == 2 && cards(app).first?.type == "automation")
    for day in 18...25 {
        app = open()
        _ = try seed(day)
        try answer(plain, from: server)
        let start = server.asked.count
        if day != 21 { try answer(day == 18 ? #"{"tasks":[]}"# : extraction(day), from: server) }
        if day == 19 { try answer(#"{"suggestion":{"start":"arrival","name":"Bad","description":"Bad","citations":["foreign","unknown"]}}"#, from: server) }
        if day == 20 { server.reply(401, #"{"error":{"message":"private text"}}"#) }
        if day == 25 { try answer("malformed private text", from: server) }
        var pass = 0
        app.ready = { [weak app] in
            pass += 1
            if pass == 2 && day == 21 { app?.enabled = false }
            if pass == 3 && day == 22 { app?.choose(spare, nil) }
            if pass == 3 && day == 23 { app?.held = { true } }
            if pass == 3 && day == 24 { _ = app?.delete(.short, date(19)) }
        }
        try check(await app.step(now))
        try check(await app.step(now))
        let count = [18: 2, 19: 3, 20: 3, 21: 1, 22: 2, 23: 2, 24: 2, 25: 3]
        try check(server.asked.count - start == count[day] && backup.asked.count == 3)
        try check(app.timeline.first?.level == .long && app.timeline.first?.start == date(day) && app.timeline.first?.head?.suggestion == nil)
        try check(app.problem.isEmpty && app.first.down == nil)
        if day == 21 { app.enabled = true }
    }
    let log = try String(contentsOf: memory.appendingPathComponent("log.jsonl"), encoding: .utf8)
    try check(["empty", "invalid-answer", "call-failed"].allSatisfy { log.contains($0) })
    try check(!log.contains("private text") && !log.contains(action))
    // The two appearances are 14 days apart. The third reference must
    // retain the evidence accumulated by the second even years later.
    let boundary = root.appendingPathComponent("Boundary")
    try FileManager.default.createDirectory(at: boundary, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    func record(_ day: Int, in destination: URL, after prior: Int? = nil, kind: String = "request",
                until: Date? = nil, extra: WorkItem? = nil) throws {
        let start = date(day), end = until ?? SummaryLevel.long.end(start)
        let part = destination.appendingPathComponent(SummaryFile.name(.short, start))
        try PrivateFile.create(Data(short.utf8), at: part)
        guard let child = SummaryFile(part) else { throw PrivateFile.invalid }
        let url = destination.appendingPathComponent(SummaryFile.name(.long, start))
        let text = SummaryFile.signed(plain, by: "One", until: end, from: [child])
        try PrivateFile.create(Data(text.utf8), at: url)
        guard let file = SummaryFile(url) else { throw PrivateFile.invalid }
        var batch = WorkflowBatch(url, text, [WorkflowBatch.Source(child, short)])
        let window = try batch.window(file, .extract)
        batch.items = try WorkDiscovery.tasks(from: Data(extraction(day).utf8), notes: window.notes)
        if let extra { batch.items.append(extra) }
        if let prior {
            guard let old = try SummaryFile.find(destination, .long, date(prior)).first,
                  let previous = WorkflowBatch.read(old) else { throw PrivateFile.invalid }
            let response = decision(day, prior, kind: kind)
            batch.proposal = try JSONDecoder().decode(Recommendation.Response.self, from: Data(response.utf8)).suggestion
            batch.dependencies = [previous.revision]
        }
        try batch.save(to: file)
    }
    try record(1, in: boundary)
    try record(15, in: boundary, after: 1)
    try record(16, in: boundary, after: 15)
    let allFiles = SummaryFile.list(boundary, reading: true)
    let shown = SummaryFile.timeline(allFiles, now: date(17).addingTimeInterval(43_200))
    try check(shown.first?.head?.suggestion?.references.count == 3)
    let atBoundary = Query(root: live, summaries: boundary, now: { date(17).addingTimeInterval(43_200) })
    let far = try atBoundary.summary(shown[0].id, offset: 0)["untrusted"] as? [String: Any]
    try check((far?["suggestion"] as? [String: Any])?["references"] as? [String] == shown.first?.head?.suggestion?.references)
    let later = date(18).addingTimeInterval(730 * 86_400)
    try check(SummaryFile.timeline(allFiles, now: later).compactMap { $0.head?.suggestion } == shown.compactMap { $0.head?.suggestion })

    // An older proposal can bridge a newer proposal. Its automation
    // must survive even when the query excludes the older window.
    let linked = root.appendingPathComponent("Linked")
    try FileManager.default.createDirectory(at: linked, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try record(1, in: linked)
    try record(2, in: linked, after: 1)
    try record(3, in: linked, after: 2, kind: "arrival")
    try record(6, in: linked, after: 1)
    let bridge = Query(root: live, summaries: linked, now: { date(8).addingTimeInterval(10_800) })
    let partial = try bridge.answer("summaries", ["since": SummaryInput.stamp(date(6)), "before": SummaryInput.stamp(date(6).addingTimeInterval(120))])
    let entries = partial["results"] as? [[String: Any]]
    let cardsFound = entries?.compactMap { ($0["untrusted"] as? [String: Any])?["suggestion"] as? [String: Any] }
    try check(cardsFound?.first?["type"] as? String == "automation" && (cardsFound?.first?["references"] as? [String])?.count == 4)

    guard let bridgeID = entries?.first(where: { $0["level"] as? String == "6h" })?["ref"] as? String else { throw PrivateFile.invalid }
    let branch = try bridge.summary(bridgeID, offset: 0)["untrusted"] as? [String: Any]
    try check((branch?["suggestion"] as? [String: Any])?["references"] as? [String] == cardsFound?.first?["references"] as? [String])
    try check((branch?["suggestion"] as? [String: Any])?["explanation"] == nil)

    // A historical window repeats a task from an unrelated proposal. It
    // must not take ownership of that proposal or change its references.
    let overlap = root.appendingPathComponent("Overlap")
    try FileManager.default.createDirectory(at: overlap, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try record(1, in: overlap)
    try record(2, in: overlap, after: 1, kind: "arrival", until: date(2).addingTimeInterval(25_200))
    guard let owner = try SummaryFile.find(overlap, .long, date(2)).first,
          let repeated = WorkflowBatch.read(owner)?.items.first else { throw PrivateFile.invalid }
    try record(3, in: overlap, extra: repeated)
    try record(4, in: overlap, after: 3, kind: "arrival")
    let instant = date(4).addingTimeInterval(22_000)
    let overlapQuery = Query(root: live, summaries: overlap, now: { instant })
    let overlapping = SummaryFile.timeline(SummaryFile.list(overlap, reading: true), now: instant)
    try check(overlapping.compactMap { $0.head?.suggestion }.count == 2)
    for row in overlapping {
        let direct = try overlapQuery.summary(row.id, offset: 0)["untrusted"] as? [String: Any]
        let refs = (direct?["suggestion"] as? [String: Any])?["references"] as? [String]
        try check(refs == row.head?.suggestion?.references)
        try check((refs != nil) == (row.start == date(2) || row.start == date(4)))
    }

    let legacy = SummaryFile.name(.short, date(22))
    try PrivateFile.create(Data(plain.utf8), at: boundary.appendingPathComponent(legacy))
    let older = Query(root: live, summaries: boundary, now: { date(23) })
    let prior = try older.summary(legacy, offset: 0)["untrusted"] as? [String: Any]
    let rows = try older.answer("summaries", ["text": "Obsolete"])["results"] as? [[String: Any]]
    let fields = rows?.first?["untrusted"] as? [String: Any]
    try check((fields?["suggestion"] as? [String: String])?["name"] == "Obsolete")
    try check((prior?["suggestion"] as? [String: String])?["name"] == "Obsolete")

    // Folding a short note into the timeline must not hide its unique
    // legacy suggestion from the list or its own file.
    let parent = SummaryFile.name(.long, date(22))
    try PrivateFile.create(Data(short.utf8), at: boundary.appendingPathComponent(parent))
    let retained = Query(root: live, summaries: boundary, now: { later })
    let old = try retained.summary(legacy, offset: 0)["untrusted"] as? [String: Any]
    try check((old?["suggestion"] as? [String: String])?["name"] == "Obsolete")
    let list = try retained.answer("summaries", ["suggestions": true])["results"] as? [[String: Any]]
    try check(list?.count == 2 && list?.first?["ref"] as? String == legacy)
    try check(!SummaryFile.timeline(SummaryFile.list(boundary, reading: true), now: later).contains { $0.id == legacy })
    try PrivateFile.replace(boundary.appendingPathComponent(parent), with: Data(plain.utf8))
    let deduped = try retained.answer("summaries", ["suggestions": true, "text": "Obsolete"])["results"] as? [[String: Any]]
    try check(deduped?.count == 1 && deduped?.first?["ref"] as? String == parent)
    try check((try retained.summary(legacy, offset: 0)["untrusted"] as? [String: Any])?["suggestion"] == nil)

    // Disjoint proposals collapse only after eligibility. The newest card
    // keeps exactly its own citations.
    func sample(_ title: String, _ request: String, _ trigger: String = "arrival", _ id: String = "older") -> Card {
        Card(kind: trigger == "request" ? "skill" : "automation", name: title, description: request,
             dates: [], weekdays: [], ids: [id], start: trigger)
    }
    let title = "核对到货差异", task = "用客户甲的入库单核对 12 箱货。"
    let first = sample(title, task)
    let newest = sample("核对每批到货差异", "请帮我" + task, "arrival", "newer")
    let single = SuggestionBoard.distinct([newest, first])
    try check(single.count == 1 && single.first?.ids == ["newer"])
    let different = [first, sample(title, task, "obligation"), sample(title, task, "request"),
                     sample(title, "用客户乙的入库单核对 12 箱货。"), sample(title, "用客户甲的订货单核对 12 箱货。"),
                     sample(title, "用客户甲的入库单核对 13 箱货。"), sample("登记到货差异", task),
                     sample("Review branch QA", "Check tests"), sample("Review branch qa", "Check tests")]
    try check(SuggestionBoard.distinct(different).count == different.count)
    try check(SuggestionBoard.distinct([sample("找出合格商品", task), sample("找出不合格商品", task)]).count == 2)
    try check(SuggestionBoard.distinct([sample("核对每批12箱", task), sample("核对12箱", task)]).count == 2)
    for (left, right) in [("统计每批采购总额", "统计采购总额"), ("核对每笔税额", "核对税额"), ("按月统计支出", "每月统计支出")] {
        try check(SuggestionBoard.distinct([sample(left, task), sample(right, task)]).count == 2)
    }
    try check(SuggestionBoard.distinct([sample("校验 Q3 账目", "Check totals."), sample("校验Q3账目", "Please check totals")]).count == 1)

    // Adding evidence to a pre-explanation skill upgrades the copy once.
    // Further proposals keep that copy unless the chosen language changes.
    var board = SuggestionBoard()
    let items = (1...6).map { WorkItem(id: "step\($0)", time: "2026-01-0\($0) 10:00", action: action, tags: [], sources: []) }
    func apply(_ number: Int, _ language: String?) throws {
        let proposal = Proposal(start: "request", name: "Name \(number)", description: "Request \(number)",
                                citations: number == 3 ? items.prefix(3).map(\.id) : items[(number-2)..<number].map(\.id),
                                explanation: language.map { _ in "Explanation \(number)" }, language: language)
        try check(board.apply(proposal, current: [items[number-1]], history: Array(items.prefix(number-1))))
    }
    try apply(3, nil)
    try check(board.visibleCards.first?.explanation == nil)
    try apply(4, "English")
    try apply(5, "English")
    try check(board.visibleCards.first?.name == "Name 4" && board.visibleCards.first?.description == "Request 4")
    try check(board.visibleCards.first?.explanation == "Explanation 4" && board.visibleCards.first?.language == "English")
    try apply(6, "Chinese")
    try check(board.visibleCards.first?.name == "Name 6" && board.visibleCards.first?.description == "Request 6")
    try check(board.visibleCards.first?.explanation == "Explanation 6" && board.visibleCards.first?.language == "Chinese")
    try check(board.visibleCards.first?.ids == items.map(\.id))

    // Manual rewrites requested during the previous review must survive
    // that review, including when the requested window is the same one.
    for day in [25, 24] {
        app = open()
        var requested = false
        let base = server.asked.count
        try answer(plain, from: server)
        try answer(plain, from: server)
        try answer(#"{"tasks":[]}"#, from: server)
        app.ready = { [weak app] in
            guard let app, server.asked.count == base + 1, !requested else { return }
            requested = true
            _ = app.carryOut(app.plan(.long, date(day)), .long, date(day))
        }
        _ = app.carryOut(app.plan(.long, date(25)), .long, date(25))
        while let task = app.task { await task.value }
        let calls = Array(server.asked.dropFirst(base))
        try check(requested && app.rewriting?.state == .done && calls.count == 3)
        try check(request(calls[1], 1).contains(SummaryInput.stamp(date(day))) && request(calls[2], 0) == prompts.extract)
    }
    // A backlog is written newest first. Only then are the reviews run,
    // oldest first, so the later decision can use the earlier extraction.
    app = open()
    _ = try seed(26)
    _ = try seed(27)
    let base = server.asked.count
    for text in [plain, plain, extraction(26), #"{"suggestion":null}"#, extraction(27), decision(27, 26, kind: "arrival")] {
        try answer(text, from: server)
    }
    await app.work()
    let calls = Array(server.asked.dropFirst(base))
    try check(calls.count == 6 && request(calls[0], 1).contains(SummaryInput.stamp(date(27))) && request(calls[1], 1).contains(SummaryInput.stamp(date(26))))
    try check(request(calls[2], 1).contains(id(26)) && request(calls[4], 1).contains(id(27)))
    try check(cards(app).first?.type == "automation")
    // A recovered primary closes the spare's right to review a backlog.
    // Conversely, a primary which just went down must not be tried again.
    for recovered in [true, false] {
        let first = recovered ? 28 : 30
        app = open()
        _ = try seed(first)
        _ = try seed(first + 1)
        let primaryCount = server.asked.count, spareCount = backup.asked.count
        if recovered { server.reply(401, "{}") }
        try answer(plain, from: server)
        if !recovered { server.reply(401, "{}") }
        try answer(plain, from: backup)
        try answer(#"{"tasks":[]}"#, from: recovered ? server : backup)
        try check(await app.step(now))
        if recovered { now.addTimeInterval(120) }
        await app.work()
        try check(server.asked.count == primaryCount + (recovered ? 3 : 2))
        try check(backup.asked.count == spareCount + (recovered ? 1 : 2))
    }
    try check(!SummaryWriter.assistant(.cursor).supportsWorkflows && primary.workflowNotice.contains("14"))
    print("PASS workflow discovery through the selected writer, evidence, restart, merge, queries, retention and revocation")
}
