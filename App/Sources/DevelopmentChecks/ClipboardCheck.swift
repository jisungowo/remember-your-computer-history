import AppKit
import RecorderCapture
import RecorderStore

/// Spec: capture.md 记录项, 没记到或只记到一部分
/// Spec: privacy.md 产品选择
/// Spec: storage.md 删除
@MainActor
func checkLargeCopies(in place: URL) async throws {
    let files = FileManager.default
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let body = String(repeating: "Read the next line. 这是一段测试。🧑🏽‍💻\n", count: 3000)
    let date = Date().addingTimeInterval(-8)
    func require(_ ok: Bool, _ name: String) throws {
        print((ok ? "PASS " : "FAIL ") + "clipboard: " + name)
        if !ok { throw PrivateFile.invalid }
    }
    func push(_ text: String) throws {
        board.clearContents()
        guard board.setString(text, forType: .string) else { throw PrivateFile.invalid }
    }
    func copy(_ log: DailyStatus, _ text: String) throws {
        try push(text)
        log.observe(board, foreground: "example.foreground", at: date)
    }
    func rows(_ log: DailyStatus) throws -> [[String: Any]] {
        try Data(contentsOf: log.folder.appendingPathComponent("clipboard.jsonl")).split(separator: 10).map {
            guard let row = Records.row(Data($0)) else { throw PrivateFile.invalid }
            return row
        }
    }
    func newLog(_ name: String) throws -> DailyStatus {
        let folder = place.appendingPathComponent(name)
        try files.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let log = DailyStatus(folder)
        log.begin()
        try copy(log, "present before observation")
        return log
    }

    let log = try newLog("Changes")
    let original = "password=demoExample\n" + body
    try copy(log, original)
    let firstCount = board.changeCount
    let expected = Clipboard.row(board).body
    log.observe(board, foreground: nil)
    try require(log.clips == 0, "a long copy leaves the main actor before masking and a second poll does not duplicate it")
    try copy(log, "next")
    let first = try rows(log)
    guard first.count == 2, let text = first[0]["text"] as? String else { throw PrivateFile.invalid }
    try require(!text.contains("demoExample") && text.contains(Redaction.secret) && text.utf8.count <= Clipboard.limit &&
                text == expected["text"] as? String && first[0]["digest"] as? String == expected["digest"] as? String &&
                first[0]["bytes"] as? Int == original.utf8.count && first[0]["foreground"] as? String == "example.foreground" &&
                first[0]["timestamp"] as? String == ISO8601DateFormatter().string(from: date) &&
                first[0]["change"] as? Int == firstCount && first[1]["text"] as? String == "next" && first[1]["missed"] == nil,
                "the full digest, masked prefix, time and source belong to the first copy, even when the next is short")
    let prior = board.changeCount
    try push("a change between polls")
    try copy(log, body)
    let next = board.changeCount
    try copy(log, body)
    let last = board.changeCount
    log.suspend("paused")
    try copy(log, "not recorded while paused")
    let before = try rows(log)
    try require(before.count == 4 && before[2]["missed"] as? Int == next - prior - 1 &&
                before[3]["missed"] == nil && before[3]["change"] as? Int == last && log.handedOver == last,
                "pause drains consecutive long copies in order and counts exactly the change between polls")
    log.begin()
    log.observe(board, foreground: nil)
    try copy(log, "after resume\n" + body)
    for _ in 0..<200 where log.clips == 4 { try await Task.sleep(for: .milliseconds(10)) }
    let after = try rows(log)
    try require(after.count == 5 && (after[4]["text"] as? String)?.hasPrefix("after resume\n") == true &&
                log.written == board.changeCount && after[4]["missed"] == nil, "completion writes without a poll and old callbacks cannot commit again")
    log.suspend("stopping")

    let retry = try newLog("Retry")
    let blocked = retry.folder.appendingPathComponent("clipboard.jsonl")
    try files.createDirectory(at: blocked, withIntermediateDirectories: false)
    try copy(retry, body)
    retry.finishClipboard()
    try require(retry.clipError && retry.clips == 0, "a refused write is reported")
    let outside = date.addingTimeInterval(30)..<date.addingTimeInterval(60)
    try require(retry.readyForDeletion(outside) && retry.clipError, "other times are independent of a copy waiting for space")
    try files.removeItem(at: blocked)
    retry.suspend("stopping")
    try require(try rows(retry).count == 1 && !retry.clipError && retry.handedOver == board.changeCount,
                "a pending row is recovered exactly once at handover")

    for (menu, failed) in [(true, false), (false, false), (true, true), (false, true)] {
        let name = menu ? "Menu" : "Assistant"
        let day = Day(place.appendingPathComponent(failed ? name + "Retry" : name))
        try files.createDirectory(at: day.live, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let app = day.app
        app.agents = { nil }
        app.launch = ({ false }, { _ in false })
        app.keeper = { .works }
        let allowed = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
        app.access.read = { _ in allowed }
        app.access.source = .inProcess(bundleIdentifier: "example.none", permissionProvider: { allowed })
        app.selectDaily()
        // No automatic clipboard polling. Only the unique test board is sampled below.
        (app.computer, app.clipboardEnabled, app.everyApp, app.selectedApps) = (true, false, false, ["example.none"])
        app.start()
        defer { app.finish() }
        guard let active = app.statusFile else { throw PrivateFile.invalid }
        func ask(_ yes: Bool) async throws -> [String: Any] {
            let reply = app.answer("delete_records", try JSONSerialization.data(withJSONObject: yes ? ["all":true, "confirmed":true] : ["all":true]))
            return try await Task.detached { try reply.checkedRow() }.value
        }
        try copy(active, "already on the board")
        if failed {
            // An unwritten copy is not part of any file length yet.
            let target = active.folder.appendingPathComponent("clipboard.jsonl")
            try files.createDirectory(at: target, withIntermediateDirectories: false)
            try copy(active, "waiting for disk")
            try require(active.clipError, "the prior copy is waiting for a retry")
            if menu {
                var offered = false
                app.clearRecent("Example", 60) { _ in offered = true; return false }
                try require(!offered && app.updateFailed, "a failed retry prevents an incomplete menu confirmation")
            } else {
                let refused = try await ask(false)
                try require(refused["preview"] == nil && refused["error"] != nil, "a failed retry cannot issue a deletion preview")
            }
            let declined = app.erase(.distantPast ..< .distantFuture)
            try require(declined?.rows == 0 && declined?.left.first?.place.hasSuffix("/clipboard.jsonl") == true &&
                        app.statusFile === active, "direct deletion reports the blocked clipboard without stopping the recorder")
            try files.removeItem(at: target)
            if menu {
                app.clearRecent("Example", 60) { _ in true }
            } else {
                let plan = try await ask(false)
                try require(plan["preview"] != nil, "the preview can be retried after recovery")
                let result = try await ask(true)
                try require(result["complete"] as? Bool == true, "a recovered deletion completes")
            }
            let kept = files.fileExists(atPath: target.path) ? try rows(active) : []
            try require(active.clips == 1 && !active.clipError && kept.isEmpty, name + " includes the retried copy in the confirmed deletion")
            continue
        }
        try copy(active, "before preview\n" + body)
        if menu {
            app.clearRecent("Example", 60) { _ in
                guard active.clips == 1 else { return false }
                do { try copy(active, "after preview\n" + body) } catch { return false }
                return true
            }
        } else {
            let plan = try await ask(false)
            try require((plan["wouldDeleteRows"] as? Int ?? 0) > 0 && active.clips == 1,
                        "a deletion preview includes the prior copy")
            try copy(active, "after preview\n" + body)
            let result = try await ask(true)
            try require(result["complete"] as? Bool == true, "confirmed deletion completes")
        }
        await Task.yield()
        let rest = try rows(active)
        try require(rest.count == 1 && (rest.first?["text"] as? String)?.hasPrefix("after preview\n") == true,
                    (menu ? "menu" : "assistant") + " deletion keeps only what came after the preview, even with the same timestamp")
    }
}
