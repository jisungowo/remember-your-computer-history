import AppKit
import Foundation
import RecorderCapture
import Darwin

enum DailyScope {
    static let bundle = "mvp.daily"
    /// run.json value for a session that is not limited to a list.
    static let every = ["*"]
    /// Password managers start out excluded. The user can change this list.
    static let protected = [
        "com.apple.Passwords": "密码", "com.apple.keychainaccess": "钥匙串访问",
        "com.1password.1password": "1Password", "com.agilebits.onepassword7": "1Password 7",
        "com.bitwarden.desktop": "Bitwarden", "org.keepassxc.keepassxc": "KeePassXC",
        "com.lastpass.LastPass": "LastPass", "me.proton.pass.electron": "Proton Pass"
    ]
    /// System sign-in surfaces, never recorded.
    static let system: Set<String> = ["com.apple.loginwindow", "com.apple.SecurityAgent",
                                      "com.apple.LocalAuthentication.UIAgent"]

    @MainActor
    static func name(_ bundle: String) -> String {
        if let known = protected[bundle] { return known }
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first?.localizedName {
            return running
        }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) else { return bundle }
        return FileManager.default.displayName(atPath: url.path)
    }
}

@MainActor
final class DailyStatus {
    let folder: URL
    var needsAccessibility = false
    /// Cumulative capture outcomes of this session. Counts only: never a
    /// position, key, title or application.
    var capture: [String: Int] = [:]
    private var heartbeat: Date?
    private var state = ""
    private var suspended = true
    private var epoch = 0
    private var lastChange: Int?
    /// The last change that has a row. Every one after it is still to be
    /// written, or to be counted by the row that follows.
    private(set) var written: Int?
    /// The same at the end, for the session that follows.
    private(set) var handedOver: Int?
    /// A row that could not be written, and when to try again.
    private var waiting: (row: Data, change: Int, next: Date)?
    private var lastFailure: Date?
    private var reading = false
    private var preparing: Clipboard.Preparation?
    private(set) var clips = 0
    private(set) var clipError = false
    private(set) var systemError = false
    /// Why recording is paused, and what each route does. Part of the health
    /// record, so that one word does not have to cover everything.
    var reasons: [String] = []
    var routes: [String: String] = [:]
    /// Set by a pause of the user, until recording starts again. Stopping and
    /// updating come in between and say nothing about the computer either.
    var quiet = false
    private(set) var system = SystemState()
    var source = SystemState.Source()
    private var lastIdle: Date?
    static let idleInterval = 60.0
    private var detailWritten = ""
    private(set) var healthError = false
    init(_ folder: URL) { self.folder = folder }

    func write(_ next: String, force: Bool = false) {
        let now = Date()
        let reasons = quiet ? ["user"] : reasons
        let detail = reasons.joined(separator: ",") + routes.sorted { $0.key < $1.key }.map { " \($0.key)=\($0.value)" }.joined() + (quiet ? "" : system.summary)
        guard force || next != state || detail != detailWritten || abs(now.timeIntervalSince(heartbeat ?? .distantPast)) >= 30 else { return }
        if !force, let t = lastFailure, now.timeIntervalSince(t) < 10 { return }
        var payload: [String:Any] = ["state":next,"pid":getpid(),"needsAccessibility":needsAccessibility,
            "updatedAt":ISO8601DateFormatter().string(from: now),"clips":clips,"clipError":clipError,
            "capture":capture,"reasons":reasons,"routes":routes]
        if !quiet { payload["system"] = system.json }
        do {
            let data = try JSONSerialization.data(withJSONObject: payload)
            try PrivateFile.replace(folder.appendingPathComponent("health.json"), with: data)
            try append(data, file: "health.jsonl")
            lastFailure = nil
            state = next
            detailWritten = detail
            heartbeat = now
            healthError = false
        } catch { healthError = true; lastFailure = now }
    }

    func suspend(_ label: String) {
        finishClipboard()
        if waiting != nil { put(nil, at: .distantFuture) }
        if !suspended { handedOver = written }
        suspended = true
        epoch &+= 1
        lastChange = nil
        written = nil
        waiting = nil
        write(label, force: true)
    }

    /// `change` is the last one that the session before this one has seen, if
    /// the clipboard was recorded until now.
    func begin(after change: Int? = nil) {
        finishClipboard()
        epoch &+= 1
        suspended = false
        lastChange = change
        written = change
        // What was announced during the user's pause was not listened to, so
        // the last word from before it may be out of date.
        if quiet { system = SystemState() }
        quiet = false
        reasons = []
        system.read(source)
        write("running", force: true)
        note("system.state", ["state": system.json])
        sampleIdle(force: true)
    }

    /// A change of the computer's state. Not while the user has paused.
    func hear(_ notification: Notification.Name) {
        guard !quiet, let name = system.hear(notification) else { return }
        note("system.state", ["state": system.json, "change": name.rawValue, "announcement": notification.rawValue])
    }

    /// The timers of the system, as they stand. Whether anybody was there is
    /// not for the recorder to say.
    func sampleIdle(force: Bool = false, at now: Date = Date()) {
        guard !suspended, force || now.timeIntervalSince(lastIdle ?? .distantPast) >= Self.idleInterval else { return }
        lastIdle = now
        let (values, failed) = SystemState.idle(source)
        note("system.idle", ["idle": values], missing: failed == 0 ? [] : [MissingPart("idle", .readFailed, count: failed)])
        let before = system
        system.read(source)
        if system != before { note("system.state", ["state": system.json]) }
    }

    private func note(_ kind: String, _ body: [String: Any], missing: [MissingPart] = []) {
        let now = Moment.now
        var facts = RecordFacts(.system, now), row = body
        facts.missing = missing
        row.merge(facts.fields.mapValues(\.plain)) { own, _ in own }
        row["kind"] = kind
        row["timestamp"] = ISO8601DateFormatter().string(from: now.date)
        do {
            try append(JSONSerialization.data(withJSONObject: row, options: .sortedKeys), file: "system.jsonl")
            systemError = false
        } catch { systemError = true }
    }

    /// The clipboard stands on its own. It is read whatever is in front, and
    /// that application is named even if it is not recorded.
    func sampleClipboard() {
        observe(.general, foreground: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
    }

    func observe(_ board: NSPasteboard, foreground: String?, at now: Date = Date()) {
        guard !suspended && !reading else { return }
        let count = board.changeCount
        // What was there when recording began is not a change.
        guard let previous = lastChange else { (lastChange, written) = (count, count); return }
        guard count != previous else {
            if preparing == nil && waiting != nil { put(nil, at: now) }
            return
        }
        let revision = epoch
        reading = true
        defer { reading = false }
        let seen = Moment(now), contents = Clipboard.read(board)
        // Overwritten while it was read. The next row counts it as missed.
        guard !suspended, epoch == revision, board.changeCount == count else { return }
        // Capture the next change first. Commit the prior one before deciding
        // what was missed. Never build up a queue of unmasked text.
        finishClipboard()
        lastChange = count
        let change = Clipboard.Change(contents: contents, foreground: foreground, seen: seen,
                                      count: count, done: written ?? previous)
        if change.largeText {
            let pending = Clipboard.Preparation(change)
            preparing = pending
            pending.whenReady { [weak self, weak pending] in
                guard let self, let pending, self.preparing === pending else { return }
                self.finishClipboard()
            }
        } else {
            commit(change.encoded(), count: count, at: now)
        }
    }

    func finishClipboard() {
        guard let pending = preparing else { return }
        preparing = nil
        commit(pending.collect(), count: pending.count, at: pending.date)
    }

    /// The normal retry can be ten seconds away. A preview cannot omit
    /// a copy that might be written when the active session is closed.
    func readyForDeletion(_ span: Range<Date>) -> Bool {
        finishClipboard()
        guard let pending = waiting, Seen(pending.row)?.meets(Limits(span)) != false else { return true }
        put((pending.row, pending.change), at: Date())
        return waiting == nil
    }

    private func commit(_ data: Data?, count: Int, at now: Date) {
        guard let data else { clipError = true; return }
        put((data, count), at: now)
    }

    /// Writes this row, or the one that is still waiting. A newer change takes
    /// the place of a waiting one and counts it as missed.
    private func put(_ new: (row: Data, change: Int)?, at now: Date) {
        if let waiting, new == nil, now < waiting.next { return }
        guard let (row, change) = new ?? waiting.map({ ($0.row, $0.change) }) else { return }
        do {
            try append(row, file: "clipboard.jsonl")
            clips += 1
            written = change
            waiting = nil
            clipError = false
        } catch {
            waiting = (row, change, now.addingTimeInterval(10))
            clipError = true
        }
    }

    /// Spec: capture.md 记录项, 排除, 共同字段
    /// Spec: privacy.md 产品选择
    static func selfCheck(in folder: URL) throws {
        // An isolated pasteboard for synthetic text. Never touches the system clipboard.
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let log = DailyStatus(folder)
        var clock = Date(timeIntervalSince1970: 1_767_225_600), front: String? = "demo"
        func push(_ text: String, _ marks: [String: String] = [:]) {
            board.clearContents()
            board.setString(text, forType: .string)
            for (type, value) in marks { board.setString(value, forType: .init(type)) }
        }
        func observe(after seconds: TimeInterval = 10) {
            clock += seconds
            log.observe(board, foreground: front, at: clock)
        }
        let transient = ["org.nspasteboard.TransientType": ""]
        push("before"); log.begin(); observe()
        push("青色纸张"); observe()
        // Dictation: its text for a moment, then the earlier content again.
        push("口述一句", transient); observe()
        push("青色纸张"); observe(after: 1)
        // Twice the same, by two writes.
        push("蓝色纸张", ["org.chromium.source-url": "https://books.invalid/a"]); observe(after: 1)
        push("蓝色纸张"); observe(after: 1)
        push("程序写入", ["org.nspasteboard.AutoGeneratedType": "", "org.nspasteboard.source": "example.writer"]); observe()
        push("另一台设备", ["com.apple.is-remote-clipboard": ""]); observe()
        push("hunter22", ["org.nspasteboard.ConcealedType": ""]); observe()
        push("密码的说明 password: pretend"); observe()
        push(String(repeating: "长 ", count: 9000)); observe()
        board.clearContents(); board.writeObjects((0..<22).map { URL(fileURLWithPath: "/tmp/\($0)纸张.txt") as NSURL }); observe()
        board.clearContents(); board.setData(Data([1]), forType: .png); board.setString("https://books.invalid/图", forType: .init(Clipboard.page)); observe()
        board.clearContents(); observe()
        push("skipped one"); push("switched"); observe()
        front = nil; push("nobody in front"); observe(); front = "demo"
        log.suspend("paused"); push("while paused"); observe()
        log.begin(); observe()
        push("orange"); observe()
        log.suspend("stopped"); push("after"); observe()
        let data = try Data(contentsOf: folder.appendingPathComponent("clipboard.jsonl"))
        let rows = try data.split(separator: 10).map {
            try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] ?? [:]
        }
        func require(_ ok: Bool, _ name: String) throws {
            print(ok ? "PASS \(name)" : "FAIL \(name)")
            if !ok { throw PrivateFile.invalid }
        }
        func column(_ name: String) -> [String] { rows.map { $0[name] as? String ?? "" } }
        func gaps(_ row: Int) -> [[String: Any]] { rows[row]["missing"] as? [[String: Any]] ?? [] }
        let raw = String(decoding: data, as: UTF8.self), digests = column("digest")
        try require(column("kind") == ["text", "text", "text", "text", "text", "text", "text", "text", "text", "text", "files", "other", "empty",
                                       "text", "text", "text"].map { "clipboard." + $0 } && log.clips == rows.count && !log.clipError && !log.healthError,
                    "every change that is read has its own row, an emptied clipboard included")
        try require(digests[0] == digests[2] && digests[3] == digests[4] && digests[0] != digests[1],
                    "equal contents stay separate rows with one digest")
        try require(rows.allSatisfy { $0["origin"] == nil } &&
                    rows.map { ($0["marks"] as? [String] ?? []).sorted() }.prefix(7) == [[], ["org.nspasteboard.TransientType"], [], [], [],
                                                                             ["org.nspasteboard.AutoGeneratedType", "org.nspasteboard.source"],
                                                                             ["com.apple.is-remote-clipboard"]] &&
                    rows[5]["writer"] as? String == "example.writer" && rows[3]["url"] as? String == "https://books.invalid/a",
                    "marks are kept as the writer gave them, without a verdict such as restored")
        try require(rows[9]["truncated"] as? Bool == true && (rows[9]["text"] as? String)?.utf8.count ?? .max <= Clipboard.limit &&
                    gaps(9).first?["reason"] as? String == "overLimit" && gaps(9).first?["length"] as? Int == 18000 &&
                    (rows[10]["paths"] as? [String])?.count == 20 && rows[10]["count"] as? Int == 22 && gaps(10).first?["count"] as? Int == 2,
                    "long text and many files are cut, with the original size")
        try require(Set(rows[11]["types"] as? [String] ?? []).isSuperset(of: ["public.png", "org.chromium.source-url"]) && rows[11]["text"] == nil && rows[11]["url"] as? String == "https://books.invalid/图",
                    "other formats leave their names and the address the writer claims")
        try require((rows[13]["missed"] as? Int ?? 0) > 0, "changes that came too fast are counted")
        try require(rows.allSatisfy { ($0["observed"] as? [String: Any])?["route"] as? String == "clipboard" &&
            ($0["observed"] as? [String: Any])?["tick"] as? Int != nil }, "a clipboard row can be ordered with every other record")
        try require(column("text")[7] == "[REDACTED_SECRET]" && (rows[7]["marks"] as? [String]) == ["org.nspasteboard.ConcealedType"] &&
                    column("text")[8] == "密码的说明 password: [REDACTED_SECRET]" && !["hunter22", "pretend"].contains(where: raw.contains),
                    "a copy that a password manager marks is recorded with its content masked")
        try require(column("text")[14] == "nobody in front" && rows[14]["foreground"] == nil && gaps(14).contains { $0["part"] as? String == "foreground" && $0["reason"] as? String == "unknown" } &&
                    rows[7]["foreground"] as? String == "demo" && rows[13]["foreground"] as? String == "demo",
                    "a copy names the application in front, a marked one too, or says that it is not known")
        try require(column("text").last == "orange" && !["while paused", "\"after\"", "\"before\""].contains(where: raw.contains),
                    "nothing is recorded while paused, and nothing that was there before")
        // What is left out of the rest is not left out here, not even the sign-in surfaces of the system.
        let surfaces = ["com.apple.loginwindow", "com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent"], place = folder.appendingPathComponent("Surfaces"), there = DailyStatus(place)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        there.begin()
        there.observe(board, foreground: front, at: clock)
        for surface in surfaces { push("copied in " + surface); there.observe(board, foreground: surface, at: clock) }
        let copies = try Data(contentsOf: place.appendingPathComponent("clipboard.jsonl")).split(separator: 10).map { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] ?? [:] }
        try require(copies.map { $0["foreground"] as? String } == surfaces && copies.map { $0["text"] as? String } == surfaces.map { "copied in " + $0 },
                    "a copy while the system asks to sign in is recorded like any other")
        // Another option changed: a new session, with a copy in between.
        for (known, expected) in [(true, ["in between"]), (false, [])] {
            let place = folder.appendingPathComponent("Next \(known)"), first = DailyStatus(folder), next = DailyStatus(place)
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            first.begin()
            first.observe(board, foreground: front)
            let last = first.written
            push("in between")
            next.begin(after: known ? last : nil)
            next.observe(board, foreground: front)
            let found = ((try? String(contentsOf: place.appendingPathComponent("clipboard.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n")
                .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["text"] as? String }
            try require(found == expected, "a copy between two sessions is \(known ? "kept if the clipboard was recorded in both" : "left out if it was not")")
        }
    }

    /// The disk is full, or the file cannot be written, and then it can.
    /// Spec: capture.md 记录项, 没记到或只记到一部分
    /// Spec: runtime.md 承诺和目标
    static func recoveryCheck(in folder: URL) throws {
        let board = NSPasteboard.withUniqueName(), file = folder.appendingPathComponent("clipboard.jsonl").path
        defer { board.releaseGlobally(); chflags(file, 0) }
        func require(_ ok: Bool, _ name: String) throws {
            print(ok ? "PASS \(name)" : "FAIL \(name)")
            if !ok { throw PrivateFile.invalid }
        }
        var clock = Date(timeIntervalSince1970: 1_767_225_600)
        let log = DailyStatus(folder)
        func copy(_ text: String, after seconds: TimeInterval = 1) {
            clock += seconds
            board.clearContents()
            board.setString(text, forType: .string)
            look(after: 0)
        }
        func look(after seconds: TimeInterval) { clock += seconds; log.observe(board, foreground: "demo", at: clock) }
        func rows() throws -> [[String: Any]] {
            try Data(contentsOf: URL(fileURLWithPath: file)).split(separator: 10).map { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] ?? [:] }
        }
        log.begin()
        look(after: 1)
        copy("one")
        chflags(file, UInt32(UF_IMMUTABLE))
        copy("two")
        copy("three")
        let failed = log.clipError, held = try rows().count
        chflags(file, 0)
        look(after: 5)
        let early = try rows().count
        look(after: 6)
        try require(failed && held == 1 && early == 1 && !log.clipError, "a clipboard that cannot be written is said to fail until it can")
        let found = try rows(), change = found.map { $0["change"] as? Int ?? 0 }
        try require(found.count == 2 && found[1]["text"] as? String == "three" && found[1]["timestamp"] as? String == "2026-01-01T00:00:04Z" &&
                    found[1]["missed"] as? Int == change[1] - change[0] - 1 && log.clips == 2,
                    "the last copy is written later with its own time, and the ones before it are counted")
        copy("four")
        try require(try rows().last?["text"] as? String == "four" && (try rows().last?["missed"] as? Int ?? 0) == (try rows().last?["change"] as? Int ?? 0) - change[1] - 1,
                    "recording goes on")
        // The session ends while it still cannot be written.
        chflags(file, UInt32(UF_IMMUTABLE))
        copy("five")
        log.suspend("stopping")
        log.suspend("stopped")
        let last = log.handedOver
        chflags(file, 0)
        let place = folder.appendingPathComponent("After"), next = DailyStatus(place)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        next.begin(after: last)
        next.observe(board, foreground: "demo")
        let text = try String(contentsOf: place.appendingPathComponent("clipboard.jsonl"), encoding: .utf8)
        try require(text.contains("five"), "the next session takes over what is still to be written")
        // It can be written again just when the session ends.
        let third = DailyStatus(folder.appendingPathComponent("Third")), fourth = DailyStatus(folder.appendingPathComponent("Fourth")), shut = third.folder.appendingPathComponent("clipboard.jsonl").path
        for one in [third, fourth] { try FileManager.default.createDirectory(at: one.folder, withIntermediateDirectories: true) }
        third.begin()
        third.observe(board, foreground: "demo", at: clock)
        for word in ["six", "seven"] {
            board.clearContents()
            board.setString(word, forType: .string)
            third.observe(board, foreground: "demo", at: clock)
            chflags(shut, UInt32(UF_IMMUTABLE))
        }
        let refused = third.clipError
        chflags(shut, 0)
        third.suspend("stopping")
        fourth.begin(after: third.handedOver)
        fourth.observe(board, foreground: "demo")
        let kept = try String(contentsOfFile: shut, encoding: .utf8)
        try require(refused && kept.contains("seven") && !FileManager.default.fileExists(atPath: fourth.folder.appendingPathComponent("clipboard.jsonl").path),
                    "what was written at the last moment is not written again by the next session")
    }

    /// Whatever a writer puts into the names and claims of a change.
    /// Spec: privacy.md 产品选择
    /// Spec: capture.md 记录项, 没记到或只记到一部分
    /// Mechanism: how many formats and marks are kept.
    static func claimCheck(in folder: URL) throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        func require(_ ok: Bool, _ name: String) throws {
            print(ok ? "PASS \(name)" : "FAIL \(name)")
            if !ok { throw PrivateFile.invalid }
        }
        func gaps(_ missing: [MissingPart], _ part: String) -> [MissingPart] { missing.filter { $0.part == part } }
        board.clearContents()
        board.setString("x", forType: .string)
        for n in 0..<200 { board.setString("", forType: .init("org.nspasteboard.\(n)." + String(repeating: "标", count: 300))) }
        board.setString("", forType: .init("org.nspasteboard.token=abcdefgh"))
        let (many, cut) = Clipboard.row(board)
        try require((many["marks"] as? [String])?.count == 24 && (many["types"] as? [String])?.count == 24 &&
                    gaps(cut, "marks").contains { ($0.count ?? 0) > 100 } && gaps(cut, "marks").contains { ($0.length ?? 0) > 300 },
                    "marks are bounded like the other formats, with how many and how long they were")
        board.clearContents()
        board.setString("x", forType: .string)
        board.setString("", forType: .init("org.nspasteboard.token=abcdefgh"))
        try require(!String(describing: Clipboard.row(board).body).contains("abcdefgh"), "a credential in a mark is masked")
        func digest(_ path: String) -> String? {
            board.clearContents()
            board.writeObjects([URL(fileURLWithPath: path) as NSURL])
            return Clipboard.row(board).body["digest"] as? String
        }
        try require(digest("/tmp/token=abcdefgh") != nil && digest("/tmp/token=abcdefgh") == digest("/tmp/token=zyxwvuts"),
                    "the digest of a path is taken after masking")
        board.clearContents()
        board.setString("not a file", forType: .fileURL)
        let (broken, lost) = Clipboard.row(board)
        try require(broken["paths"] == nil && gaps(lost, "paths").first?.reason == .readFailed, "files that cannot be read are named as missing")
        func file(_ address: String) -> NSPasteboardItem {
            let item = NSPasteboardItem()
            item.setString(address, forType: .fileURL)
            return item
        }
        board.clearContents()
        board.writeObjects([file("file:///tmp/demo"), file("not a file")])
        let (partly, some) = Clipboard.row(board)
        try require((partly["paths"] as? [String])?.count == 1 && partly["count"] as? Int == 2 && gaps(some, "paths").first == MissingPart("paths", .readFailed, count: 1),
                    "one of two files that cannot be read is counted and named as missing")
        // A marked copy keeps its time and application alone.
        let concealed = "org.nspasteboard.ConcealedType"
        let invalid = file("not a file")
        invalid.setString("", forType: .init(concealed))
        invalid.setString("not a file", forType: .init(Clipboard.writer))
        board.clearContents()
        guard board.writeObjects([invalid]) else { throw PrivateFile.invalid }
        let (unreadable, unsaved) = Clipboard.row(board)
        try require(gaps(unsaved, "paths").first?.reason == .readFailed && !String(describing: unreadable).contains("not a file"),
                    "the source cannot repeat a malformed protected file URL")
        board.clearContents()
        for (type, value) in [(NSPasteboard.PasteboardType.string.rawValue, "hunter22\n"), (concealed, ""), (Clipboard.page, "https://x.invalid/#hunter22"),
                              (Clipboard.writer, "hunter22"), ("org.nspasteboard.hunter22", "")] { board.setString(value, forType: .init(type)) }
        let (marked, held) = Clipboard.row(board)
        try require(!String(describing: marked).contains("hunter22") && marked["url"] == nil && gaps(held, "url").first?.reason == .excluded && marked["text"] as? String == "[REDACTED_SECRET]",
                    "no other part of a marked copy holds its secret")
        // A file and ordinary text can be representations of the same copy.
        let mixed = file("file:///tmp/example-document")
        mixed.setString("sampleValue", forType: .string)
        mixed.setString("", forType: .init(concealed))
        mixed.setString("sampleValue", forType: .init(Clipboard.writer))
        mixed.setString("", forType: .init("org.nspasteboard.sampleValue"))
        board.clearContents()
        guard board.writeObjects([mixed]) else { throw PrivateFile.invalid }
        let (both, absent) = Clipboard.row(board)
        try require(both["kind"] as? String == "clipboard.files" && both["count"] as? Int == 1 &&
                    gaps(absent, "paths").first?.reason == .excluded && both["paths"] == nil && both["digest"] == nil &&
                    !String(describing: both).contains("sampleValue"),
                    "a marked file cannot repeat its accompanying text in the source or format")
        board.clearContents()
        for (type, value) in [(NSPasteboard.PasteboardType.string.rawValue, "hunter22"), (concealed, ""), (Clipboard.writer, "com.example.Passwords")] { board.setString(value, forType: .init(type)) }
        try require(Clipboard.row(board).body["writer"] as? String == "com.example.Passwords", "its writer stays")
    }

    private func append(_ value: Data, file name: String) throws {
        let path = folder.appendingPathComponent(name)
        let descriptor = open(path.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw PrivateFile.invalid }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0,
              info.st_mode & S_IFMT == S_IFREG else { throw PrivateFile.invalid }
        do {
            try file.write(contentsOf: value + Data([10]))
            try file.synchronize()
        } catch {
            // Half a row would spoil the next one, and a whole one is written again.
            ftruncate(descriptor, info.st_size)
            throw error
        }
    }
}
