import Foundation
import struct os.OSAllocatedUnfairLock
import RecorderStore

/// A day that was made up: what the recorder would have written, half minute
/// by half minute, about somebody who did this.
/// Helper
@MainActor
final class Day {
    let place: URL
    init(_ place: URL) { self.place = place }
    var live: URL { place.appendingPathComponent("Mac History/Data.noindex/Records") }
    lazy var app = Live(parent: place)
    var statistics: URL { app.statistics }
    /// Helper
    nonisolated static func at(_ text: String) -> Date { ISO8601DateFormatter().date(from: "2026-01-05T" + text + (text.count == 5 ? ":00Z" : "Z"))! }
    /// Helper
    static func stamp(_ seconds: Double) -> String { Limits.text(Limits.micros(at("00:00")) + Int64(seconds * 1_000_000), .gmt) }
    /// Helper
    static func second(_ text: String) -> Double { at(text).timeIntervalSince(at("00:00")) }

    /// One session. `inputs`: when the user moved the pointer, which leaves no row but in the timer.
    @discardableResult
    func session(_ from: String, _ to: String, ends: Bool = true, inputs: [String] = [], timer: Bool = true, rows: [String] = [], clips: [String] = [], system: [String] = [], beat: (Double) -> String? = { _ in nil }, scope: Int = 0, asleep: ClosedRange<Double>? = nil) throws -> URL {
        let folder = live.appendingPathComponent(UUID().uuidString), files = FileManager.default, begin = Self.second(from), end = Self.second(to)
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let run = Live.Run(id: UUID(uuidString: folder.lastPathComponent)!, started: Self.at(from), label: "Synthetic", bundle: DailyScope.bundle, content: true, actions: true, mvp: true, scope: DailyScope.every, textClipboard: true, keyboardCommands: true, keyboardText: true)
        try PrivateFile.create(JSONEncoder().encode(run), at: folder.appendingPathComponent("run.json"))
        func put(_ name: String, _ lines: [String]) throws {
            let file = folder.appendingPathComponent(name)
            try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try PrivateFile.create(Data(lines.map { $0 + "\n" }.joined().utf8), at: file)
        }
        var beats = stride(from: begin, to: end, by: 30).map { second in
            #"{"updatedAt":"\#(Self.stamp(second).prefix(19))Z","capture":{"outOfScope":\#(second > begin + 60 ? scope : 0)},"# + (beat(second) ?? #""state":"running","routes":{"interface":"recording","applications":"recording","clipboard":"recording"}"#) + "}"
        }
        // The process stands still: one word before it, one after it, and nothing in between.
        if let asleep {
            beats.removeAll { row in let at = Self.second(String(row.dropFirst(25).prefix(8))); return asleep.contains(at) }
            for (at, state) in [(asleep.lowerBound, #""state":"paused","reasons":["asleep"]"#), (asleep.upperBound, #""state":"running","routes":{"applications":"recording"}"#)] { beats.append(#"{"updatedAt":"\#(Self.stamp(at).prefix(19))Z","capture":{"outOfScope":0},\#(state)}"#) }
            beats.sort { $0.dropFirst(14).prefix(20) < $1.dropFirst(14).prefix(20) }
        }
        if ends { beats.append(#"{"updatedAt":"\#(Self.stamp(end).prefix(19))Z","state":"stopped"}"#) }
        try put("health.jsonl", beats)
        let known = (inputs.map(Self.second) + rows.compactMap { $0.contains(#""kind":"mouse"#) && !$0.contains(#""sourceProcess":7"#) ? $0.components(separatedBy: #""at":""#).last.map { Self.second(String($0.dropFirst(11).prefix(8))) } : nil }).sorted()
        let idle = !timer ? [] : stride(from: begin, to: end, by: 60).filter { asleep?.contains($0) != true }.map { second in
            #"{"kind":"system.idle","timestamp":"\#(Self.stamp(second))","observed":{"at":"\#(Self.stamp(second))","tick":1},"idle":{"hid":{"any":\#(second - (known.last { $0 <= second } ?? -36_000))}}}"#
        }
        if timer { try put("system.jsonl", idle + system) }
        if !clips.isEmpty { try put("clipboard.jsonl", clips) }
        for (name, rows) in Dictionary(grouping: rows, by: { row in String(row.components(separatedBy: #""at":""#).last!.prefix(15)) + "0:00Z" }) { try put("segments/" + name.replacingOccurrences(of: ":", with: "-") + "/events.jsonl", rows) }
        return folder
    }
    /// Helper
    static func row(_ time: String, _ kind: String, _ app: String = "example.A", window: Int = 1, url: String? = nil, _ more: String = "") -> String {
        #"{"id":1,"kind":"\#(kind)","app":{"bundleIdentifier":"\#(app)","name":"A"},"window":{"windowID":\#(window)\#(url.map { #","url":"\#($0)""# } ?? "")},"observed":{"at":"\#(stamp(second(time)))","tick":1},"timestamp":"2026-01-05T00:00:00Z"\#(more.isEmpty ? "" : "," + more)}"#
    }
    /// The first file of that name.
    func file(_ name: String, of segment: String = "") throws -> URL {
        guard let one = try FileManager.default.subpathsOfDirectory(atPath: live.path).sorted().first(where: { $0.hasSuffix(name) && (segment.isEmpty || $0.contains(segment)) }) else { throw PrivateFile.invalid }
        return live.appendingPathComponent(one)
    }
    func figures(_ from: String, _ to: String, now: String = "23:00") -> Figures {
        Statistics.figures(live, statistics, Statistics.whole(Self.at(from), Self.at(to), now: Self.at(now))!, now: Self.at(now))
    }
    func query(now: String = "23:00") -> Query { Query(root: live, summaries: place.appendingPathComponent("Mac History/Data.noindex/Memory/resources"), zone: .gmt, now: { Self.at(now) }) }
}
private extension Figures {
    /// What was counted, whether or not the records are still there.
    var values: Figures { var one = self; one.bare = []; return one }
    /// In seconds.
    /// Helper
    func time(_ app: String) -> Int { Int((apps.first { $0.app == app }?.time ?? 0) / 1_000_000) }
    var seconds: [Int] { [present, away, unknown].map { Int($0 / 1_000_000) } }
    /// Helper
    func why() -> [String] { gaps.map { "\(Int(($0.span.upperBound - $0.span.lowerBound) / 1_000_000)) \($0.why.rawValue) \($0.missing.sorted().joined(separator: ","))".trimmingCharacters(in: .whitespaces) } }
}

/// Spec: processing.md 承诺和目标, 统计
/// Spec: access.md 替你管理
/// Spec: interface.md 能有什么
@MainActor
func checkStatistics(in root: URL) async throws {
    func require(_ ok: Bool, _ line: Int = #line) throws { if !ok { print("statistics failed at \(line)"); throw PrivateFile.invalid } }
    let row = Day.row

    // An hour in one application, half of it without a touch. What is beyond the rule is no time in it.
    let still = Day(root.appendingPathComponent("Still"))
    try still.session("10:00", "11:00", inputs: ["10:00", "10:02", "10:04", "10:06", "10:08", "10:10", "10:40", "10:42", "10:44", "10:46", "10:48", "10:50", "10:52", "10:54", "10:56", "10:58"], rows: [row("10:00", "window.changed", "example.A", 1, nil, "")])
    var all = still.figures("10:00", "11:00")
    try require(all.time("example.A") == 33 * 60 && all.seconds == [33 * 60, 27 * 60, 0] && all.gaps.isEmpty && all.open == nil)
    try require(all.stretches.map { Int(($0.upperBound - $0.lowerBound) / 60_000_000) } == [13, 20])
    // It says that it is an estimate, and by which rule.
    let told = try still.query().answer("statistics", ["since": "2026-01-05T10:00:00Z", "before": "2026-01-05T11:00:00Z"]), estimate = told["estimate"] as? [String: Any]
    try require((estimate?["rule"] as? String)?.contains("until 3 minutes after it") == true && estimate?["away_after_minutes"] as? Int == 3 && told["provisional_from"] == nil)
    // Another rule, for every figure from then on.
    try require(still.app.answer("update_settings", Data(#"{"awayAfterMinutes":1}"#.utf8)).isRefused && still.app.answer("update_settings", Data(#"{"awayAfterMinutes":61}"#.utf8)).isRefused)
    try FileManager.default.createDirectory(at: still.live, withIntermediateDirectories: true)
    try require(!still.app.answer("update_settings", Data(#"{"awayAfterMinutes":10}"#.utf8)).isRefused)
    all = still.figures("10:00", "11:00")
    try require(all.rule.minutes == 10 && all.time("example.A") == 40 * 60 && all.seconds == [40 * 60, 20 * 60, 0])
    // Pieces of it are the whole, wherever it is cut.
    let whole = still.figures("10:00", "11:00"), pieces = [("10:00", "10:07"), ("10:07", "10:44"), ("10:44", "11:00")].map { still.figures($0.0, $0.1) }
    try require(pieces.reduce(0) { $0 + $1.present } == whole.present && pieces.reduce(0) { $0 + $1.time("example.A") } == whole.time("example.A"))

    // From one to another, websites, and something that is not recorded.
    let moves = Day(root.appendingPathComponent("Moves")), busy = stride(from: 0, to: 60, by: 1).map { String(format: "10:%02d", $0) }
    try moves.session("08:00", "11:00", inputs: ["08:00"] + busy, rows: [
        row("08:00", "window.changed", "example.A", 1, nil, ""),
        row("10:10", "window.changed", "com.apple.Safari", 2, "https://www.one.invalid/a?q=1", ""),
        row("10:20", "local.interface_snapshot", "com.apple.Safari", 2, "https://two.invalid/", ""),
        row("10:22", "local.interface_snapshot", "com.apple.Safari", 2, nil, ""),
        row("10:25", "keyboard.shortcut", "com.apple.Spotlight", 9, nil, #""keyboard":{"keyEquivalent":"a","modifiers":["command"]}"#),
        row("10:30", "local.front_ended", "com.apple.Safari", 2, nil, ""),
        row("10:40", "window.changed", "example.A", 1, nil, ""),
        row("10:45", "mouse.click", "example.B", 5, nil, #""mouse":{"button":"left"}"#)], scope: 4)
    all = moves.figures("10:00", "11:00")
    // It came to the front two hours before that, and a click on another window does not bring that to the front.
    try require(all.time("example.A") == 30 * 60 && all.time("com.apple.Safari") == 20 * 60 && all.time("example.B") == 0 && all.time("com.apple.Spotlight") == 0 && all.unrecorded == 600_000_000 && all.unnamed == 0)
    try require(all.sites == [.init(site: "one.invalid", time: 600_000_000), .init(site: "two.invalid", time: 120_000_000)])
    try require(all.counts["app_switch"] == 2 && moves.figures("08:00", "11:00").unrecordedActs == 4)
    let shown = QueryCommand.json(try moves.query().answer("statistics", ["since": "2026-01-05T08:00:00Z", "before": "2026-01-05T11:00:00Z"]))
    try require(shown.contains(#""acts":4"#) && !shown.contains("q=1"))

    // Each kind of act by itself. What the clipboard did is none of them, and what a program sent is no presence.
    let acts = Day(root.appendingPathComponent("Acts")), key = { (time: String, key: String, more: String) in row(time, "keyboard.shortcut", "example.A", 1, nil, #""keyboard":{"keyEquivalent":"\#(key)","modifiers":["command"]}\#(more)"#) }
    try acts.session("10:00", "11:00", inputs: ["10:00"], rows: [
        row("10:00", "window.changed", "example.A", 1, nil, ""), key("10:01", "c", ""), key("10:01", "c", ""), key("10:01", "v", ""), key("10:02", "s", ""),
        row("10:02", "keyboard.text_input", "example.A", 1, nil, #""keyboard":{"text":"hello"}"#), row("10:02", "mouse.click", "example.B", 4, nil, #""mouse":{"button":"left"}"#), row("10:02", "mouse.scroll", "example.A", 1, nil, ""),
        key("10:30", "c", #","input":{"sourceProcess":7}"#), key("10:31", "v", #","input":{"sourceProcess":7}"#)],
        clips: ["10:01", "10:15", "10:59"].map { #"{"kind":"clipboard.text","text":"secret words","foreground":"example.X","observed":{"at":"\#(Day.stamp(Day.second($0)))","tick":1},"timestamp":"2026-01-05T00:00:00Z","missed":\#($0 == "10:15" ? 2 : 0)}"# })
    all = acts.figures("10:00", "11:00")
    try require(all.counts == ["copy": 3, "paste": 1, "shortcut": 1, "typing": 1, "typed_characters": 5, "click": 1, "scroll": 1, "paste_by_programs": 1, "sent_by_programs": 2] && all.clipboard == 3 && all.missed == 2)
    try require(all.apps.first { $0.app == "example.B" }?.counts == ["click": 1] && !all.apps.contains { $0.app == "example.X" } && all.time("example.A") == 5 * 60 && all.stretches.count == 1)
    try require(acts.figures("10:02", "10:03").counts["copy"] == nil && acts.figures("10:01", "10:02").counts == ["copy": 2, "paste": 1])
    let given = QueryCommand.json(try acts.query().answer("statistics", [:]))
    try require(!given.contains("hello") && !given.contains("secret words") && given.contains(#""from":"2026-01-05T00:00:00Z""#) && given.contains(#""clipboard_changes":{"count":3,"not_read":2}"#))

    // Paused, without a permission, deleted, or no recorder at all: not known. A sleeping or locked computer: away.
    let holes = Day(root.appendingPathComponent("Holes")), touch = stride(from: 0, to: 120, by: 1).map { String(format: "%02d:%02d", 10 + $0 / 60, $0 % 60) }
    let long = try holes.session("10:00", "12:00", inputs: touch, rows: ["10:00", "10:20", "10:40", "11:05"].map { row($0, "window.changed", "example.A", 1, nil, "") },
                      system: [#"{"kind":"system.state","timestamp":"2026-01-05T11:30:00Z","state":{"locked":"yes"}}"#, #"{"kind":"system.state","timestamp":"2026-01-05T11:40:00Z","state":{"locked":"no"}}"#]) { second in
        switch second - Day.second("10:00") {
        case 600..<1200: return #""state":"paused","reasons":["user"]"#
        case 1800..<2400: return #""state":"paused","reasons":["displayAsleep"]"#
        case 3000..<3600: return #""state":"limited","routes":{"interface":"noPermission","mouse":"noPermission","applications":"recording"}"#
        case 3600..<3900: return #""state":"limited","routes":{"applications":"off"}"#
        default: return nil
        }
    }
    all = holes.figures("10:00", "12:30")
    try require(all.seconds == [90 * 60, 20 * 60, 40 * 60] && all.why() == ["600 paused_by_the_user", "600 partly_recorded interface,mouse", "300 partly_recorded applications", "1800 nothing_recorded"])
    try require(all.time("example.A") == 85 * 60 && all.unnamed == 300_000_000)
    _ = Erase.run(holes.live, Day.at("10:50") ..< Day.at("10:55"), apply: true)
    all = holes.figures("10:45", "11:00")
    try require(all.seconds == [600, 0, 300] && all.why().contains("300 nothing_recorded") && FileManager.default.fileExists(atPath: long.path))
    // One without a timer, as of versions before: what is not proven is not said to be away.
    let blind = Day(root.appendingPathComponent("Blind"))
    try blind.session("10:00", "10:30", timer: false, rows: [row("10:00", "window.changed", "example.A", 1, nil, ""), row("10:05", "mouse.click", "example.A", 1, nil, "")])
    all = blind.figures("10:00", "10:30")
    try require(all.seconds == [180, 0, 27 * 60] && all.why() == ["300 partly_recorded presence", "1320 partly_recorded presence"])
    // What was done just before counts, and what the timer tells just after.
    try require(blind.figures("10:06", "10:30").present == 120_000_000)
    let earlier = Day(root.appendingPathComponent("Earlier"))
    try earlier.session("10:00", "10:30", timer: false, rows: [row("10:09", "mouse.click", "example.A", 1, nil, "")])
    try require(earlier.figures("10:10", "10:30").present == 120_000_000)
    let touchy = Day(root.appendingPathComponent("Touchy"))
    try touchy.session("10:00", "11:00", inputs: ["10:20:30"])
    try require(touchy.figures("10:20", "10:21").seconds == [30, 30, 0])
    // Since ever is no more work than since the beginning.
    let ever = try touchy.query().answer("statistics", ["since": "0001-01-01T00:00:00Z"])
    try require((ever["at_computer"] as? [String: Any])?["present_seconds"] as? Int == 180 && (ever["gaps"] as? [String: Any])?["omitted"] as? Int == 0)

    // Until now. It grows, and its end can still change.
    let going = Day(root.appendingPathComponent("Going"))
    try going.session("10:00", "10:10:20", ends: false, inputs: ["10:00", "10:09"], rows: [row("10:00", "window.changed", "example.A", 1, nil, "")])
    all = going.figures("10:00", "23:00", now: "10:10:30")
    try require(all.span.upperBound == Limits.micros(Day.at("10:10:30")) && all.seconds == [270, 360, 0] && all.open == Limits.micros(Day.at("10:09")) && all.gaps.isEmpty)
    let later = going.figures("10:00", "23:00", now: "10:10:50")
    try require(later.present == all.present + 20_000_000 && going.figures("10:00", "10:05", now: "10:10:30").open == nil)
    let words = QueryCommand.json(try going.query(now: "10:10:30").answer("statistics", ["since": "2026-01-05T10:00:40Z"]))
    try require(words.contains(#""provisional_from":"2026-01-05T10:09:00Z""#) && words.contains(#""from":"2026-01-05T10:00:00Z""#) && words.contains(#""to":"2026-01-05T10:10:30Z""#))
    // It stopped there without a word. Half a minute later nobody knows any more.
    try require(going.figures("10:00", "11:00").why() == ["2970 nothing_recorded"] && going.figures("10:00", "11:00").open == nil)
    // Nothing is taken over from the session before.
    try going.session("12:00", "12:10", inputs: ["12:00", "12:02"], rows: [row("12:04", "window.changed", "example.B", 1, nil, "")])
    all = going.figures("12:00", "12:10")
    try require(all.time("example.A") == 0 && all.time("example.B") == 60 && all.unnamed == 240_000_000 && going.figures("10:00", "12:10").counts["app_switch"] == nil)

    // The same through every door, and what cannot be asked.
    let query = moves.query(), sent: [String: Any] = ["since": "2026-01-05T10:00:00Z", "before": "2026-01-05T11:00:00Z", "limit": 1], answer = QueryCommand.json(try query.answer("statistics", sent))
    try require(Assistant.call("mac_history_statistics", sent, path: "/nowhere", query: query).text == answer && answer.contains(#""omitted":"#))
    for wrong in [["before": "2026-01-05T11:00:00Z"], ["since": "2027-01-05T11:00:00Z"], ["app": "x"], ["limit": 0]] as [[String: Any]] { try require((try? query.answer("statistics", wrong)) == nil) }
    print("PASS presence, applications, websites and counts from made-up days: the rule, what is not known, what is not recorded, until now, and the same figures for a command and an AI")
}

/// What is kept: the same as from the records, there after they are gone,
/// deleted and made again only as the user was told.
/// Spec: processing.md 统计, 承诺和目标
/// Spec: storage.md 删除, 保留多久
/// Spec: architecture.md 承诺
/// Spec: access.md 替你管理
/// Spec: runtime.md 承诺和目标
@MainActor
func checkKept(in root: URL) async throws {
    func require(_ ok: Bool, _ line: Int = #line) throws { if !ok { print("kept statistics failed at \(line)"); throw PrivateFile.invalid } }
    let files = FileManager.default, row = Day.row
    /// 10:00 to 12:00, with a break from 10:30 to 11:00, a site, something unrecorded, and a session that ends within a quarter.
    func new(_ name: String) throws -> Day {
        let day = Day(root.appendingPathComponent(name)), touch = (0..<115).filter { !(30..<60).contains($0) }.map { String(format: "%02d:%02d:07", 10 + $0 / 60, $0 % 60) }
        try day.session("10:00", "11:55", inputs: touch, rows: [
            row("10:00", "window.changed", "example.A", 1, nil, ""), row("10:20", "window.changed", "com.apple.Safari", 2, "https://one.invalid/", ""), row("11:10", "local.front_ended", "com.apple.Safari", 2, nil, ""),
            row("11:20", "window.changed", "example.A", 1, nil, ""), row("11:31:10", "mouse.click", "example.A", 1, nil, #""mouse":{"button":"left"}"#), row("11:31:10", "mouse.click", "example.A", 1, nil, #""mouse":{"button":"left"}"#)],
            clips: [#"{"kind":"clipboard.text","text":"x","foreground":"com.apple.Passwords","observed":{"at":"2026-01-05T11:22:00.000Z","tick":1},"timestamp":"2026-01-05T11:22:00Z"}"#], scope: 3)
        return day
    }
    func keeper(_ day: Day, _ now: String) -> StatisticsKeeper { let one = StatisticsKeeper(live: day.live, folder: day.statistics); one.clock = { Day.at(now) }; return one }
    func run(_ one: StatisticsKeeper) async { one.tick(); while let task = one.task { await task.value } }
    let everything: Range<Int64> = .min / 4 ..< .max / 4
    func rows(_ day: Day) -> Int { Erase.run(day.live, Erase.everything, apply: false).rows }

    // Kept or not, whole or cut anywhere, the figures are the same. And they are there when the records are gone, which is said.
    let day = try new("Same"), cuts = [("10:00", "12:00"), ("10:07", "11:52"), ("10:16", "10:17"), ("11:09", "11:23")], before = cuts.map { day.figures($0.0, $0.1) }
    // Stop partway through the actual read, both when raw rows are
    // needed and when retained quarters and their bases can be used.
    func interrupt(extraDays: Int64 = 0) throws {
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let span = before[0].span.lowerBound..<(before[0].span.upperBound + extraDays * StatisticsStore.day)
        let now = Day.at("23:00").addingTimeInterval(Double(extraDays) * 86400)
        let complete = Statistics.report(day.live, day.statistics, span, now: now) {
            counter.withLock { $0 += 1 }
        }
        let work = counter.withLock { count in defer { count = 0 }; return count }
        try require(complete.figures.present == before[0].present)
        do {
            _ = try Statistics.report(day.live, day.statistics, span, now: now) {
                if counter.withLock({ $0 += 1; return $0 >= work / 2 }) { throw CancellationError() }
            }
            try require(false)
        } catch is CancellationError {}
        try require(counter.withLock { $0 } < work &&
                    Statistics.figures(day.live, day.statistics, span, now: now) == complete.figures)
    }
    try interrupt()
    try interrupt(extraDays: 7)
    let one = keeper(day, "11:40")
    await run(one)
    try require(try StatisticsStore(folder: day.statistics).quarters(everything).count == 6 && one.isDone(before: Limits.micros(Day.at("11:30"))) && !one.isDone(before: Limits.micros(Day.at("11:46"))))
    // One that ended a while ago is not complete before the files that it is made from are over.
    for (time, count) in [("11:52", 6), ("11:53", 7)] {
        one.clock = { Day.at(time) }
        await run(one)
        try require(try StatisticsStore(folder: day.statistics).quarters(everything).count == count)
    }
    one.clock = { Day.at("23:00") }
    await run(one)
    try require(try StatisticsStore(folder: day.statistics).quarters(everything).count == 8 && cuts.map { day.figures($0.0, $0.1) } == before)
    try interrupt()
    try require(before[0].apps.count == 2 && before[0].clipboard == 1 && before[0].unrecordedActs == 3 && before[0].unrecorded == 600_000_000 && before[0].away > 0 && !before[0].gaps.isEmpty)
    let text = try String(contentsOf: StatisticsStore(folder: day.statistics).files[0], encoding: .utf8)
    try require(text.contains(#""start":"2026-01-05T10:00:00Z""#) && text.contains(#""site":"one.invalid""#) && !text.contains("Passwords"))
    _ = Erase.run(day.live, Erase.everything, apply: true)
    let after = cuts.map { day.figures($0.0, $0.1) }
    try require(zip(after, before).allSatisfy { $0.values == $1.values } && after[0].bare == [Limits.micros(Day.at("10:00")) ..< Limits.micros(Day.at("12:00"))] && before[0].bare.isEmpty)
    try require(QueryCommand.json(try day.query().answer("statistics", ["since": "2026-01-05T10:00:00Z", "before": "2026-01-05T12:00:00Z"])).contains(#""records_changed_since""#))

    func say(_ method: String, _ sent: [String: Any], _ day: Day) async throws -> String {
        let reply = day.app.answer(method, try JSONSerialization.data(withJSONObject: sent))
        return try await Task.detached { try reply.checkedText() }.value
    }
    func sure(_ sent: [String: Any]) -> [String: Any] { sent.merging(["confirmed": true]) { $1 } }
    let every: [String: Any] = ["all": true], anew: [String: Any] = ["all": true, "by": "records"], hours: [String: Any] = ["since": "2026-01-05T10:00:00Z", "before": "2026-01-05T12:00:00Z"]

    // Another rule. What has all that it was made from goes by it once the user agrees. The rest stays and says so.
    let ruled = try new("Ruled"), two = keeper(ruled, "23:00")
    await run(two)
    _ = Erase.run(ruled.live, Day.at("10:50") ..< Day.at("11:00"), apply: true)
    _ = Erase.run(ruled.live, Day.at("11:31:08") ..< Day.at("11:31:12"), apply: true)
    // It counts what is kept, aside from the main thread.
    if case .later = ruled.app.answer("update_settings", Data(#"{"awayAfterMinutes":9}"#.utf8)) {} else { try require(false) }
    let old = ruled.figures("10:00", "12:00"), changed = try await say("update_settings", ["awayAfterMinutes": 10], ruled)
    try require(changed.contains("8 quarters of an hour of statistics") && ruled.figures("10:00", "12:00").present == old.present && ruled.figures("10:00", "12:00").others == [.init(span: Limits.micros(Day.at("10:00")) ..< Limits.micros(Day.at("12:00")), minutes: 3)])
    try require(try await say("recompute_statistics", sure(every), ruled).contains("has not been told"))
    let told = try await say("recompute_statistics", every, ruled)
    try require(told.hasPrefix("NO Nothing was changed.") && told.contains("3 quarters of an hour that go by another rule") && told.contains("10 minutes as the rule") && told.contains("5 keep their figures and their old rule") && ruled.figures("10:00", "12:00").present == old.present)
    try require(try await say("recompute_statistics", sure(every), ruled).contains(#""remadeQuarters":3"#))
    let now = ruled.figures("10:00", "12:00")
    // The seven minutes after the last touch, up to 10:39.
    try require(now.present == old.present + 420_000_000 && now.others.map(\.minutes) == [3] && now.counts == old.counts)
    let shown = QueryCommand.json(try ruled.query().answer("statistics", hours))
    try require(shown.contains(#""by_another_rule""#) && shown.contains(#""away_after_minutes":3"#))
    try require(try await say("recompute_statistics", every, ruled).contains("Nothing to do"))
    // As the records are now is another thing: with fewer of them, and without what has none left.
    _ = Erase.run(ruled.live, Day.at("10:00") ..< Day.at("10:30"), apply: true)
    let fresh = try await say("recompute_statistics", anew, ruled)
    try require(fresh.contains("2 disappear") && fresh.contains("from fewer records than before") && ruled.figures("10:00", "12:00").present == now.present)
    // As many as they were told, but not the same any more.
    _ = Erase.run(ruled.live, Day.at("11:31:55") ..< Day.at("11:32:05"), apply: true)
    try require(try await say("recompute_statistics", sure(anew), ruled).contains("has not been told") && ruled.figures("10:00", "12:00").present == now.present)
    // The same words, but for the name of the preview and the end, which is now.
    func words(_ text: String) -> String { text.replacing(#/preview [0-9A-F-]+| to [0-9T:Z-]+/#, with: "") }
    let retold = try await say("recompute_statistics", anew, ruled)
    try require(words(retold) == words(fresh) && retold != fresh)
    _ = try await say("recompute_statistics", sure(anew), ruled)
    let left = ruled.figures("10:00", "12:00")
    try require(left.others.isEmpty && left.bare.isEmpty && left.counts["click"] == nil && ruled.figures("10:00", "10:30").seconds == [0, 0, 1800] && ruled.figures("10:00", "10:30").why() == ["1800 nothing_recorded"])

    // One row about a window is gone, and no other. What was made from it is not made again without it.
    let row1 = Day(root.appendingPathComponent("Row"))
    try row1.session("10:00", "10:30", inputs: (0..<30).map { String(format: "10:%02d", $0) }, rows: [row("10:00:12", "window.changed", "example.A", 1, "https://one.invalid/", "")])
    let keeps = keeper(row1, "23:00")
    await run(keeps)
    try require(row1.app.erase(Day.at("10:00:10") ..< Day.at("10:00:14"))?.rows == 1)
    _ = try await say("update_settings", ["awayAfterMinutes": 5], row1)
    try require(row1.figures("10:00", "10:15").time("example.A") == 888 && row1.figures("10:00", "10:15").bare.count == 1)
    // The quarter after it took its window from that row, too.
    try require(try await say("recompute_statistics", every, row1).contains("2 keep their figures"))

    // Deleted ones stay away, whatever records there are, until the user has them made again.
    let part: [String: Any] = ["from": "2026-01-05T10:05:00Z", "to": "2026-01-05T10:20:00Z"], gone = try new("Gone"), three = keeper(gone, "23:00")
    await run(three)
    let whole = gone.figures("10:00", "12:00"), first = try await say("delete_statistics", part, gone)
    try require(first.contains("From 2026-01-05T10:00:00Z to 2026-01-05T10:30:00Z") && first.contains("statistics of 2 quarters") && gone.figures("10:00", "12:00") == whole)
    try require(try await say("delete_statistics", sure(part), gone).contains(#""deletedQuarters":2"#))
    try require(gone.figures("10:00", "10:30").seconds == [0, 0, 1800] && gone.figures("10:00", "10:30").why() == ["1800 statistics_deleted_by_the_user"])
    await run(keeper(gone, "23:30"))
    try Statistics.keep(gone.live, three.store, [Limits.micros(Day.at("10:00")) ..< Limits.micros(Day.at("12:00"))])
    try require(gone.figures("10:00", "10:30").seconds == [0, 0, 1800] && rows(gone) > 0)
    let back = part.merging(["by": "records"]) { $1 }
    try require(try await say("recompute_statistics", part, gone).contains("Nothing to do"))
    try require(try await say("recompute_statistics", back, gone).contains("2 that the user deleted come back"))
    _ = try await say("recompute_statistics", sure(back), gone)
    try require(gone.figures("10:00", "12:00") == whole)
    // Something else is done between looking and writing. What was looked at before is not written any more.
    let raced = try new("Raced"), racer = keeper(raced, "23:00"), all: Range<Int64> = 0 ..< Limits.micros(Day.at("23:00"))
    await run(racer)
    try Statistics.set(AwayRule(minutes: 10), raced.statistics)
    let remake = try Statistics.plan(.rule, raced.live, racer.store, all, now: Limits.micros(Day.at("23:00")))
    try Statistics.plan(.delete, raced.live, racer.store, all, now: Limits.micros(Day.at("23:00"))).carryOut(racer.store, raced.live)
    func isStale(_ plan: Statistics.Plan) -> Bool { do { try plan.carryOut(racer.store, raced.live); return false } catch { return error is StatisticsStore.Stale } }
    try require(remake.change.goes == 8 && isStale(remake) && raced.figures("10:00", "12:00").why() == ["7200 statistics_deleted_by_the_user"])
    let anew10 = try Statistics.plan(.records, raced.live, racer.store, all, now: Limits.micros(Day.at("23:00")))
    try Statistics.set(AwayRule(minutes: 12), raced.statistics)
    try require(isStale(anew10))
    let fewer = try Statistics.plan(.records, raced.live, racer.store, all, now: Limits.micros(Day.at("23:00")))
    _ = Erase.run(raced.live, Day.at("10:05") ..< Day.at("10:06"), apply: true)
    try require(isStale(fewer) && raced.figures("10:00", "12:00").present == 0)
    try Statistics.plan(.records, raced.live, racer.store, all, now: Limits.micros(Day.at("23:00"))).carryOut(racer.store, raced.live)
    try require(raced.figures("10:00", "12:00").present > 0)

    // Also what was not kept yet. What the user agreed to is not something else by then.
    let early = try new("Early")
    _ = try await say("delete_statistics", every, early)
    try early.session("13:00", "13:20", inputs: ["13:00"])
    try require(try await say("delete_statistics", sure(every), early).contains("has not been told"))
    _ = try await say("delete_statistics", every, early)
    _ = try await say("delete_statistics", sure(every), early)
    try require(early.figures("10:00", "13:30").present == 0)
    for wrong in [[:], ["all": true, "from": "2026-01-05T10:00:00Z"], ["all": true, "from": "bogus"], ["all": true, "to": "bogus"], ["from": "2026-01-05T10:00:00Z", "to": "bogus"], ["from": "2099-01-05T10:00:00Z"]] as [[String: Any]] {
        for method in ["delete_statistics", "recompute_statistics"] { try require(try await say(method, wrong, early).hasPrefix("NO Nothing was changed. Give either")) }
    }
    // Whoever asks waits as long as such a thing takes.
    try require(Assistant.tools.compactMap { $0["name"] as? String }.map { String($0.dropFirst(12)) }.filter { $0.contains("statistics") || $0.contains("summar") || $0.contains("delete") }.allSatisfy { Control.patience($0) == 300 } && Control.patience("status") == 10)

    // Records that are old enough go only once their statistics are kept, however that is done.
    let aged = try new("Aged"), same = aged.figures("10:00", "12:00"), late = Day.at("12:00").addingTimeInterval(40 * 86_400)
    aged.app.selectDaily()
    try aged.app.keep(days: 30)
    try files.createDirectory(at: aged.statistics.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("in the way".utf8).write(to: aged.statistics)
    let unreadable = aged.figures("10:00", "12:00")
    try require(unreadable.present == 0 && unreadable.gaps.count == 1 &&
                unreadable.gaps[0].why == .unreadable && unreadable.gaps[0].span == unreadable.span)
    try require((try? StatisticsStore(folder: aged.statistics).quarters(unreadable.span)) == nil)
    aged.app.expire(now: late)
    try require(rows(aged) > 0)
    try files.removeItem(at: aged.statistics)
    aged.app.expire(now: late)
    try require(rows(aged) == 0 && aged.figures("10:00", "12:00").values == same.values)
    let waiting = try new("Waiting"), four = keeper(waiting, "23:00")
    four.clock = { late }
    waiting.app.selectDaily()
    try waiting.app.keep(days: 30)
    waiting.app.keepsStatistics = four
    four.allowed = { true }
    // A file of records that cannot be read for a while is no reason to keep half of it, or to delete it.
    let events = try waiting.file("events.jsonl", of: "11-30")
    chmod(events.path, 0)
    waiting.app.expire(now: late)
    while let task = four.task { await task.value }
    waiting.app.expire(now: late)
    while let task = four.task { await task.value }
    try require(rows(waiting) > 0 && four.isStuck && waiting.figures("10:00", "12:00").unread == 1)
    chmod(events.path, 0o600)
    // What the session says about itself is no reason to wait.
    let about = try waiting.file("run.json")
    chmod(about.path, 0)
    try require(waiting.figures("10:00", "12:00").values == same.values)
    // A folder that a session was never begun in holds nothing up.
    try files.createDirectory(at: waiting.live.appendingPathComponent(UUID().uuidString), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    waiting.app.expire(now: late)
    while let task = four.task { await task.value }
    waiting.app.expire(now: late)
    try require(rows(waiting) == 0 && !four.isStuck && waiting.figures("10:00", "12:00").values == same.values && same.counts["click"] == 2)
    // One act, and nothing that says that it was recorded then.
    let bit = Day(root.appendingPathComponent("Bit"))
    try bit.session("10:00", "10:00:20", rows: [row("10:00:10", "mouse.click", "example.A", 1, nil, #""mouse":{"button":"left"}"#)])
    _ = Erase.run(bit.live, Day.at("10:00") ..< Day.at("10:00:05"), apply: true)
    bit.app.selectDaily()
    try bit.app.keep(days: 30)
    bit.app.expire(now: late)
    try require(rows(bit) == 0 && bit.figures("10:00", "10:15").counts["click"] == 1)
    // Each kind of row by itself says that there is something.
    for (index, (acts, clips)) in [([row("10:00:10", "mouse.click", "example.A", 1, nil, #""mouse":{"button":"left"}"#)], [String]()), ([], [#"{"kind":"clipboard.text","text":"x","observed":{"at":"2026-01-05T10:00:10.000Z","tick":1},"timestamp":"2026-01-05T10:00:10Z"}"#])].enumerated() {
        let only = Day(root.appendingPathComponent("Only \(index)"))
        try only.session("10:00", "10:00:20", ends: false, timer: false, rows: acts, clips: clips)
        try PrivateFile.replace(only.file("health.jsonl"), with: Data())
        try require(Statistics.recorded(only.live, everything) == [Limits.micros(Day.at("10:00")) ..< Limits.micros(Day.at("10:15"))])
    }

    // A day that cannot be read is said to be so. Nothing is written over it, and the others are there.
    let torn = try new("Torn"), five = keeper(torn, "23:00")
    await run(five)
    let file = five.store.files[0], good = try Data(contentsOf: file)
    chmod(file.path, 0)
    try require(torn.figures("10:00", "12:00").why() == ["7200 stored_statistics_unreadable"])
    let again = keeper(torn, "23:00")
    await run(again)
    chmod(file.path, 0o600)
    try require(again.isStuck && again.through == nil && torn.figures("10:00", "12:00") == same)
    // A line that says its time and no more is unreadable then, whatever it was. A line that does not even say that can be about any time of the day.
    func damage(_ change: (String) -> String) throws { try PrivateFile.replace(file, with: Data(String(decoding: good, as: UTF8.self).split(separator: "\n").enumerated().map { $0 == 1 ? change(String($1)) : String($1) }.joined(separator: "\n").utf8 + [10])) }
    for key in ["since", "files", "rows", "counts"] {
        try damage { $0.replacingOccurrences(of: "\"\(key)\":", with: "\"missing\":") }
        try require(torn.figures("10:15", "10:30").why() == ["900 stored_statistics_unreadable"])
    }
    await run(keeper(torn, "23:00"))
    try require(torn.figures("10:15", "10:30").why() == ["900 stored_statistics_unreadable"] && torn.figures("10:30", "12:00").values == Statistics.figures(torn.live, root, Statistics.whole(Day.at("10:30"), Day.at("12:00"), now: Day.at("23:00"))!, now: Day.at("23:00")).values)
    _ = Erase.run(torn.live, Erase.everything, apply: true)
    try require(try await say("delete_statistics", every, torn).contains("statistics of 8 quarters"))
    _ = try await say("delete_statistics", sure(every), torn)
    try require(try !String(contentsOf: file, encoding: .utf8).contains("example.A"))
    let lost = try new("Lost"), six = keeper(lost, "23:00")
    await run(six)
    _ = try await say("delete_statistics", part, lost)
    _ = try await say("delete_statistics", sure(part), lost)
    let place = six.store.files[0], marks = try String(contentsOf: place, encoding: .utf8)
    try PrivateFile.replace(place, with: Data(marks.replacingOccurrences(of: #""start":"2026-01-05T10:15:00Z""#, with: #""start":"?""#).utf8))
    let seven = keeper(lost, "23:00")
    await run(seven)
    try require(lost.figures("10:15", "10:30").why() == ["900 stored_statistics_unreadable"] && (try String(contentsOf: place, encoding: .utf8)).contains(#""start":"?""#))
    let some: [String: Any] = ["from": "2026-01-05T11:00:00Z", "to": "2026-01-05T11:15:00Z"]
    try require(try await say("delete_statistics", some, lost).contains("On 1 days there is a damaged line"))
    try require(try await say("delete_statistics", ["from": "2026-01-05T00:00:00Z", "to": "2026-01-05T11:15:00Z"], lost).contains("On 1 days there is a damaged line"))
    _ = try await say("delete_statistics", some, lost)
    try require(try await say("delete_statistics", sure(some), lost).contains(#""deletedQuarters":1"#) && String(contentsOf: place, encoding: .utf8).contains(#""start":"?""#))
    _ = try await say("delete_statistics", every, lost)
    _ = try await say("delete_statistics", sure(every), lost)
    try require(try !String(contentsOf: place, encoding: .utf8).contains(#""start":"?""#))

    // What was told is not so any more once some of the records are gone. Then nothing is written.
    let seen = try new("Window"), hour = Limits.micros(Day.at("10:00")) ..< Limits.micros(Day.at("10:30")), seenStore = StatisticsStore(folder: seen.statistics)
    await run(keeper(seen, "23:00"))
    try Statistics.set(AwayRule(minutes: 7), seen.statistics)
    func plan() throws -> Statistics.Plan { try Statistics.plan(.rule, seen.live, seenStore, hour, now: Limits.micros(Day.at("23:00"))) }
    let agreed = try plan(), stay = seen.figures("10:00", "10:30")
    try require(agreed.change.goes == 2 && agreed.change.minutes == 7)
    _ = seen.app.erase(Day.at("10:20") ..< Day.at("10:21"))
    try require((try? agreed.carryOut(seenStore, seen.live)) == nil && seen.figures("10:00", "10:30").values == stay.values)
    let renewed = try plan()
    try require(renewed.change.goes == 1 && renewed.change.stays == 1)
    try renewed.carryOut(seenStore, seen.live)
    try require(seen.figures("10:00", "10:30").others.map(\.minutes) == [3])
    // The command itself, in a process of its own, with the time as somebody types it.
    try files.copyItem(at: seen.statistics, to: seen.place.appendingPathComponent("Statistics"))
    let typed = Tool.run(Bundle.main.executablePath!, ["--query", "--in", seen.place.path, "statistics", "--since", "2026-01-05T10:00:00Z", "--before", "2026-01-05T10:30:00Z"])
    try require(typed.status == 0 && ((Records.row(Data(typed.text.utf8))?["at_computer"] as? [String: Any])?["present_seconds"] as? Int).map(Int64.init) == seen.figures("10:00", "10:30").present / 1_000_000)
    print("PASS statistics are kept, outlive the records, go by the rule they say, are deleted and made again only as told, and come before records expire")
}

/// What went wrong once, each by the figures that came of it.
/// Spec: processing.md 统计, 承诺和目标
/// Spec: architecture.md 承诺
/// Spec: privacy.md 承诺和目标
@MainActor
func checkFigures(in root: URL) async throws {
    func require(_ ok: Bool, _ line: Int = #line) throws { if !ok { print("figures failed at \(line)"); throw PrivateFile.invalid } }
    let row = Day.row
    func new(_ name: String) -> Day { Day(root.appendingPathComponent(name)) }
    func minutes(_ from: Int, _ to: Int) -> [String] { (from..<to).map { String(format: "%02d:%02d", $0 / 60, $0 % 60) } }
    /// Cut anywhere, kept or not: the pieces are the whole.
    func same(_ day: Day, _ from: String, _ to: String, _ cuts: [String], _ line: Int = #line) throws {
        let whole = day.figures(from, to), edges = [from] + cuts + [to], parts = zip(edges, edges.dropFirst()).map { day.figures($0, $1) }
        // Every chart column, including an application or site crossing
        // its edge, must match a separately issued statistics query.
        let report = Statistics.report(day.live, day.statistics, whole.span, now: Day.at("23:00"), check: {})
        let period = StatPeriod(report.figures, shown: report.shown)
        for (start, part) in zip(edges, parts) {
            let span = Day.at(start)..<Limits.date(part.span.upperBound)
            try require(period.duration(span) == Int((Double(part.present) / 1_000_000).rounded()), line)
            try require(period.unavailable(span) == (part.unknown > 0 && part.present == 0 && part.away == 0), line)
            for row in period.apps + period.sites {
                let time = row.site ? part.sites.first(where: { $0.site == row.id })?.time : part.apps.first(where: { $0.app == row.id })?.time
                try require(period.duration(span, focus: row) == Int((Double(time ?? 0) / 1_000_000).rounded()), line)
            }
        }
        for name in Set(whole.counts.keys) { try require(parts.reduce(0) { $0 + ($1.counts[name] ?? 0) } == whole.counts[name], line) }
        for app in whole.apps { try require(parts.reduce(0) { $0 + $1.time(app.app) * 1 } == whole.time(app.app), line) }
        for site in whole.sites { try require(parts.reduce(0) { $0 + ($1.sites.first { $0.site == site.site }?.time ?? 0) } == site.time, line) }
        try require(parts.reduce(0) { $0 + $1.present } == whole.present && parts.reduce(0) { $0 + $1.away } == whole.away, line)
    }

    // A lock that the session never saw the end of is over with that session.
    let lock = new("Lock")
    try lock.session("09:30", "09:50", inputs: minutes(570, 590), system: ["09:45", "09:47"].map { #"{"kind":"system.state","timestamp":"2026-01-05T\#($0):00Z","state":{"locked":"yes"}}"# })
    try lock.session("10:00", "10:15", inputs: minutes(600, 615), system: [#"{"kind":"system.state","timestamp":"2026-01-05T10:00:00Z","state":{"locked":"unknown"}}"#])
    try require(lock.figures("10:00", "10:15").seconds == [900, 0, 0] && lock.figures("09:30", "10:15").seconds == [900 + 900, 300, 600])

    // A session that begins right after another takes nothing over from it.
    let next = new("Next")
    try next.session("10:00", "10:05", ends: false, inputs: minutes(600, 605), rows: [row("10:00", "window.changed", "example.A", 1, nil, "")])
    try next.session("10:05", "10:10", inputs: minutes(605, 610), rows: [row("10:07", "window.changed", "example.B", 2, nil, "")])
    let joined = next.figures("10:00", "10:10")
    try require(joined.time("example.A") == 300 && joined.time("example.B") == 180 && joined.unnamed == 120_000_000 && joined.counts["app_switch"] == nil)

    // Hands that could not be seen are not away.
    let blind = new("Blind")
    try blind.session("10:00", "10:30", inputs: ["10:00"], beat: { _ in #""state":"limited","routes":{"interface":"noPermission","mouse":"noPermission","shortcuts":"noPermission","typing":"noPermission","applications":"recording"}"# })
    try require(blind.figures("10:00", "10:30").seconds == [180, 0, 1620] && blind.figures("10:00", "10:30").why() == ["1800 partly_recorded interface,mouse,shortcuts,typing"])

    // A pause of a few seconds, and a deletion between two words of the recorder.
    let brief = new("Brief")
    try brief.session("10:00", "10:15", inputs: minutes(600, 615), rows: [row("10:00", "window.changed", "example.A", 1, "https://one.invalid/", ""), row("10:11:10", "window.changed", "example.B", 2, nil, "")])
    let health = try brief.file("health.jsonl")
    var beats = try String(contentsOf: health, encoding: .utf8).split(separator: "\n").map(String.init)
    beats += [#"{"updatedAt":"2026-01-05T10:12:35Z","state":"running","routes":{"applications":"recording"}}"#, #"{"updatedAt":"2026-01-05T10:12:30Z","state":"paused","reasons":["user"]}"#]
    beats.removeAll { $0.contains("10:12:30Z") && $0.contains("running") }
    // By their time, which is at the same place in each but for what stands before it.
    func when(_ line: String) -> String { String(line.components(separatedBy: #""updatedAt":""#).last!.prefix(20)) }
    beats.sort { when($0) < when($1) }
    try PrivateFile.replace(health, with: Data((beats.joined(separator: "\n") + "\n").utf8))
    try require(brief.figures("10:00", "10:15").why() == ["5 paused_by_the_user"] && brief.figures("10:00", "10:15").seconds == [895, 0, 5])
    // The word that another window came is deleted with it. Nobody knows what was in front from then on.
    try require(brief.app.erase(Day.at("10:11:08") ..< Day.at("10:11:12"))?.left == [])
    let cut = brief.figures("10:00", "10:15")
    try require(cut.why() == ["4 records_deleted", "5 paused_by_the_user"] && cut.time("example.A") == 668 && cut.time("example.B") == 0 && cut.sites.first?.time == 668_000_000 && cut.unnamed == 223_000_000)
    // Another deletion does not make the first one forgotten.
    _ = brief.app.erase(Day.at("10:04:58") ..< Day.at("10:05:02"))
    try require(Erased.read(brief.live) == [Limits.micros(Day.at("10:04:58")) ..< Limits.micros(Day.at("10:05:02")), Limits.micros(Day.at("10:11:08")) ..< Limits.micros(Day.at("10:11:12"))])

    // What came before decides nothing but by what it says, wherever the time begins.
    let edges = new("Edges")
    try edges.session("09:30", "10:45", inputs: minutes(570, 645), rows: [
        row("09:40", "window.changed", "example.A", 1, "https://one.invalid/", ""), row("09:59", "local.interface_snapshot", "example.A", 1, nil, ""), row("10:00", "window.changed", "example.B", 2, nil, ""),
        row("10:15", "window.changed", "example.C", 3, nil, ""), row("10:20", "app.deactivated", "example.C", 3, nil, ""), row("10:20", "app.activated", "example.D", 4, nil, ""),
        row("10:25", "local.front_ended", "example.D", 4, nil, ""), row("10:30", "window.changed", "example.D", 4, nil, ""), row("10:33", "keyboard.shortcut", "example.D", 4, "https://two.invalid/", #""keyboard":{"keyEquivalent":"a","modifiers":["command"]}"#)])
    try same(edges, "09:30", "10:45", ["10:00", "10:07", "10:15", "10:20", "10:31", "10:40"])
    let whole = edges.figures("09:30", "10:45")
    // One switch is one, however it was written, and away and back is none.
    try require(whole.counts["app_switch"] == 3 && edges.figures("10:20", "10:21").counts["app_switch"] == 1 && edges.figures("10:24", "10:31").counts["app_switch"] == nil && whole.sites.map(\.time) == [1_140_000_000, 720_000_000])
    let store = StatisticsStore(folder: edges.statistics), from = Limits.micros(Day.at("09:45"))
    try Statistics.keep(edges.live, store, [from ..< from + 3 * StatisticsStore.quarter])
    try require(edges.figures("10:00", "10:20").counts["app_switch"] == 2)
    try same(edges, "09:30", "10:45", ["10:00", "10:07", "10:15", "10:20", "10:31", "10:40"])

    // After a break nothing rests on what was before it.
    let rests = new("Rests")
    try rests.session("10:00", "10:30", inputs: minutes(600, 630), rows: [row("10:00:10", "window.changed", "example.A", 1, nil, ""), row("10:20", "window.changed", "example.A", 1, nil, "")], beat: { (Day.second("10:11")..<Day.second("10:14")).contains($0) ? #""state":"paused","reasons":["user"]"# : nil })
    let both = try Statistics.quarters(rests.live, Limits.micros(Day.at("10:00")) ..< Limits.micros(Day.at("10:30")), rule: AwayRule())
    try require(Statistics.whole(both, rests.live).count == 2)
    _ = rests.app.erase(Day.at("10:00:05") ..< Day.at("10:00:15"))
    try require(Statistics.whole(both, rests.live) == [Limits.micros(Day.at("10:15"))])

    // How much went to what is not recorded lies between two readings, and is lost with one of them.
    let count = new("Count")
    try count.session("10:00", "10:30", inputs: ["10:00"], beat: { _ in nil }, scope: 1)
    let words = try count.file("health.jsonl")
    let lines = try String(contentsOf: words, encoding: .utf8).split(separator: "\n").map { line in let at = String(line.dropFirst(25).prefix(8)); return line.replacingOccurrences(of: #""outOfScope":\#(at > "10:01:00" ? 1 : 0)"#, with: #""outOfScope":\#(at >= "10:15:00" ? 1 : 0)"#) }
    try PrivateFile.replace(words, with: Data((lines.joined(separator: "\n") + "\n").utf8))
    try require(count.figures("10:00", "10:15").unrecordedActs == 1 && count.figures("10:15", "10:30").unrecordedActs == 0)
    _ = count.app.erase(Day.at("10:13") ..< Day.at("10:16"))
    try require(count.figures("10:00", "10:30").unrecordedActs == 0)

    // A long drag is in a file that began much later.
    let drag = new("Drag")
    try drag.session("10:00", "10:45", inputs: ["10:00"], rows: [row("10:30", "mouse.scroll", "example.A", 1, nil, "")])
    let segment = try drag.file("events.jsonl")
    try PrivateFile.replace(segment, with: Data((#"{"id":1,"kind":"mouse.drag","app":{"bundleIdentifier":"example.A"},"observed":{"at":"2026-01-05T10:14:00.000Z","tick":0,"until":960000000},"timestamp":"2026-01-05T10:30:00Z","mouse":{"button":"left"}}"# + "\n").utf8))
    try require(drag.figures("10:00", "10:15").counts["drag"] == 1 && drag.figures("10:00", "10:45").counts["drag"] == 1 && drag.figures("10:15", "10:45").counts["drag"] == nil)

    // Looking through a long time piles nothing up on the way. The system does not get such memory back.
    let much = new("Much")
    try much.session("00:00", "23:30", inputs: ["10:00"])
    func used() -> Int { var now = malloc_statistics_t(); malloc_zone_statistics(nil, &now); return now.size_in_use }
    let grown = autoreleasepool { () -> Int in
        let before = used()
        for _ in 0..<5 { _ = Statistics.recorded(much.live, 0 ..< Limits.micros(Day.at("23:30"))) }
        return used() - before
    }
    try require(grown < 4_000_000)

    // A minute that is only just over can still change, and says so. Then something is added.
    let just = new("Just")
    let folder = try just.session("10:00", "10:05", ends: false, inputs: ["10:00"]), asked: [String: Any] = ["since": "2026-01-05T10:00:00Z", "before": "2026-01-05T10:05:00Z"]
    let unsure = just.figures("10:00", "10:05", now: "10:05:05")
    try require(unsure.open == Limits.micros(Day.at("10:04")) && QueryCommand.json(try just.query(now: "10:05:05").answer("statistics", asked)).contains(#""provisional_from":"2026-01-05T10:04:00Z""#))
    let timer = folder.appendingPathComponent("system.jsonl")
    try PrivateFile.replace(timer, with: Data(contentsOf: timer) + Data(#"{"kind":"system.idle","timestamp":"2026-01-05T10:05:10Z","observed":{"at":"2026-01-05T10:05:10.000Z","tick":1},"idle":{"hid":{"any":45}}}"#.utf8 + [10]))
    let sure = just.figures("10:00", "10:05", now: "10:05:10")
    try require(sure.present == unsure.present + 35_000_000 && sure.away == unsure.away - 35_000_000 && just.figures("10:00", "10:05", now: "10:20").open == nil)

    // Nothing is written while the Mac sleeps. With a word before and after it, that was time away. Without the second nobody knows.
    let sleep = new("Sleep")
    try sleep.session("10:00", "10:30", inputs: minutes(600, 605) + minutes(615, 630), asleep: Day.second("10:05:30")...Day.second("10:14:30"))
    try require(sleep.figures("10:00", "10:30").away >= 540_000_000 && sleep.figures("10:07", "10:10").seconds == [0, 180, 0])
    try require(Coverage.spans(sleep.live, Limits.micros(Day.at("10:08")) ..< Limits.micros(Day.at("10:10"))).map(\.state) == [.resting])
    let died = new("Died")
    try died.session("10:00", "10:05", ends: false, inputs: minutes(600, 605), beat: { $0 == Day.second("10:04:30") ? #""state":"paused","reasons":["asleep"]"# : nil })
    try require(died.figures("10:05", "10:30").seconds == [0, 0, 1500])

    // An address that shows a credential once it is decoded. Neither an answer nor a file has it.
    let secret = "sk-" + String(repeating: "a", count: 24), page = new("Page")
    try page.session("10:00", "10:15", inputs: minutes(600, 615), rows: [row("10:00", "window.changed", "com.apple.Safari", 1, "https://%73k-\(secret.dropFirst(3)).invalid/doc", "")])
    let keeper = StatisticsKeeper(live: page.live, folder: page.statistics)
    keeper.clock = { Day.at("23:00") }
    keeper.tick()
    while let task = keeper.task { await task.value }
    let stored = try String(contentsOf: keeper.store.files[0], encoding: .utf8)
    try require(!stored.contains(secret) && stored.contains(#""site":""#) && !QueryCommand.json(try page.query().answer("statistics", ["since": "2026-01-05T10:00:00Z"])).contains(secret))
    // Not whole minutes: the answer says what was counted.
    let odd = try page.query().answer("statistics", ["since": "2026-01-05T10:00:20Z", "before": "2026-01-05T10:00:40Z"])
    try require(odd["seconds"] as? Int == 60 && (odd["from"] as? String) == "2026-01-05T10:00:00Z" && odd["whole_minutes"] != nil)
    print("PASS nobody is said to be away for a lock that is over or hands that were not seen, holes are told, and a time gives the same figures however it is cut")
}

private extension Control.Reply {
    var isRefused: Bool { if case .failed = self { return true } else { return false } }
}

/// A screen that changes by itself while nobody is there is no reason for a
/// summary. The records of it stay.
/// Spec: processing.md 摘要, 什么时候写
@MainActor
func checkAway(in root: URL) throws {
    func require(_ ok: Bool, _ line: Int = #line) throws { if !ok { print("away failed at \(line)"); throw PrivateFile.invalid } }
    let files = FileManager.default, quarters = stride(from: 0, to: 120, by: 15).map { String(format: "%02d:%02d", 9 + $0 / 60, $0 % 60) }
    let changes = quarters.map { Day.row(String($0.dropLast()) + "5", "local.interface_snapshot") }
    func due(_ day: Day, asked: Bool = false, _ activity: SummaryActivity = SummaryActivity()) -> [String] {
        let notes = day.place.appendingPathComponent("Mac History/Data.noindex/Memory/resources"), now = Day.at("12:00")
        let found = asked ? Summaries.missing(Day.at("08:00"), Day.at("11:00"), live: day.live, resources: notes, spans: [], leftOut: [], now: now, activity: activity).short
            : Summaries.due(live: day.live, resources: notes, spans: [SummarySpan(from: Day.at("08:00"))], now: now, activity: activity).short
        return found.map { String(Limits.text(Limits.micros($0), .gmt).dropFirst(11).prefix(5)) }
    }
    // Somebody was there until 9:08, and for a moment at 10:20.
    let day = Day(root.appendingPathComponent("Away"))
    try day.session("09:00", "11:00", inputs: ["09:00", "09:05", "10:20"], rows: changes)
    let activity = SummaryActivity()
    try require(due(day, asked: false, activity) == ["09:00", "10:15"] && due(day, asked: true) == ["09:00", "10:15"])
    // One that is named by itself is still written from what there is.
    try require(try Summaries.job(.short, Day.at("09:30") ..< Day.at("09:45"), live: day.live, resources: root) != nil)
    // The rule is the one of the statistics, also where they were kept with another.
    try files.createDirectory(at: day.statistics, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try Statistics.set(AwayRule(minutes: 30), day.statistics)
    try require(due(day) == ["09:00", "09:15", "09:30", "10:15", "10:30", "10:45"])
    try Statistics.set(AwayRule(minutes: 3), day.statistics)
    try Statistics.keep(day.live, StatisticsStore(folder: day.statistics), [Limits.micros(Day.at("09:00")) ..< Limits.micros(Day.at("11:00"))])
    try Statistics.set(AwayRule(minutes: 60), day.statistics)
    try require(due(day) == ["09:00", "10:15"] && due(day, asked: false, activity) == ["09:00", "10:15"])
    // Where nothing says whether somebody was there, that is no absence.
    let blind = Day(root.appendingPathComponent("Blind"))
    try blind.session("09:00", "11:00", timer: false, rows: changes)
    try require(due(blind) == quarters)
    // A clipboard that a program fills while nobody is there is no reason either.
    let filled = Day(root.appendingPathComponent("Filled"))
    try filled.session("09:00", "11:00", inputs: ["09:00"], clips: ["09:01", "10:05"].map { #"{"kind":"clipboard.text","text":"a","observed":{"at":"\#(Day.stamp(Day.second($0)))","tick":1},"timestamp":"2026-01-05T00:00:00Z"}"# })
    try require(due(filled) == ["09:00"])
    print("PASS no summary of a time in which nobody was there, by the rule of the statistics")
}

/// Figures from before pastes of programs were told apart are made once more,
/// where the records are there, and by the rule that they had.
/// Mechanism: the count that goes with the version that keeps it.
@MainActor
func checkRecount(in root: URL) async throws {
    func require(_ ok: Bool, _ line: Int = #line) throws { if !ok { print("recount failed at \(line)"); throw PrivateFile.invalid } }
    let paste = { (time: String, program: Int) in Day.row(time, "keyboard.shortcut", "example.A", window: 1, url: nil, #""keyboard":{"keyEquivalent":"v","modifiers":["command"]},"input":{"sourceProcess":\#(program)}"#) }
    let day = Day(root.appendingPathComponent("Recount")), span = Limits.micros(Day.at("10:00")) ..< Limits.micros(Day.at("11:00"))
    try day.session("10:00", "10:55", inputs: ["10:00"], rows: [Day.row("10:00", "window.changed"), paste("10:01", 0), paste("10:02", 7), paste("10:03", 7)])
    let store = StatisticsStore(folder: day.statistics)
    try Statistics.keep(day.live, store, [span])
    // As the version before would have kept it, with another rule than the one of now.
    let old = try store.quarters(span).map { one -> StatisticsStore.Quarter in
        guard var line = one.line else { return one }
        for (act, count) in line.acts where act.name == Statistics.pasted { line.acts[act] = nil; line.acts[.init(minute: act.minute, app: act.app, name: "paste"), default: 0] += count }
        return .init(start: one.start, minutes: one.minutes, state: .kept(line), basis: one.basis, counting: 1)
    }
    try store.put(old)
    try Statistics.set(AwayRule(minutes: 9), day.statistics)
    try require(day.figures("10:00", "11:00").counts["paste"] == 3)
    let quarter = span.lowerBound ..< span.lowerBound + StatisticsStore.quarter, first = old.filter { $0.start == span.lowerBound }
    func carry(_ action: Statistics.Action) throws { try Statistics.plan(action, day.live, store, quarter, now: span.upperBound + StatisticsStore.quarter).carryOut(store, day.live) }
    // What the user deletes while it is being counted stays deleted.
    try Statistics.recount(day.live, store) { try carry(.delete) }
    try require(try store.quarters(quarter).map(\.state) == [.deleted])
    try Statistics.recount(day.live, store)
    try require(try store.quarters(quarter).map(\.state) == [.deleted])
    // One that is made by another rule meanwhile keeps that one, and one that is gone does not come back.
    try store.put(first)
    try Statistics.recount(day.live, store) { try carry(.rule) }
    try require(try store.quarters(quarter).map(\.minutes) == [9])
    try store.put(first)
    try Statistics.recount(day.live, store) { try store.put([], gone: [span.lowerBound]) }
    try require(try store.quarters(quarter).isEmpty)
    // By itself after an update. What cannot be read is tried again.
    try store.put(first)
    try day.session("13:00", "13:30", inputs: ["13:00"], rows: [Day.row("13:00", "window.changed")])
    let keeper = StatisticsKeeper(live: day.live, folder: day.statistics)
    func tick(_ time: String) async { keeper.clock = { Day.at(time) }; keeper.tick(); await keeper.task?.value }
    let segments = try FileManager.default.subpathsOfDirectory(atPath: day.live.path).filter { $0.hasSuffix("10-00-00Z/events.jsonl") }.map { day.live.appendingPathComponent($0) }
    chmod(segments[0].path, 0)
    await tick("14:00")
    try require(!keeper.isRecounted && store.quarters(quarter) == first)
    chmod(segments[0].path, 0o600)
    await tick("14:20")
    try require(keeper.isRecounted && !keeper.isStuck)
    let counts = day.figures("10:00", "11:00").counts
    try require(counts["paste"] == 1 && counts[Statistics.pasted] == 2 && counts[Statistics.posted] == 2)
    try require(try store.quarters(span).allSatisfy { $0.minutes == 3 } && store.quarters(quarter).map(\.counting) == [2])
    // Another start changes nothing.
    let done = try store.quarters(span), again = StatisticsKeeper(live: day.live, folder: day.statistics)
    again.clock = { Day.at("14:40") }
    again.tick()
    await again.task?.value
    try require(again.isRecounted && store.quarters(span) == done)
    print("PASS a paste of a program is none of the user, in what was kept before as well")
}
