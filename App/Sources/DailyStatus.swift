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
