import AppKit
import RecorderCapture
import RecorderStore

/// The rest of `--check-session bounds`: deleting records and summaries.
@MainActor
let erasures: [(String, @MainActor (URL) async throws -> [String])] = [
    ("deleting half an hour takes that and nothing else", exact),
    ("a screen after the deleted time can still be rebuilt", rebuilt),
    ("the files beside the segments are cut at the same time", beside),
    ("a row goes by its own time, wherever it is stored", wherever),
    ("a damaged line takes no other, and no state, along", torn),
    ("what lies outside keeps its files, and foreign files stay", outside),
    ("what cannot be deleted is named, and a retry finishes", stuck),
    ("what stays is not counted as deleted, and every place is named", counted),
    ("everything goes when everything is asked for", whole),
    ("the running session goes on unless it holds some of that time", running),
    ("summaries stay, and what is left of a time gets one", kept),
    ("a summary is deleted or written again on its own", single),
    ("what cannot be read is not taken for gone", unread),
    ("a deletion ends a request that reads the same records", underWay),
    ("records older than the chosen days go, summaries stay", dated),
    ("an Agent has to ask before anything is deleted", asked),
    ("only what was there when it was asked about is deleted", settled),
    ("a word is about one preview and no other", twice),
    ("an Agent has to ask before more is recorded or a pause ends", widened)
]

/// Helper
private func time(_ text: String) -> Date { ISO8601DateFormatter().date(from: "2026-01-01T\(text)Z")! }
/// Helper
private func body(_ seen: String, until seconds: Double = 0, _ more: [String: JSONValue] = [:]) -> [String: JSONValue] {
    let date = time(seen), tick = Int64(date.timeIntervalSince1970 - 1_767_000_000) * 1_000_000
    var observed: [String: JSONValue] = ["at": .string(Moment.stamp(date)), "tick": .int(tick), "route": .string("keyboard")]
    if seconds > 0 { observed["until"] = .int(tick + Int64(seconds * 1_000_000)) }
    return ["app": .object(["bundleIdentifier": .string("com.example.A"), "processIdentifier": .int(7)]),
            "window": .object(["windowID": .int(3)]), "observed": .object(observed)].merging(more) { _, new in new }
}

/// One session as the recorder leaves it.
/// Helper
private func session(_ root: URL, _ rows: [(stored: String, kind: String, body: [String: JSONValue])], end: String) throws -> URL {
    let run = root.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try Live.Run.made(in: run)
    let store = try SegmentStore(root: run.appendingPathComponent("segments"))
    for row in rows { try store.append(kind: row.kind, at: time(row.stored), body: row.body) }
    try store.close(at: time(end))
    return run
}

/// Helper
private func lines(_ run: URL) throws -> [String: String] {
    var found = [String: String]()
    let segments = run.appendingPathComponent("segments")
    for name in (try? FileManager.default.contentsOfDirectory(atPath: segments.path)) ?? [] {
        for line in try String(contentsOf: segments.appendingPathComponent(name + "/events.jsonl"), encoding: .utf8).split(separator: "\n") {
            let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            found[row?["mark"] as? String ?? "\(row?["id"] ?? "")"] = String(line)
        }
    }
    return found
}

/// Spec: storage.md 承诺和目标, 删除
@MainActor
private func exact(_ root: URL) throws -> [String] {
    func click(_ stored: String, _ seen: String? = nil, until: Double = 0) -> (String, String, [String: JSONValue]) {
        (stored, "mouse.click", body(seen ?? stored, until: until, ["mark": .string(seen ?? stored)]))
    }
    let old: (String, String, [String: JSONValue]) = ("10:15:30", "mouse.click", ["mark": .string("no observation")])
    let run = try session(root, [
        click("09:40:00"), click("09:59:59"),
        click("10:00:00", "09:59:58"), // Written late.
        click("10:00:01", "09:59:55", until: 10), // Typing across the edge.
        click("10:00:02"), old, click("10:29:59"),
        click("10:30:00"), click("10:30:01", "10:29:50", until: 15), click("10:31:00"), click("10:50:00")
    ], end: "10:55:00")
    let before = try lines(run), span = time("10:00:00") ..< time("10:30:00")
    var problems = [String]()
    let planned = Erase.run(root, span, apply: false)
    if try lines(run) != before { problems.append("a preview changes the records") }
    let result = Erase.run(root, span, apply: true), after = try lines(run)
    if result != planned { problems.append("the preview says something else") }
    if result != Erase.Result(rows: 5, crossed: 2) { problems.append("\(result)") }
    let stay = ["09:40:00", "09:59:59", "09:59:58", "10:30:00", "10:31:00", "10:50:00"]
    if after != before.filter({ stay.contains($0.key) }) { problems.append("left: \(after.keys.sorted())") }
    let check = try SegmentVerifier.verify(root: run.appendingPathComponent("segments"))
    if !check.ok { problems.append("the store is damaged: \(check.problems)") }
    if Erase.run(root, span, apply: true) != Erase.Result() { problems.append("a second time finds more") }
    return problems
}

/// Spec: storage.md 承诺和目标
/// Spec: architecture.md 承诺
@MainActor
private func rebuilt(_ root: URL) throws -> [String] {
    func tree(_ text: [String], marks: [Int64]) -> [String: JSONValue] {
        ["ax": .object(["mode": .string("fullTree"), "text": .string(CompactTree.text(text))]), "localAXNodes": .object(["disabled": .array(marks.map(JSONValue.int))])]
    }
    /// Rows put in front of the one at `at` of the screen before.
    func edit(_ at: Int64, _ rows: [String]) -> [String: JSONValue] {
        let one: JSONValue = .object(["at": .int(at), "remove": .int(0), "rows": .array(rows.map(JSONValue.string))])
        return ["ax": .object(["mode": .string("rowEdits"), "edits": .array([one])]), "localAXNodesUnchanged": .bool(true)]
    }
    func other(_ row: [String: JSONValue]) -> [String: JSONValue] { row.merging(["window": .object(["windowID": .int(4)])]) { _, new in new } }
    func older(_ seen: String, _ mode: String, _ text: String) -> [String: JSONValue] {
        body(seen, ["window": .object(["windowID": .int(5)]), "ax": .object(["mode": .string(mode), "text": .string(text)])])
    }
    let kind = "local.interface_snapshot", first = tree(["window", "\tone", "\t\tdeep\n3 like a row"], marks: [1])
    // One row comes in and the one of the deleted screen goes.
    let added: JSONValue = .object(["at": .int(1), "remove": .int(0), "rows": .array([.string("\tnew\n7 lines")])])
    let dropped: JSONValue = .object(["at": .int(3), "remove": .int(1), "rows": .array([])])
    var third = edit(0, [])
    third["ax"] = .object(["mode": .string("rowEdits"), "edits": .array([added, dropped])])
    let run = try session(root, [
        ("10:01:00", kind, body("10:01:00", first)),
        ("10:01:01", kind, other(body("10:01:01", tree(["w", "\tx"], marks: [0])))),
        ("10:02:00", kind, body("10:02:00", edit(3, ["\ttwo"]))),
        ("10:03:00", kind, body("10:03:00", third)),
        ("10:03:01", kind, other(body("10:03:01", edit(2, ["\ty"])))),
        ("10:04:00", kind, body("10:04:00", edit(4, ["\tlast"]))),
        // Stored as the numbered differences of the other layout.
        ("10:01:02", kind, older("10:01:02", "fullTree", "0 w\n\t1 a")), ("10:02:01", kind, older("10:02:01", "diffFromPrevious", "+\t\t2 gone")),
        ("10:03:02", kind, older("10:03:02", "diffFromPrevious", "Removed element IDs: 2\n~\t1 b\n+\t2 c"))
    ], end: "10:05:00")
    func screens() throws -> [Int: (text: String?, raw: String)] {
        var replay = LiveReplay(), found = [Int: (String?, String)]()
        for line in try String(contentsOf: run.appendingPathComponent("segments/2026-01-01T10-00-00Z/events.jsonl"), encoding: .utf8).split(separator: "\n") {
            guard let row = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            found[row["id"] as? Int ?? 0] = (replay.feed(row, kind: kind)?.text, String(line))
        }
        return found
    }
    let before = try screens()
    var problems = before.values.contains { $0.text == nil } ? ["the synthetic screens cannot be rebuilt"] : []
    // From the first screens on, up to between the second and the third.
    let result = Erase.run(root, time("10:01:30") ..< time("10:02:30"), apply: true), after = try screens()
    if result != Erase.Result(rows: 2) { problems.append("\(result)") }
    if Set(after.keys) != [1, 2, 4, 5, 6, 7, 9] { problems.append("left: \(after.keys.sorted())") }
    for (id, screen) in after where screen.text != before[id]?.text { problems.append("screen \(id) changed") }
    // Only those that lost their base are stored anew.
    let changed = after.filter { $0.value.raw != before[$0.key]?.raw }.keys.sorted()
    if changed != [4, 9] { problems.append("rows \(changed) were written anew") }
    let row = try JSONSerialization.jsonObject(with: Data(after[4]!.raw.utf8)) as? [String: Any]
    if ((row?["localAXNodes"] as? [String: Any])?["disabled"] as? [Int]) != [1] || row?["localAXNodesUnchanged"] != nil || (row?["was"] as? String)?.count != 129 {
        problems.append("what the difference said about the rows is lost")
    }
    if after.values.contains(where: { $0.raw.contains("two") || $0.raw.contains("gone") }) { problems.append("deleted text comes back with the whole screen") }
    return problems
}

/// Helper
private func clip(_ at: String) -> String { #"{"kind":"clipboard.text","text":"\#(at)","timestamp":"2026-01-01T\#(at)Z"}"# + "\n" }
/// Helper
private func beat(_ at: String) -> String { #"{"pid":99,"state":"running","reasons":[],"updatedAt":"2026-01-01T\#(at)Z","system":{"locked":"yes"}}"# + "\n" }

/// A file beside the segments, last written at that time.
/// Helper
private func put(_ run: URL, _ name: String, _ text: String, at last: String = "10:55:00") throws {
    try? FileManager.default.removeItem(at: run.appendingPathComponent(name))
    try PrivateFile.create(Data(text.utf8), at: run.appendingPathComponent(name))
    try FileManager.default.setAttributes([.modificationDate: time(last)], ofItemAtPath: run.appendingPathComponent(name).path)
}
/// Helper
private func text(_ run: URL, _ name: String) -> String? { now(run, name) }
/// Helper
private func now(_ run: URL, _ name: String) -> String? { try? String(contentsOf: run.appendingPathComponent(name), encoding: .utf8) }

/// Spec: storage.md 承诺和目标, 删除
@MainActor
private func wherever(_ root: URL) throws -> [String] {
    var problems = [String]()
    func fresh() throws -> (root: URL, run: URL) {
        let place = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return (place, try session(place, [
            ("09:10:01", "mouse.click", body("10:05:00", until: 2, ["mark": .string("clock set back")])),
            ("10:10:01", "mouse.drag", body("09:59:30", until: 631, ["mark": .string("long drag")])),
            ("10:50:00", "mouse.click", body("10:50:00", ["mark": .string("other")]))
        ], end: "10:51:00"))
    }
    for (from, to, rows, crossed, left) in [("09:59:31", "09:59:40", 1, 1, ["clock set back", "other"]), ("10:00:00", "10:30:00", 2, 1, ["other"]),
                                            ("09:00:00", "09:30:00", 0, 0, ["clock set back", "long drag", "other"])] {
        let (place, run) = try fresh(), result = Erase.run(place, time(from) ..< time(to), apply: true)
        if result != Erase.Result(rows: rows, crossed: crossed) { problems.append("\(from)-\(to): \(result)") }
        if try lines(run).keys.sorted() != left { problems.append("\(from)-\(to) leaves \(try lines(run).keys.sorted())") }
    }
    // As written with other spaces, and with seconds only.
    let (place, run) = try fresh()
    try put(run, "clipboard.jsonl", #"{ "text" : "\"observed\":{\"at\":\"2026-01-01T08:00:00Z\"}", "timestamp" : "2026-01-01T10:20:00Z" }"# + "\n" + #"{"text":"x","timestamp":"2026-01-01T10:20:01Z"}"# + "\n" + clip("10:40:00"))
    if Erase.run(place, time("10:15:00") ..< time("10:30:00"), apply: true).rows != 2 || now(run, "clipboard.jsonl") != clip("10:40:00") { problems.append("another spelling is read differently") }
    // The last reading belongs to a row, as in a query.
    let edge = root.appendingPathComponent("Edge")
    try FileManager.default.createDirectory(at: edge, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    _ = try session(edge, [("10:05:00", "mouse.click", body("10:05:00", until: 2))], end: "10:06:00")
    for (from, to, rows) in [("10:05:02", "10:05:03", 1), ("10:05:03", "10:05:04", 0), ("10:04:00", "10:05:02", 1), ("10:04:00", "10:05:00", 0)] {
        if Erase.run(edge, time(from) ..< time(to), apply: false) != Erase.Result(rows: rows, crossed: rows) { problems.append("the last reading at \(from)-\(to)") }
    }
    return problems
}

/// Spec: storage.md 承诺和目标
@MainActor
private func outside(_ root: URL) throws -> [String] {
    var problems = [String]()
    let files = FileManager.default, span = time("10:00:00") ..< time("10:30:00")
    let run = try session(root, [("10:04:00", "mouse.click", body("10:04:00"))], end: "10:05:00")
    try put(run, "health.jsonl", beat("10:04:00") + beat("10:40:00"))
    try put(run, "health.json", beat("10:40:00"))
    if !Erase.run(root, span, apply: true).left.isEmpty || now(run, "health.jsonl") != beat("10:40:00") || now(run, "health.json") != beat("10:40:00") { problems.append("a state from another time went") }
    let other = try session(root, [("10:04:00", "mouse.click", body("10:04:00"))], end: "10:05:00"), segment = other.appendingPathComponent("segments/2026-01-01T10-00-00Z")
    try Data("mine".utf8).write(to: segment.appendingPathComponent("manual.txt"))
    let result = Erase.run(root, span, apply: true)
    if result != Erase.Result(rows: 1, left: [.init(place: other.lastPathComponent + "/segments/2026-01-01T10-00-00Z/manual.txt", reason: .foreign)]) { problems.append("\(result)") }
    if (try? files.contentsOfDirectory(atPath: segment.path)) != ["manual.txt"] { problems.append("a foreign file went, or a row stayed") }
    // Only a state that a reader can use takes the place of one that goes.
    let third = try session(root, [("09:50:00", "mouse.click", body("09:50:00"))], end: "09:51:00")
    try put(third, "health.jsonl", beat("09:55:00") + #"{"updatedAt":"2026-01-01T09:56:00Z"}"# + "\n" + beat("10:04:00"))
    try put(third, "health.json", beat("10:04:00"))
    _ = Erase.run(root, span, apply: true)
    if now(third, "health.json") != beat("09:55:00") { problems.append("the state is \(now(third, "health.json") ?? "gone")") }
    try put(third, "health.jsonl", #"{"updatedAt":"2026-01-01T09:56:00Z"}"# + "\n")
    try put(third, "health.json", beat("10:04:00"))
    _ = Erase.run(root, span, apply: true)
    if now(third, "health.json") != nil { problems.append("a state that nobody can use is put in place") }
    return problems
}

/// Spec: storage.md 承诺和目标, 删除
@MainActor
private func beside(_ root: URL) throws -> [String] {
    var problems = [String]()
    let run = try session(root, [("09:50:00", "mouse.click", body("09:50:00")), ("10:10:00", "mouse.click", body("10:10:00"))], end: "10:11:00")
    for name in ["clipboard.jsonl", "system.jsonl"] { try put(run, name, clip("09:59:59") + clip("10:00:00") + clip("10:29:59") + clip("10:30:00")) }
    try put(run, "health.jsonl", beat("09:59:00") + beat("10:15:00"))
    try put(run, "health.json", beat("10:15:00"))
    // Copies that an interrupted write has left.
    let copy = "." + UUID().uuidString
    try put(run, copy, clip("09:00:00") + clip("10:20:00"))
    for (name, id) in [("2026-01-01T10-10-00Z", 7), ("2026-01-01T09-50-00Z", 8)] {
        let hidden = run.appendingPathComponent("segments/.mac-history-update.\(name).\(id).\(UUID().uuidString)")
        try FileManager.default.copyItem(at: run.appendingPathComponent("segments/" + name), to: hidden)
    }
    let result = Erase.run(root, time("10:00:00") ..< time("10:30:00"), apply: true)
    if result != Erase.Result(rows: 5) { problems.append("\(result)") }
    for name in ["clipboard.jsonl", "system.jsonl"] where now(run, name) != clip("09:59:59") + clip("10:30:00") { problems.append("\(name) is cut elsewhere") }
    if now(run, "health.jsonl") != beat("09:59:00") || now(run, "health.json") != beat("09:59:00") { problems.append("the state still tells of the deleted time") }
    if now(run, copy) != clip("09:00:00") { problems.append("an unfinished copy keeps deleted rows, or loses others") }
    let names = try FileManager.default.contentsOfDirectory(atPath: run.appendingPathComponent("segments").path)
    if names.count != 2 || names.contains(where: { $0.contains("10-10-00Z") }) { problems.append("hidden copies: \(names)") }
    return problems
}

/// Spec: storage.md 承诺和目标
@MainActor
private func torn(_ root: URL) throws -> [String] {
    var problems = [String]()
    let run = try session(root, [("09:50:00", "mouse.click", body("09:50:00"))], end: "09:51:00"), id = run.lastPathComponent
    let span = time("10:00:00") ..< time("10:30:00"), tail = #"{"update"#
    // The last line is torn. The state itself is whole and from another time.
    try put(run, "health.jsonl", beat("09:59:00") + beat("10:15:00") + tail, at: "10:40:00")
    try put(run, "health.json", beat("10:40:00"))
    var result = Erase.run(root, span, apply: true)
    if now(run, "health.json") != beat("10:40:00") { problems.append("a torn line replaces a whole state") }
    if now(run, "health.jsonl") != beat("09:59:00") + tail { problems.append("the wrong lines went") }
    if result.left != [.init(place: id + "/health.jsonl", reason: .unknownTime)] { problems.append("the torn line is not named: \(result.left)") }
    // The state goes too, and the torn line does not take its place.
    try put(run, "health.jsonl", beat("09:59:00") + tail, at: "10:15:00")
    try put(run, "health.json", beat("10:15:00"))
    _ = Erase.run(root, span, apply: true)
    if now(run, "health.json") != beat("09:59:00") { problems.append("the state is \(now(run, "health.json") ?? "gone")") }

    // Between two lines that go, after one that stays, and long before.
    let odd = "{odd\n"
    try put(run, "health.jsonl", beat("09:59:00"))
    try put(run, "clipboard.jsonl", "{first\n" + clip("09:00:00") + odd + clip("09:59:00") + clip("10:05:00") + "{within\n" + clip("10:06:00") + "{edge\n" + clip("10:31:00") + odd + clip("10:32:00"))
    result = Erase.run(root, span, apply: true)
    if now(run, "clipboard.jsonl") != "{first\n" + clip("09:00:00") + odd + clip("09:59:00") + "{edge\n" + clip("10:31:00") + odd + clip("10:32:00") { problems.append("lines without a time: \(now(run, "clipboard.jsonl") ?? "")") }
    if result.left != [.init(place: id + "/clipboard.jsonl", reason: .unknownTime)] { problems.append("named: \(result.left)") }
    // The row after it is the first one that stays.
    try put(run, "clipboard.jsonl", clip("10:09:00") + odd + clip("10:30:00"))
    result = Erase.run(root, span, apply: true)
    if now(run, "clipboard.jsonl") != odd + clip("10:30:00") || result.rows != 1 || result.left.count != 1 { problems.append("a line before the edge is guessed") }
    // The clock was set back in between.
    try put(run, "clipboard.jsonl", clip("10:05:00") + odd + clip("09:40:00"))
    result = Erase.run(root, span, apply: true)
    if now(run, "clipboard.jsonl") != odd + clip("09:40:00") || result.left.count != 1 { problems.append("a line at a clock change is guessed") }
    // Old damage elsewhere is no news.
    try put(run, "clipboard.jsonl", clip("08:00:00") + odd, at: "08:00:01")
    if !Erase.run(root, span, apply: true).left.isEmpty { problems.append("damage from another time is reported") }
    return problems
}

/// Spec: storage.md 承诺和目标
@MainActor
private func stuck(_ root: URL) async throws -> [String] {
    var problems = [String]()
    let files = FileManager.default, span = time("10:00:00") ..< time("10:30:00")
    let live = Live(parent: root), rows = [("10:05:00", "mouse.click", body("10:05:00")), ("10:15:00", "mouse.click", body("10:15:00"))]
    try files.createDirectory(at: live.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let first = try session(live.root, rows, end: "10:16:00"), second = try session(live.root, rows, end: "10:16:00")
    try put(first, "clipboard.jsonl", clip("10:05:00"))
    let held = first.appendingPathComponent("segments/2026-01-01T10-00-00Z/events.jsonl")
    chflags(held.path, UInt32(UF_IMMUTABLE))
    defer { chflags(held.path, 0) }
    try files.createDirectory(at: first.appendingPathComponent("segments/foreign"), withIntermediateDirectories: false)
    let result = live.erase(span)
    let places = Set(result?.left.map { $0.place.replacingOccurrences(of: first.lastPathComponent, with: "first") } ?? [])
    if places != ["first/segments/2026-01-01T10-00-00Z", "first/segments/foreign"] { problems.append("named: \(places)") }
    if !live.updateMessage.hasPrefix("没有删干净") || !live.updateMessage.contains("2026-01-01T10-00-00Z") { problems.append("the user is told: \(live.updateMessage)") }
    if result?.rows != 4 { problems.append("\(result?.rows ?? 0) rows are said to be gone") }
    if files.fileExists(atPath: second.path) || now(first, "clipboard.jsonl") != nil || files.fileExists(atPath: first.appendingPathComponent("segments/2026-01-01T10-10-00Z").path) {
        problems.append("one thing that stays keeps others")
    }
    if !files.fileExists(atPath: held.path) { problems.append("the check does not hold the file") }
    chflags(held.path, 0)
    try files.removeItem(at: first.appendingPathComponent("segments/foreign"))
    let again = live.erase(span)
    if again?.left.isEmpty != true || files.fileExists(atPath: first.path) || !live.updateMessage.hasPrefix("已删除") { problems.append("a retry does not finish: \(live.updateMessage)") }
    // Something in the way of reading is no empty folder.
    let closed = try session(live.root, rows, end: "10:16:00")
    chmod(closed.appendingPathComponent("segments").path, 0)
    defer { chmod(closed.appendingPathComponent("segments").path, 0o700) }
    if live.erase(span)?.left.map(\.reason) != [.unreadable] { problems.append("a folder that cannot be read passes for empty") }
    return problems
}

/// Spec: storage.md 承诺和目标
@MainActor
private func counted(_ root: URL) throws -> [String] {
    var problems = [String]()
    let live = Live(parent: root), span = time("10:00:00") ..< time("10:30:00")
    try FileManager.default.createDirectory(at: live.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let run = try session(live.root, [("10:05:00", "mouse.click", body("09:59:59", until: 5)), ("10:06:00", "mouse.click", body("10:40:00"))], end: "10:07:00")
    let metadata = run.appendingPathComponent("segments/2026-01-01T10-00-00Z/metadata.json")
    // Without the number of its rows.
    var fields = try JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as? [String: Any] ?? [:]
    fields["eventCount"] = nil
    try PrivateFile.replace(metadata, with: JSONSerialization.data(withJSONObject: fields))
    if live.preview(Erase.everything).rows != 2 || live.preview(time("09:00:00") ..< time("11:00:00")).rows != 2 { problems.append("rows that nobody has counted are not counted") }
    chmod(metadata.path, 0)
    let result = live.erase(span)
    chmod(metadata.path, 0o600)
    if result?.rows != 0 || result?.crossed != 0 || result?.left.map(\.reason) != [.notRemoved] || live.updateMessage.contains("已删除") || live.updateMessage.contains("整条") { problems.append("\(live.updateMessage)") }
    if try lines(run).count != 2 { problems.append("the check does not hold the rows") }
    try FileManager.default.removeItem(at: run)
    // Many of them.
    let many = try session(live.root, (0..<55).map { (stamp(time("10:00:00").addingTimeInterval(Double($0) * 600)), "mouse.click", body("10:05:00")) }, end: "19:30:00")
    let segments = many.appendingPathComponent("segments"), names = try FileManager.default.contentsOfDirectory(atPath: segments.path)
    for name in names { chflags(segments.appendingPathComponent(name + "/events.jsonl").path, UInt32(UF_IMMUTABLE)) }
    defer { for name in names { chflags(segments.appendingPathComponent(name + "/events.jsonl").path, 0) } }
    live.selectDaily()
    let span30 = ["from": "2026-01-01T10:00:00Z", "to": "2026-01-01T10:30:00Z"] as [String: Any]
    _ = live.answer("delete_records", try JSONSerialization.data(withJSONObject: span30)).whole
    let reply = live.answer("delete_records", try JSONSerialization.data(withJSONObject: span30.merging(["confirmed": true]) { own, _ in own }))
    guard case .ok(let data) = reply, let answer = try JSONSerialization.jsonObject(with: data) as? [String: Any], let left = answer["notDeleted"] as? [[String: Any]] else { return problems + ["\(reply)"] }
    if left.count != 55 || answer["deletedRows"] as? Int != 0 || answer["complete"] as? Bool != false { problems.append("\(left.count) of 55 places are named") }
    if !live.updateMessage.contains("一共 55 处") || (live.report["lastDeletionLeft"] as? [[String: Any]])?.count != 55 { problems.append("the user is not told where the rest is") }
    return problems
}
/// Helper
private func stamp(_ time: Date) -> String { String(ISO8601DateFormatter().string(from: time).dropFirst(11).prefix(8)) }

/// Spec: product.md 承诺和目标
/// Spec: concepts.md 记录
/// Spec: capture.md 开关
@MainActor
private func running(_ root: URL) throws -> [String] {
    let live = Live(parent: root)
    try FileManager.default.createDirectory(at: live.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let old = try session(live.root, [("10:05:00", "mouse.click", body("10:05:00"))], end: "10:16:00")
    live.selectDaily()
    (live.computer, live.clipboardEnabled) = (false, false)
    live.start()
    var problems = [String](), before = live.current
    // An older time is none of its business. So is a day that has expired.
    if live.erase(time("10:00:00") ..< time("10:30:00"))?.rows != 1 || live.current != before || live.phase != .recording { problems.append("an older time ends the running session") }
    if FileManager.default.fileExists(atPath: old.path) { problems.append("the old session is still there") }
    try live.keep(days: 1)
    live.expire()
    if live.current != before { problems.append("an expired day ends the running session") }
    // It holds rows of the last minutes.
    if (live.erase(Live.recent(600))?.rows ?? 0) == 0 || live.current == before || live.phase != .recording { problems.append("the last minutes stay") }
    // The display is dark, and wakes up later.
    live.workspace(NSWorkspace.screensDidSleepNotification)
    before = live.current
    _ = live.erase(Live.recent(600))
    if live.phase != .paused || live.pausedByUser || live.current == before { problems.append("a dark display is \(live.phase) afterwards") }
    live.workspace(NSWorkspace.screensDidWakeNotification)
    if live.phase != .recording { problems.append("it does not go on once the display wakes") }
    live.finish()
    // Whatever way a session starts, old records go on expiring.
    let next = Live(parent: root)
    next.selectDaily()
    next.start()
    if next.keepDays != 1 || next.expiry?.isValid != true { problems.append("nothing watches for expired records") }
    next.finish()
    let now = time("10:00:00")
    if Live.recent(600, now: now) != time("09:50:00") ..< now { problems.append("the last ten minutes are \(Live.recent(600, now: now))") }
    return problems
}

/// Spec: storage.md 删除
@MainActor
private func whole(_ root: URL) async throws -> [String] {
    let live = Live(parent: root), files = FileManager.default
    try files.createDirectory(at: live.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    for _ in 0..<2 { try put(try session(live.root, [("10:05:00", "mouse.click", body("10:05:00"))], end: "10:16:00"), "clipboard.jsonl", clip("10:06:00")) }
    live.selectDaily()
    (live.computer, live.clipboardEnabled) = (false, false)
    live.start()
    let before = live.current
    let result = live.erase(Erase.everything)
    var problems = (result?.rows ?? 0) > 4 && result?.left.isEmpty == true ? [] : ["\(String(describing: result))"]
    let names = try files.contentsOfDirectory(atPath: live.root.path).filter { UUID(uuidString: $0) != nil }
    if live.phase != .recording || live.current == before || names != [live.current?.uuidString ?? ""] { problems.append("it does not go on with a new session alone") }
    if try !files.contentsOfDirectory(atPath: live.root.path).contains(DailyPreferences.filename) { problems.append("the settings went as well") }
    live.pause()
    _ = live.erase(Erase.everything)
    if live.phase != .paused || !live.pausedByUser { problems.append("a deletion ends the pause") }
    live.finish()
    return problems
}

/// Helper
@MainActor
private func write(_ summaries: Summaries, _ level: SummaryLevel, _ start: String) throws -> URL {
    try FileManager.default.createDirectory(at: summaries.resources, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let file = summaries.resources.appendingPathComponent(SummaryFile.name(level, time(start)))
    try PrivateFile.create(Data(note.utf8), at: file)
    return file
}

private extension Summaries {
    enum Rewrite: Equatable { case started, wouldReplace, wouldDelete, deleted(Deleted), refused(String) }
    /// Helper
    func rewrite(_ level: SummaryLevel, _ start: Date, confirmed: Bool = false) -> Rewrite {
        let plan = plan(level, start)
        switch plan {
        case .refused(let why): return .refused(why)
        case .delete: if !confirmed { return .wouldDelete }
        case .write(_, let old): if !old.isEmpty, !confirmed { return .wouldReplace }
        }
        return carryOut(plan, level, start).map(Rewrite.deleted) ?? .started
    }
}

/// Spec: storage.md 删除
/// Spec: processing.md 什么时候写
@MainActor
private func kept(_ root: URL) async throws -> [String] {
    let script = Script(), summaries = pipeline(root, script), live = root.appendingPathComponent("Live")
    summaries.clock = { time("00:00:30") }
    _ = await summaries.step(time("00:00:30"))
    let rows = ["00:01", "00:16", "00:31", "00:33", "00:46"].map { ("\($0):00", "mouse.click", body("\($0):00", ["mark": .string("mark \($0)")])) }
    var handed = ""
    script.during = { handed += (script.inputs.last ?? "").split(separator: "\n").filter { $0.hasPrefix("| - /") }.map { (try? String(contentsOfFile: String($0.dropFirst(4)), encoding: .utf8)) ?? "nothing" }.joined() }
    _ = try session(live, rows, end: "00:49:00")
    let short = try write(summaries, .short, "00:00:00"), before = try Data(contentsOf: short)
    var now = time("00:47:00")
    summaries.clock = { now }
    // The first window has its summary. The second one goes, and of the third one a part.
    summaries.dropping(time("00:00:00") ..< time("00:32:00"))
    var problems = Erase.run(live, time("00:00:00") ..< time("00:32:00"), apply: true).left.isEmpty ? [] : ["it is not deleted"]
    if try Data(contentsOf: short) != before { problems.append("the summary changed with its records") }
    now = time("01:01:00")
    // Also after a restart.
    for one in [summaries, pipeline(root, script)] {
        one.clock = { now }
        while await one.step(now) {}
    }
    if script.inputs.count != 2 || !["00:33", "00:46"].allSatisfy({ handed.contains("mark \($0)") }) || ["00:01", "00:16", "00:31"].contains(where: { handed.contains("mark \($0)") }) { problems.append("\(script.inputs.count) requests with \(handed)") }
    now = time("06:12:00")
    while await summaries.step(now) {}
    if script.inputs.last?.contains("Child 3 summaries:") != true || script.inputs.count != 3 { problems.append("the long summary is not written from the short ones there are") }
    return problems
}

/// Spec: storage.md 删除
/// Spec: privacy.md 产品选择
@MainActor
private func single(_ root: URL) async throws -> [String] {
    let script = Script(), summaries = pipeline(root, script), live = root.appendingPathComponent("Live"), files = FileManager.default
    var now = time("00:00:30"), problems = [String]()
    summaries.clock = { now }
    _ = await summaries.step(now)
    _ = try session(live, [("00:01:00", "mouse.click", body("00:01:00")), ("00:16:00", "mouse.click", body("00:16:00"))], end: "00:17:00")
    now = time("06:12:00")
    while await summaries.step(now) {}
    func list(_ level: SummaryLevel) -> [SummaryFile] { SummaryFile.list(summaries.resources).filter { $0.level == level } }
    guard list(.short).count == 2, list(.long).count == 1 else { return ["two short ones and a long one should be there"] }
    let long = try Data(contentsOf: list(.long)[0].url), names = list(.short).map(\.id), sent = script.inputs.count

    // Written again: the same file, and the long one as it was.
    func again(_ level: SummaryLevel, _ start: String) async -> Summaries.Rewrite {
        let answer = summaries.rewrite(level, time(start), confirmed: true)
        if summaries.rewriting?.state == .running, summaries.rewrite(level, time(start)) != .refused("Another summary is being written. Try again in a few minutes.") { problems.append("two are written at once") }
        for _ in 0..<500 where summaries.rewriting?.state == .running { try? await Task.sleep(nanoseconds: 10_000_000) }
        try? await Task.sleep(nanoseconds: 20_000_000)
        return answer
    }
    let first = list(.short)[0].url
    try PrivateFile.replace(first, with: Data(note.replacingOccurrences(of: "Sample", with: "Before").utf8))
    if summaries.rewrite(.short, time("00:00:00")) != .wouldReplace { problems.append("it is replaced without a question") }
    if await again(.short, "00:00:00") != .started || summaries.rewriting?.state != .done { problems.append("it is not written: \(String(describing: summaries.rewriting))") }
    if script.inputs.count != sent + 1 || !script.inputs.last!.contains("00-00-00Z/events.jsonl") { problems.append("it is not written once") }
    if try list(.short).map(\.id) != names || String(contentsOf: first, encoding: .utf8).contains("Before") { problems.append("the short ones are now \(list(.short).map(\.id))") }
    // One that fails leaves the old one, and no secret in the log.
    script.failure = Writing.Failure.failed("bad request: password=hunter22")
    let second = try Data(contentsOf: list(.short)[1].url)
    _ = await again(.short, "00:15:00")
    script.failure = nil
    if try list(.short).map(\.id) != names || Data(contentsOf: list(.short)[1].url) != second || summaries.rewriting?.state != .failed { problems.append("a failure costs the old summary") }
    let log = try String(contentsOf: summaries.memory.appendingPathComponent("log.jsonl"), encoding: .utf8)
    if log.contains("hunter22") || !log.contains("password=[REDACTED_SECRET]") { problems.append("the log holds a credential") }
    // Two of one window, of which one cannot be deleted: the new text is in place, and that is said.
    let twin = try write(summaries, .short, "00:15:00"), pair = list(.short).filter { $0.start == time("00:15:00") }.sorted { $0.id < $1.id }
    chflags(pair[0].url.path, UInt32(UF_IMMUTABLE))
    try PrivateFile.replace(pair[1].url, with: Data(note.replacingOccurrences(of: "Sample", with: "Before").utf8))
    _ = await again(.short, "00:15:00")
    chflags(pair[0].url.path, 0)
    if try summaries.rewriting?.state != .done || summaries.rewriting?.why.contains(pair[0].id) != true || String(contentsOf: pair[1].url, encoding: .utf8).contains("Before") { problems.append("a second copy: \(String(describing: summaries.rewriting))") }
    try files.removeItem(at: pair[0].url == twin || pair[0].id != names[1] ? pair[0].url : pair[1].url)
    guard list(.short).count == 2 else { return problems + ["the second copy is still there"] }

    // Its records are gone, so it goes, once that is confirmed. The long one stays.
    let span = time("00:00:00") ..< time("00:15:00")
    summaries.dropping(span)
    _ = Erase.run(live, span, apply: true)
    if list(.short).count != 2 { problems.append("the summary went with the records") }
    summaries.enabled = false
    if summaries.rewrite(.short, time("00:00:00")) != .wouldDelete || list(.short).count != 2 { problems.append("it goes without a question") }
    summaries.enabled = true
    if summaries.rewrite(.short, time("00:00:00"), confirmed: true) != .deleted(.init()) || list(.short).count != 1 { problems.append("without records it is not deleted") }
    // Deleted on request, and not written again on its own.
    let requests = script.inputs.count
    if summaries.delete(.short, time("00:15:00")) != .init() || !list(.short).isEmpty { problems.append("it is still there") }
    let restarted = pipeline(root, script)
    while await restarted.step(now) {}
    if script.inputs.count != requests || !list(.short).isEmpty { problems.append("a deleted summary comes back") }
    if try Data(contentsOf: list(.long)[0].url) != long { problems.append("the long one changed") }
    // A long one is written from the short ones there are.
    if summaries.rewrite(.long, time("00:00:00")) != .wouldDelete || summaries.rewrite(.long, time("00:00:00"), confirmed: true) != .deleted(.init()) || !list(.long).isEmpty { problems.append("the long one is not written from what there is") }

    // One that is not there changes nothing, now or later.
    let marks = summaries.memory.appendingPathComponent(Summaries.leftOutFile), noted = try Data(contentsOf: marks)
    if try summaries.delete(.short, time("09:00:00")) != nil || Data(contentsOf: marks) != noted { problems.append("one that is not there leaves a mark") }

    // Off, not over, or held by another copy: nothing leaves the Mac.
    _ = try write(summaries, .short, "00:15:00")
    func refused(_ start: String, _ word: String) -> Bool { if case .refused(let why) = summaries.rewrite(.short, time(start)) { return why.contains(word) } else { return false } }
    var other = true
    summaries.away = { other }
    if !refused("00:15:00", "another copy") { problems.append("two copies write at once") }
    other = false
    if !refused("06:00:00", "not over") { problems.append("a window that is not over is written") }
    summaries.enabled = false
    if !refused("00:15:00", "No AI") { problems.append("one is sent although summaries are off") }
    summaries.enabled = true
    if script.inputs.count != requests { problems.append("\(script.inputs.count - requests) requests were sent") }
    // Asked for, it is written during a pause as well, and from before they were on.
    summaries.held = { true }
    if summaries.delete(.short, time("00:15:00")) != .init() { problems.append("it stays") }
    if await again(.short, "00:15:00") != .started || summaries.rewriting?.state != .done || script.inputs.count != requests + 1 || list(.short).count != 1 { problems.append("what is asked for waits for the pause to end: \(String(describing: summaries.rewriting))") }
    if summaries.delete(.short, time("00:15:00")) != .init() { problems.append("it stays") }

    // One that cannot be deleted is named.
    let held = try write(summaries, .short, "00:15:00")
    chflags(held.path, UInt32(UF_IMMUTABLE))
    if summaries.delete(.short, time("00:15:00"))?.left != [held.path] { problems.append("a summary that stays is not named") }
    chflags(held.path, 0)
    if !files.fileExists(atPath: held.path) { problems.append("the check does not hold the file") }
    return problems
}

/// Spec: storage.md 承诺和目标, 删除
@MainActor
private func unread(_ root: URL) async throws -> [String] {
    let script = Script(), live = Live(parent: root), files = FileManager.default
    let summaries = Summaries(live: live.root, memory: root.appendingPathComponent("Memory"), instructions: { ("Write.", "test") },
                              choice: (saved: { true }, save: { _ in })) { _, input in
        script.inputs.append(input)
        return Writing.Answer(text: note, model: "test")
    }
    try files.createDirectory(at: live.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    summaries.clock = { time("00:00:30") }
    _ = await summaries.step(time("00:00:30"))
    summaries.clock = { time("18:00:00") }
    let run = try session(live.root, [("10:05:00", "mouse.click", body("09:59:58")), ("10:25:00", "mouse.click", body("10:25:00"))], end: "10:26:00")
    let short = try write(summaries, .short, "10:15:00"), long = try write(summaries, .long, "06:00:00")
    var problems = [String]()
    func refused(_ level: SummaryLevel, _ start: String) -> Bool { if case .refused = summaries.rewrite(level, time(start), confirmed: true) { return true } else { return false } }
    func closed(_ path: String, _ mode: mode_t, _ body: () -> Void) { chmod(path, 0); body(); chmod(path, mode) }
    closed(run.appendingPathComponent("segments/2026-01-01T10-20-00Z/events.jsonl").path, 0o600) {
        if summaries.rewrite(.short, time("10:15:00")) != .refused("What it is written from could not be read.") { problems.append("records that cannot be read pass for none") }
    }
    closed(run.path, 0o700) { if !refused(.short, "10:15:00") { problems.append("a session that cannot be read passes for none") } }
    closed(summaries.resources.path, 0o700) {
        if !refused(.long, "06:00:00") { problems.append("summaries that cannot be read pass for none") }
        if summaries.delete(.short, time("10:15:00"))?.left != [summaries.resources.path] { problems.append("a folder that cannot be read passes for deleted") }
    }
    chmod(short.path, 0)
    _ = summaries.rewrite(.long, time("06:00:00"), confirmed: true)
    for _ in 0..<500 where summaries.rewriting?.state == .running { try await Task.sleep(nanoseconds: 10_000_000) }
    chmod(short.path, 0o600)
    if summaries.rewriting?.state != .failed || script.inputs.contains(where: { $0.contains("`6h`") }) { problems.append("a long one is written without its short ones") }
    if try !files.fileExists(atPath: short.path) || Data(contentsOf: long) != Data(note.utf8) { problems.append("an old summary went") }
    // The only row in the file of 10:00 was observed before it.
    _ = try write(summaries, .short, "10:00:00")
    if summaries.rewrite(.short, time("10:00:00")) != .wouldDelete { problems.append("a late row passes for one of this window") }
    // Something else of the window is there: it is not empty, only nothing to write from.
    try put(run, "system.jsonl", clip("10:03:00").replacingOccurrences(of: "clipboard.text", with: "system.idle"))
    if !refused(.short, "10:00:00") { problems.append("a window with records passes for empty") }
    // An error log that cannot be read may repeat what was deleted.
    let log = summaries.memory.appendingPathComponent("log.jsonl")
    try? files.removeItem(at: log)
    try PrivateFile.create(Data((#"{"result":"a fragment","window":"15min 2026-01-01T10:15:00Z"}"# + "\n").utf8), at: log)
    live.summaries = summaries
    chmod(log.path, 0)
    let kept = live.erase(time("10:20:00") ..< time("10:30:00"))
    chmod(log.path, 0o600)
    if kept?.rows != 1 || kept?.left != [.init(place: "Memory/log.jsonl", reason: .notRemoved)] { problems.append("the log is not named: \(String(describing: kept))") }
    if live.erase(time("10:20:00") ..< time("10:30:00"))?.left.isEmpty != true || (try? String(contentsOf: log, encoding: .utf8))?.contains("fragment") != false { problems.append("a retry leaves the log") }
    return problems
}

/// Spec: processing.md 什么时候写
@MainActor
private func underWay(_ root: URL) async throws -> [String] {
    let live = Live(parent: root), script = Script()
    let summaries = Summaries(live: live.root, memory: root.appendingPathComponent("Memory"), instructions: { ("Write.", "test") },
                              choice: (saved: { true }, save: { _ in })) { _, input in
        script.inputs.append(input)
        await script.during?()
        return Writing.Answer(text: note, model: "test")
    }
    try FileManager.default.createDirectory(at: live.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    summaries.clock = { time("00:16:00") }
    _ = await summaries.step(time("00:00:30"))
    _ = try session(live.root, [("00:01:00", "mouse.click", body("00:01:00"))], end: "00:02:00")
    live.summaries = summaries
    // Without a session another copy of the app may hold the records.
    if !summaries.held() { return ["summaries are written by one that does not hold the records"] }
    (summaries.held, summaries.away) = ({ false }, { false })
    script.during = { summaries.dropping(time("00:00:00") ..< time("00:05:00")) }
    _ = await summaries.step(time("00:16:00"))
    var problems = summaries.writtenForCheck.isEmpty ? [] : ["what was written meanwhile is kept"]
    script.during = nil
    _ = live.erase(time("00:00:00") ..< time("00:05:00"))
    while await summaries.step(time("00:16:00")) {}
    if script.inputs.count != 1 { problems.append("it is sent again") }
    // The same for one the user asked for. Nothing is left to write it from, so the old one stays.
    _ = try session(live.root, [("00:21:00", "mouse.click", body("00:21:00"))], end: "00:22:00")
    summaries.clock = { time("00:40:00") }
    let old = try write(summaries, .short, "00:15:00")
    script.during = { live.erase(time("00:20:00") ..< time("00:30:00")) }
    if summaries.rewrite(.short, time("00:15:00"), confirmed: true) != .started { problems.append("it does not start") }
    for _ in 0..<500 where summaries.rewriting?.state == .running { try await Task.sleep(nanoseconds: 10_000_000) }
    script.during = nil
    while await summaries.step(time("00:40:00")) {}
    if summaries.rewriting?.state != .stopped || script.inputs.count != 2 || (try? Data(contentsOf: old)) != Data(note.utf8) { problems.append("a rewriting goes on after its records went: \(String(describing: summaries.rewriting))") }
    // Something is left: it is written again from that, without another word.
    _ = try session(live.root, [("00:16:00", "mouse.click", body("00:16:00", ["mark": .string("goes")])), ("00:25:00", "mouse.click", body("00:25:00", ["mark": .string("stays")]))], end: "00:26:00")
    var handed = [String](), erased = false
    script.during = {
        handed.append((script.inputs.last ?? "").split(separator: "\n").filter { $0.hasPrefix("| - /") }.map { (try? String(contentsOfFile: String($0.dropFirst(4)), encoding: .utf8)) ?? "nothing" }.joined())
        if !erased { erased = true; live.erase(time("00:15:00") ..< time("00:20:00")) }
    }
    summaries.clock = { time("00:31:30") }
    if summaries.rewrite(.short, time("00:15:00"), confirmed: true) != .started { problems.append("it does not start again") }
    for _ in 0..<500 where summaries.rewriting?.state == .running { try await Task.sleep(nanoseconds: 10_000_000) }
    if summaries.rewriting?.state != .done || handed.count != 2 || !handed[0].contains("goes") || handed.last?.contains("goes") != false || handed.last?.contains("stays") != true { problems.append("not written from the rest: \(String(describing: summaries.rewriting)), \(handed)") }
    // Records of another time go meanwhile, which it does not read.
    _ = try session(live.root, [("00:31:00", "mouse.click", body("00:31:00")), ("00:50:00", "mouse.click", body("00:50:00"))], end: "00:51:00")
    let before = script.inputs.count
    script.during = { live.erase(time("00:50:00") ..< time("00:55:00")) }
    if await summaries.step(time("00:46:30")) != true || script.inputs.count != before + 1 || SummaryFile.list(summaries.resources).last?.start != time("00:30:00") { problems.append("a deletion ends a request that has nothing to do with it") }
    return problems
}

/// Spec: storage.md 保留多久
/// Spec: product.md 承诺和目标
@MainActor
private func dated(_ root: URL) async throws -> [String] {
    let live = Live(parent: root), files = FileManager.default
    try files.createDirectory(at: live.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let run = try session(live.root, [("10:05:00", "mouse.click", body("10:05:00", ["mark": .string("old")])), ("10:07:00", "mouse.click", body("10:07:00", ["mark": .string("new")]))], end: "10:16:00")
    let summaries = pipeline(root, Script()), summary = try write(summaries, .short, "10:00:00")
    live.summaries = summaries
    live.selectDaily()
    var problems = live.keepDays == nil ? [] : ["records are not kept for good by default"]
    let later = time("10:06:00").addingTimeInterval(30 * 86400)
    live.expire(now: later)
    if try lines(run).count != 2 { problems.append("records go although nothing was chosen") }
    try live.keep(days: 30)
    let next = Live(parent: root)
    next.selectDaily()
    if next.keepDays != 30 { problems.append("the choice is not kept") }
    live.expire(now: later)
    if try lines(run).keys.sorted() != ["new"] { problems.append("left: \(try lines(run).keys.sorted())") }
    if !files.fileExists(atPath: summary.path) { problems.append("the summary went as well") }
    // Once a day.
    live.expire(now: later.addingTimeInterval(3600))
    if try lines(run).isEmpty { problems.append("it runs again within the day") }
    live.expire(now: later.addingTimeInterval(86400))
    if files.fileExists(atPath: run.path) { problems.append("it does not run on the next day") }
    // An update takes the choice along, and an older file has none.
    var saved = try JSONSerialization.jsonObject(with: JSONEncoder().encode(live.preferences)) as? [String: Any] ?? [:]
    if saved["keepDays"] as? Int != 30 { problems.append("the settings do not hold it") }
    saved["keepDays"] = nil
    if try JSONDecoder().decode(DailyPreferences.self, from: JSONSerialization.data(withJSONObject: saved)).keepDays != nil { problems.append("an older file deletes records") }
    try live.keep(days: nil)
    if live.keepDays != nil { problems.append("it cannot be ended") }
    return problems
}

/// Spec: product.md 怎么用
/// Spec: storage.md 删除, 承诺和目标
@MainActor
private func asked(_ root: URL) async throws -> [String] {
    let live = Live(parent: root), files = FileManager.default
    try files.createDirectory(at: live.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let run = try session(live.root, [("10:05:00", "mouse.click", body("10:05:00")), ("10:07:00", "mouse.click", body("10:06:50", until: 20))], end: "10:16:00")
    let summaries = pipeline(root, Script()), summary = try write(summaries, .short, "10:00:00")
    live.summaries = summaries
    live.selectDaily()
    func ask(_ method: String, _ sent: [String: Any]) async throws -> [String: Any] {
        switch live.answer(method, try JSONSerialization.data(withJSONObject: sent)) {
        case .ok(let data): return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        case .failed(let text): return ["error": text]
        case .later(let work):
            switch await Task.detached(operation: work).value { case .ok(let data): return Records.row(data) ?? [:]; case .failed(let text): return ["error": text]; case .later: return ["error": "later"] }
        }
    }
    var problems = [String]()
    let span: [String: Any] = ["from": "2026-01-01T18:04:00+08:00", "to": "2026-01-01T10:07:00.000Z"]
    let plan = try await ask("delete_records", span)
    if plan["wouldDeleteRows"] as? Int != 2 || plan["rowsAcrossTheEdge"] as? Int != 1 || (plan["next"] as? String)?.contains("confirmed") != true { problems.append("the preview says \(plan)") }
    if try lines(run).count != 2 { problems.append("the preview deletes") }
    for wrong in [[:], ["from": "yesterday"], ["from": "2026-01-01T10:07:00Z", "to": "2026-01-01T10:00:00Z"], ["minutes": 5, "all": true], ["minutes": 5, "confirmed": true], ["confirmed": true], ["all": true, "to": "2026-01-01T10:07:00Z"],
                  ["all": 1], ["all": false], ["minutes": true], ["minutes": "5"], span.merging(["app": "com.example.A"]) { own, _ in own }] as [[String: Any]] {
        if try await ask("delete_records", wrong)["error"] == nil { problems.append("\(wrong) is taken") }
    }
    if try await ask("update_settings", ["keepDays": 1])["error"] == nil || live.keepDays != nil { problems.append("a shorter time deletes without a question") }
    if try await ask("update_settings", ["keepDays": 0])["error"] == nil { problems.append("no days at all are taken") }
    if try await ask("delete_summary", ["level": "15min", "start": "2026-01-01T10:00:00Z"])["error"] == nil || !files.fileExists(atPath: summary.path) { problems.append("a summary goes without a question") }
    if try await ask("rewrite_summary", ["level": "15min", "start": "2026-01-01T10:03:00Z"])["error"] == nil { problems.append("a window that does not exist is taken") }

    for word in ["x", 1, "true", NSNull()] as [Any] {
        if try await ask("delete_records", span.merging(["confirmed": word]) { _, new in new })["error"] == nil || lines(run).count != 2 { problems.append("\(word) confirms") }
    }
    for wrong in [["keepDays": true], ["keepDays": 3.5], ["keepDays": 30, "app": "x"], [:]] as [[String: Any]] {
        if try await ask("update_settings", wrong)["error"] == nil || live.keepDays != nil { problems.append("\(wrong) is taken as a setting") }
    }
    // An edge between two milliseconds counts as it does in a query, and is given back as it was meant.
    let search = Query(root: live.root, summaries: root.appendingPathComponent("none"))
    try PrivateFile.replace(run.appendingPathComponent("run.json"), with: JSONEncoder().encode(Live.Run(id: UUID(uuidString: run.lastPathComponent)!, started: time("10:00:00"), label: "", bundle: DailyScope.bundle, content: true, actions: true, mvp: true)))
    for (from, to, rows) in [("2026-01-01T10:05:00.000500Z", "2026-01-01T10:06:49.999999Z", 0), ("2026-01-01T10:04:59.999500Z", "2026-01-01T10:05:00.000500Z", 1),
                             ("2026-01-01T10:05:00.000001Z", "2026-01-01T10:05:01Z", 0), ("2026-01-01T10:05:00Z", "2026-01-01T10:05:00.000001Z", 1)] {
        let fine = try await ask("delete_records", ["from": from, "to": to])
        let again = try await ask("delete_records", ["from": fine["from"] ?? "", "to": fine["to"] ?? ""])
        if try search.answer("recent", ["since": from, "before": to])["matches"] as? Int != rows { problems.append("a query sees something else from \(from) to \(to)") }
        if fine["wouldDeleteRows"] as? Int != rows || again["wouldDeleteRows"] as? Int != rows || again["from"] as? String != fine["from"] as? String || again["to"] as? String != fine["to"] as? String { problems.append("\(from): \(fine), then \(again)") }
    }
    for (method, sent, word) in [("delete_records", ["from": "2026-01-01T10:00:00Z", "confirmed": true], "has not been told"), ("update_settings", ["keepDays": 36501], "36500")] as [(String, [String: Any], String)] {
        if (try await ask(method, sent)["error"] as? String)?.contains(word) != true { problems.append("\(method) does not say what is wrong") }
    }
    let tools = Dictionary(uniqueKeysWithValues: Assistant.tools.map { ($0["name"] as? String ?? "", $0) })
    let days = ((tools["mac_history_update_settings"]?["inputSchema"] as? [String: Any])?["properties"] as? [String: [String: Any]])?["keepDays"]
    if days?["maximum"] as? Int != 36500 || (tools["mac_history_rewrite_summary"]?["annotations"] as? [String: Any])?["idempotentHint"] as? Bool != false { problems.append("a tool promises something else") }
    // Agreed to is what was told, and that once.
    live.previews.drop(["delete_records", "delete_summary", "update_settings", "rewrite_summary"])
    var sure: [String: Any] = span
    sure["confirmed"] = true
    if try await ask("delete_records", sure)["error"] == nil || lines(run).count != 2 { problems.append("it goes although nobody was told") }
    _ = try await ask("delete_records", span)
    for other in [["to": "2026-01-01T10:20:00Z"], ["from": "2026-01-01T10:00:00Z"]] {
        if try await ask("delete_records", sure.merging(other) { _, new in new })["error"] == nil || lines(run).count != 2 { problems.append("another span goes than was told") }
    }
    if try await ask("delete_records", ["all": true, "confirmed": true])["error"] == nil || lines(run).count != 2 { problems.append("all of it goes for a part") }
    let answer = try await ask("delete_records", sure)
    if answer["deletedRows"] as? Int != 2 || answer["complete"] as? Bool != true || files.fileExists(atPath: run.path) || !files.fileExists(atPath: summary.path) { problems.append("the deletion says \(answer)") }
    if try await ask("delete_records", sure)["error"] == nil { problems.append("one answer is good for two times") }
    let last: [String: Any] = ["level": "15min", "start": "2026-01-01T10:00:00Z"]
    live.previews.drop(["delete_records", "delete_summary", "update_settings", "rewrite_summary"])
    let agreed = last.merging(["confirmed": true]) { own, _ in own }, other = try write(summaries, .short, "10:15:00")
    if try await ask("delete_summary", agreed)["error"] == nil || !files.fileExists(atPath: summary.path) { problems.append("a summary goes although nobody was told") }
    _ = try await ask("delete_summary", last)
    if try await ask("delete_summary", agreed.merging(["start": "2026-01-01T10:15:00Z"]) { _, new in new })["error"] == nil || !files.fileExists(atPath: other.path) { problems.append("another summary goes than was told") }
    // The text is a new one by now.
    try PrivateFile.replace(summary, with: Data(note.replacingOccurrences(of: "Sample", with: "Newer").utf8))
    if try await ask("delete_summary", agreed)["error"] == nil || !files.fileExists(atPath: summary.path) { problems.append("a summary goes that changed since") }
    if (try await ask("rewrite_summary", last)["error"] as? String)?.contains("confirmed") != true || !files.fileExists(atPath: summary.path) { problems.append("writing again deletes without a question") }
    if try await ask("delete_summary", last)["error"] as? String == nil { problems.append("it is not told") }
    if try await ask("delete_summary", last.merging(["confirmed": true]) { own, _ in own })["deleted"] as? Bool != true || files.fileExists(atPath: summary.path) { problems.append("the summary stays") }
    if try await ask("delete_summary", last.merging(["confirmed": true]) { own, _ in own })["error"] == nil { problems.append("one that is not there is deleted") }
    // Nothing is old enough today. Tomorrow something is.
    if (try await ask("update_settings", ["keepDays": 400])["error"] as? String)?.contains("400 days") != true || live.keepDays != nil { problems.append("a shorter time needs no question while there is nothing old") }
    if try await ask("update_settings", ["keepDays": 300, "confirmed": true])["error"] == nil || live.keepDays != nil { problems.append("another number of days is taken than was told") }
    let kept = try await ask("update_settings", ["keepDays": 400, "confirmed": true])
    let longer = try await ask("update_settings", ["keepDays": 500]), second = try await ask("update_settings", ["keepDays": 400, "confirmed": true])
    if longer["error"] != nil || second["error"] == nil { problems.append("a longer time needs a question, or a shorter one none the second time") }
    if kept["keepDays"] as? Int != 400 || kept["skipApps"] == nil || live.keepDays != 500 { problems.append("the setting says \(kept)") }
    if try await ask("update_settings", ["keepDays": NSNull()])["keepDays"] is NSNull == false { problems.append("it cannot be ended") }
    return problems
}

/// Time passes between the question and the answer, and recording goes on.
/// Spec: product.md 怎么用
/// Spec: storage.md 承诺和目标, 删除
/// Spec: access.md 替你管理
@MainActor
private func settled(_ root: URL) async throws -> [String] {
    var problems = [String]()
    func ask(_ live: Live, _ sent: [String: Any]) throws -> [String: Any] {
        switch live.answer("delete_records", try JSONSerialization.data(withJSONObject: sent)) {
        case .ok(let data): return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        case .failed(let text): return ["error": text]
        case .later(let work):
            // Nothing of this needs the main thread.
            switch work() { case .ok(let data): return Records.row(data) ?? [:]; case .failed(let text): return ["error": text]; case .later: return ["error": "later"] }
        }
    }
    /// The times of the rows about the computer in one session.
    func times(_ live: Live, _ id: UUID?) -> [String] {
        let file = live.root.appendingPathComponent((id?.uuidString ?? "") + "/system.jsonl")
        return ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").compactMap {
            (((try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any])?["observed"] as? [String: Any])?["at"] as? String
        }
    }
    func happens(_ live: Live) async throws {
        try await Task.sleep(nanoseconds: 30_000_000)
        live.workspace(NSWorkspace.screensDidSleepNotification)
        live.workspace(NSWorkspace.screensDidWakeNotification)
    }
    func open(_ name: String) throws -> Live {
        let live = Live(parent: root.appendingPathComponent(name))
        try FileManager.default.createDirectory(at: live.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        live.selectDaily()
        (live.computer, live.clipboardEnabled) = (false, false)
        return live
    }

    // Through an Agent, all of it.
    let live = try open("All"), old = try session(live.root, [("10:05:00", "mouse.click", body("10:05:00"))], end: "10:16:00")
    // A line whose time nobody can tell was still there before.
    try put(old, "clipboard.jsonl", "damaged\n")
    // And one from when the clock was ahead.
    try put(old, "system.jsonl", #"{"kind":"system.idle","timestamp":"2099-01-01T00:00:00Z"}"# + "\n")
    live.start()
    if try ask(live, ["all": true, "confirmed": true])["error"] == nil || times(live, live.current).isEmpty { problems.append("all of it goes although nobody was told") }
    let id = live.current, plan = try ask(live, ["all": true]), then = times(live, id)
    if plan["cannotTellOrRead"] != nil { problems.append("the preview says \(plan)") }
    try await happens(live)
    // The files were copied, and so are newer than what they hold.
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: old.appendingPathComponent("system.jsonl").path)
    let now = times(live, id), done = try ask(live, ["all": true, "confirmed": true]), kept = times(live, id)
    if then.isEmpty || now.count <= then.count || kept.prefix(now.count - then.count) != now.dropFirst(then.count) || !Set(kept).isDisjoint(with: then) { problems.append("kept \(kept) of \(now), told of \(then)") }
    if FileManager.default.fileExists(atPath: old.path) || done["complete"] as? Bool != true || done["deletedRows"] as? Int != plan["wouldDeleteRows"] as? Int { problems.append("asked \(plan), did \(done)") }
    live.finish()

    // What comes late, with a time that was asked about, was not counted.
    for all in [false, true] {
        let place = try open("Late \(all)"), run = try session(place.root, [("10:01:00", "mouse.click", body("10:01:00", ["mark": .string("told")]))], end: "10:02:00")
        try put(run, "clipboard.jsonl", clip("10:02:00"))
        let mine = run.appendingPathComponent("manual.txt"), sent: [String: Any] = all ? ["all": true] : ["from": "2026-01-01T10:00:00Z", "to": "2026-01-01T10:30:00Z"]
        try Data("mine".utf8).write(to: mine)
        if try ask(place, sent)["wouldDeleteRows"] as? Int != 2 { problems.append("the preview counts something else") }
        let store = try SegmentStore(root: run.appendingPathComponent("segments"))
        try store.append(kind: "mouse.click", at: time("10:03:00"), body: body("10:01:30", ["mark": .string("late")]))
        try store.append(kind: "mouse.click", at: time("10:13:00"), body: body("10:01:40", ["mark": .string("in a file of its own")]))
        try store.close(at: time("10:14:00"))
        try put(run, "clipboard.jsonl", clip("10:02:00") + clip("10:01:00"))
        let other = try session(place.root, [("10:01:00", "mouse.click", body("10:01:00"))], end: "10:02:00")
        let gone = try ask(place, sent.merging(["confirmed": true]) { own, _ in own })
        if try gone["deletedRows"] as? Int != 2 || lines(run).keys.sorted() != ["in a file of its own", "late"] || text(run, "clipboard.jsonl") != clip("10:01:00") || lines(other).count != 1 { problems.append("late rows go: \(gone), left \(try lines(run).keys.sorted())") }
        // Nothing of the user goes with the last row.
        if try ask(place, sent)["wouldDeleteRows"] as? Int != 4 || ask(place, sent.merging(["confirmed": true]) { own, _ in own })["deletedRows"] as? Int != 4 { problems.append("the rest does not go") }
        if !FileManager.default.fileExists(atPath: mine.path) || FileManager.default.fileExists(atPath: run.path + "/clipboard.jsonl") || FileManager.default.fileExists(atPath: other.path) { problems.append("a file of the user goes, or records stay") }
    }

    // A link leads to somebody else's files.
    let linked = try open("Linked"), aside = root.appendingPathComponent("Aside")
    try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let foreign = try session(aside, [("10:05:00", "mouse.click", body("10:05:00"))], end: "10:16:00"), own = try session(linked.root, [("10:15:00", "mouse.click", body("10:15:00"))], end: "10:16:00")
    try put(foreign, "clipboard.jsonl", clip("10:05:00"))
    try FileManager.default.createSymbolicLink(at: linked.root.appendingPathComponent(UUID().uuidString), withDestinationURL: foreign)
    try FileManager.default.createSymbolicLink(at: own.appendingPathComponent("segments/2026-01-01T10-00-00Z"), withDestinationURL: foreign.appendingPathComponent("segments/2026-01-01T10-00-00Z"))
    for sent in [["from": "2026-01-01T10:00:00Z", "to": "2026-01-01T10:30:00Z"], ["all": true]] as [[String: Any]] {
        _ = try ask(linked, sent)
        let gone = try ask(linked, sent.merging(["confirmed": true]) { own, _ in own })
        if try lines(foreign).count != 1 || text(foreign, "clipboard.jsonl") != clip("10:05:00") || (gone["notDeleted"] as? [Any])?.count ?? 0 < 2 { problems.append("a deletion follows a link: \(gone)") }
    }

    // In the menu, the last minutes.
    let menu = try open("Menu"), past = try session(menu.root, [], end: "10:00:00")
    func minutesAgo(_ count: Double) -> String { #"{"kind":"clipboard.text","text":"x","timestamp":""# + SummaryInput.stamp(Date().addingTimeInterval(-count * 60)) + "\"}\n" }
    let early = minutesAgo(5), late = minutesAgo(4)
    try put(past, "clipboard.jsonl", early)
    menu.start()
    let session = menu.current
    var seen = [String]()
    menu.clearRecent("10 分钟", 600) { _ in
        seen = times(menu, session)
        // The dialog is open for a while. Something from before it is written meanwhile.
        try? put(past, "clipboard.jsonl", early + late)
        Thread.sleep(forTimeInterval: 0.03)
        menu.workspace(NSWorkspace.screensDidSleepNotification)
        menu.workspace(NSWorkspace.screensDidWakeNotification)
        return true
    }
    if text(past, "clipboard.jsonl") != late { problems.append("the menu takes \(text(past, "clipboard.jsonl") ?? "everything") for what it asked about") }
    let rest = times(menu, session)
    if seen.isEmpty || rest.isEmpty || !Set(rest).isDisjoint(with: seen) { problems.append("the menu keeps \(rest) of \(seen)") }
    menu.clearRecent("10 分钟", 600) { _ in false }
    if times(menu, session) != rest { problems.append("the menu deletes although nobody agreed") }
    menu.finish()
    return problems
}

/// Two ask for the very same while recording goes on. Each word counts for what was told with it.
/// Spec: storage.md 承诺和目标, 删除
/// Spec: product.md 怎么用
@MainActor
private func twice(_ root: URL) async throws -> [String] {
    var problems = [String]()
    let live = Live(parent: root)
    try FileManager.default.createDirectory(at: live.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    live.selectDaily()
    let run = try session(live.root, [], end: "10:16:00")
    func ask(_ more: [String: Any] = [:]) throws -> [String: Any] {
        switch live.answer("delete_records", try JSONSerialization.data(withJSONObject: ["all": true].merging(more) { $1 })).whole { case .ok(let data): return Records.row(data) ?? [:]; case .failed(let text): return ["error": text]; case .later: return [:] }
    }
    func sure(_ id: Any?) -> [String: Any] { id.map { ["confirmed": true, "preview": $0] } ?? ["confirmed": true] }
    func rows() -> String? { text(run, "clipboard.jsonl") }
    let one = clip("10:01:00"), two = clip("10:02:00")
    try put(run, "clipboard.jsonl", one)
    let first = try ask()
    try put(run, "clipboard.jsonl", one + two)
    let second = try ask()
    if first["wouldDeleteRows"] as? Int != 1 || second["wouldDeleteRows"] as? Int != 2 || first["preview"] as? String == second["preview"] as? String { problems.append("two previews are \(first) and \(second)") }
    // Nobody says which one is meant.
    if try (ask(sure(nil))["error"] as? String)?.contains("reconnect") != true || rows() != one + two { problems.append("without a name one of them is taken") }
    if try ask(sure("x"))["error"] == nil || rows() != one + two { problems.append("a name that was never given is taken") }
    if try ask(sure(first["preview"]))["deletedRows"] as? Int != 1 || rows() != two { problems.append("the first word deletes \(rows() ?? "all")") }
    // The other was told before that, and used is used.
    for old in [first, second] { if try ask(sure(old["preview"]))["error"] == nil || rows() != two { problems.append("a word outlives the deletion") } }
    // A refusal tells how it is now. Only its name counts for that, and not a blind second try.
    let refused = try ask(sure(second["preview"]))["error"] as? String ?? ""
    if !refused.contains(#""wouldDeleteRows":1"#) { problems.append("a refusal does not tell anew: \(refused)") }
    if try ask(sure(nil))["error"] == nil || rows() != two { problems.append("a second try without a question goes through") }
    // Another start of the app knows of none.
    let told = try ask(), again = Live(parent: root)
    again.selectDaily()
    if case .ok = again.answer("delete_records", try JSONSerialization.data(withJSONObject: ["all": true].merging(sure(told["preview"])) { $1 })).whole { problems.append("a word outlives the app") }
    // Something is deleted while it is being counted.
    let counting = live.answer("delete_records", Data(#"{"all":true}"#.utf8))
    live.erase(time("09:00:00") ..< time("09:01:00"))
    if case .ok = counting.whole { problems.append("a count of files that have changed is told") }
    // What comes after the question is not counted, however late the counting begins.
    let early = live.answer("delete_records", Data(#"{"all":true}"#.utf8))
    try put(run, "clipboard.jsonl", two + one)
    if case .ok(let data) = early.whole, Records.row(data)?["wouldDeleteRows"] as? Int == 1 {} else { problems.append("the counting takes in what came after the question") }

    // Used is used, also where nothing else changed.
    let store = Previews(), notice = Previews.Notice(method: "x", about: []), id = store.issue(notice, "told")
    if case .one = store.take(notice, id) {} else { problems.append("a word does not count once") }
    if case .none = store.take(notice, id) {} else { problems.append("a word counts twice") }

    // The menu asks again when something else was deleted while its question was open.
    var asked = 0
    live.clearRecent("10 分钟", 600) { _ in
        asked += 1
        if asked == 1 { live.erase(time("09:00:00") ..< time("09:01:00")) }
        return true
    }
    if asked != 2 { problems.append("the menu asks \(asked) times") }
    return problems
}

/// Spec: product.md 怎么用
/// Spec: access.md 替你管理
@MainActor
private func widened(_ root: URL) async throws -> [String] {
    var problems = [String]()
    let live = Live(parent: root)
    try FileManager.default.createDirectory(at: live.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    _ = try session(live.root, [("10:05:00", "mouse.click", body("10:05:00"))], end: "10:16:00")
    live.selectDaily()
    (live.computer, live.clipboardEnabled) = (false, false)
    live.start()
    defer { live.finish() }
    func ask(_ method: String, _ sent: [String: Any] = [:]) throws -> String? {
        if case .failed(let text) = live.answer(method, try JSONSerialization.data(withJSONObject: sent)).whole { return text }
        return nil
    }
    // Less is done at once.
    if try ask("update_settings", ["skipWebsites": ["bank.invalid"]]) != nil || live.sites.omit != ["bank.invalid"] { problems.append("less needs a question") }
    // More, and a shorter time, are told together, and nothing is done.
    let before = live.preferences, unasked: [String: Any] = ["recordApps": ["com.apple.Passwords"]]
    if try ask("update_settings", unasked.merging(["confirmed": true]) { own, _ in own }) == nil || live.preferences != before { problems.append("more is recorded although nobody was told") }
    let more: [String: Any] = ["recordApps": ["com.apple.Passwords"], "recordWebsites": ["bank.invalid"]]
    let told = try ask("update_settings", more.merging(["keepDays": 1]) { own, _ in own }) ?? ""
    if !["com.apple.Passwords", "bank.invalid", "older than 1 days", "confirmed"].allSatisfy(told.contains) || live.preferences != before { problems.append("more is said to be: \(told)") }
    for other in [more, unasked.merging(["keepDays": 1]) { own, _ in own }, ["keepDays": 1]] as [[String: Any]] {
        if try ask("update_settings", other.merging(["confirmed": true]) { own, _ in own }) == nil || live.preferences != before { problems.append("another change is made than was told") }
    }
    _ = try ask("update_settings", more)
    if try ask("update_settings", more.merging(["confirmed": true]) { own, _ in own }) != nil || live.excludedApps.contains("com.apple.Passwords") || live.sites.active || live.keepDays != nil { problems.append("it is not done after the answer") }

    // The mark for every application is none that can be named.
    if try ask("update_settings", ["otherApps": "skip", "recordApps": ["*"]])?.contains("one application") != true { problems.append("the mark for every application is taken for one") }
    var odd = live.preferences
    (odd.everyApp, odd.apps) = (false, ["*", "a"])
    if try JSONDecoder().decode(DailyPreferences.self, from: JSONEncoder().encode(odd)).apps != ["a"] { problems.append("the mark for every application comes back as one") }

    // What counts as more.
    func set(_ every: Bool, _ apps: Set<String>, _ out: Set<String>, only: Bool = false, _ allowed: String = "", _ omit: String = "") -> DailyPreferences {
        DailyPreferences(apps: apps, computer: true, clipboard: true, sites: DailySites(onlyListed: only, allowed: allowed, excluded: omit), everyApp: every, excludedApps: out)
    }
    let cases: [(DailyPreferences, DailyPreferences, [String])] = [
        (set(true, [], ["a"]), set(true, [], ["a", "b"]), []), (set(true, [], ["a", "b"]), set(true, [], ["b"]), ["a"]),
        (set(false, ["a"], []), set(true, [], []), ["every application"]), (set(true, [], ["b"]), set(false, ["a", "b"], []), ["b"]),
        (set(true, [], ["b"]), set(false, ["a", "b"], ["b"]), []), (set(false, ["a"], []), set(false, ["a", "c"], []), ["c"]),
        (set(true, [], [], "", "x.invalid"), set(true, [], [], "", "www.x.invalid"), ["x.invalid"]), (set(true, [], [], "", "www.x.invalid"), set(true, [], [], "", "x.invalid"), []),
        (set(true, [], [], only: true, "x.invalid"), set(true, [], []), ["every website that is not excluded"]), (set(true, [], []), set(true, [], [], only: true, "x.invalid"), []),
        (set(true, [], [], only: true, "x.invalid"), set(true, [], [], only: true, "www.x.invalid"), []), (set(true, [], [], only: true, "x.invalid", "www.x.invalid"), set(true, [], [], only: true, "x.invalid"), ["www.x.invalid"])
    ]
    for (from, to, wanted) in cases where from.added(by: to) != wanted { problems.append("\(from) to \(to) adds \(from.added(by: to))") }

    // A pause of the user.
    live.pause()
    if try ask("resume", ["confirmed": true]) == nil || live.phase != .paused { problems.append("the pause ends although nobody was told") }
    if try ask("resume")?.contains("confirmed") != true || live.phase != .paused { problems.append("the pause ends without a question") }
    // Another pause than the one they were told of.
    live.resume()
    live.pause()
    if try ask("resume", ["confirmed": true]) == nil || live.phase != .paused { problems.append("a later pause ends with an earlier answer") }
    if try ask("resume")?.contains("confirmed") != true { problems.append("the later pause is not told") }
    if try ask("resume", ["confirmed": true]) != nil || live.phase != .recording { problems.append("the pause does not end") }
    if try ask("resume") != nil { problems.append("there is a question although it records") }
    if try ask("pause") != nil || live.phase != .paused { problems.append("a pause needs a question") }
    return problems
}
