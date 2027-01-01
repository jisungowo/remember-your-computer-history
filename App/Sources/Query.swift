import Foundation
import RecorderStore

/// Reads the records for the command line, the MCP server and the window. The
/// app does not have to run, and nothing is changed. Rows are found by when
/// they were observed, never by the file they are in: the clock can have been
/// set back, and a row can be written late.
struct Query {
    /// Fixed words, safe to print.
    struct Problem: Error, Equatable {
        let code: String
        /// What could have been asked for.
        let known: [String]?
        init(_ code: String, _ known: [String]? = nil) { (self.code, self.known) = (code, known) }
        var json: [String: Any] { ["error": code].merging(known.map { ["known": $0] } ?? [:]) { own, _ in own } }
    }

    let root: URL
    let summaries: URL
    var zone = TimeZone.current
    var now: () -> Date = { Date() }
    /// The window can abandon scans whose results are no longer needed.
    var cancelled: @Sendable () -> Bool = { false }

    static var installed: Query {
        let data = InstallPlace.real.data
        return Query(root: data.appendingPathComponent("Records"), summaries: data.appendingPathComponent("Memory/resources"))
    }

    // MARK: Sessions and their files

    struct Session {
        let id: String
        let folder: URL
        let run: Live.Run
        /// Files of rows, segments first and in their order.
        let segments: [String]
        let files: [URL]
        init(id: String, folder: URL, run: Live.Run, segments: [String]) {
            (self.id, self.folder, self.run, self.segments) = (id, folder, run, segments)
            files = segments.map { folder.appendingPathComponent("segments/\($0)/events.jsonl") } + ["clipboard.jsonl", "system.jsonl"].map(folder.appendingPathComponent)
        }
        /// The end of a row can be on its way to the disk at this moment.
        func isWriting(_ index: Int) -> Bool {
            var info = stat()
            return lstat(files[index].path, &info) == 0 && abs(Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec)) < 10
        }
        /// What stands before the @ of a reference.
        func place(_ index: Int) -> String { index < segments.count ? segments[index] : index == segments.count ? "clipboard" : "system" }
    }

    /// What could not be read. An answer that has any is not complete.
    struct Issues {
        var damagedRows = 0, unreadableFiles = 0, unreadableSessions = 0
        var json: [String: Any]? {
            let all = ["damaged_rows": damagedRows, "unreadable_files": unreadableFiles, "unreadable_sessions": unreadableSessions].filter { $0.value > 0 }
            return all.isEmpty ? nil : all
        }
        static func + (a: Self, b: Self) -> Self {
            Issues(damagedRows: a.damagedRows + b.damagedRows, unreadableFiles: a.unreadableFiles + b.unreadableFiles, unreadableSessions: a.unreadableSessions + b.unreadableSessions)
        }
    }

    func sessions(_ only: String? = nil, _ issues: inout Issues) throws -> [Session] {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: root.path) } catch {
            if !FileManager.default.fileExists(atPath: root.path) { return [] }
            throw Problem("records_unreadable")
        }
        var out = [Session]()
        for name in names.sorted() where UUID(uuidString: name)?.uuidString == name && (only ?? name) == name {
            if cancelled() { throw CancellationError() }
            let folder = root.appendingPathComponent(name)
            guard let run = Self.run(in: folder) else {
                issues.unreadableSessions += 1
                continue
            }
            // A trial of a single application is no part of the history.
            guard run.isDaily else { continue }
            // Not there yet, or there and not to be read.
            let segments = folder.appendingPathComponent("segments"), listed = Records.isFolder(segments) ? try? FileManager.default.contentsOfDirectory(atPath: segments.path) : nil
            var info = stat()
            if listed == nil, lstat(segments.path, &info) == 0 || errno != ENOENT { issues.unreadableFiles += 1 }
            let named = (listed ?? []).filter { Erase.segmentStart($0) != nil }, own = named.filter { Records.isFolder(segments.appendingPathComponent($0)) }
            issues.unreadableFiles += named.count - own.count
            out.append(Session(id: name, folder: folder, run: run, segments: own.sorted()))
        }
        return out
    }

    /// What a session says about itself, for everybody who reads records.
    /// Where that is damaged or gone, its records are used all the same: as
    /// of the recorder that is always on, with all that can still be read of
    /// it. Nil only where there is nothing.
    static func run(in folder: URL) -> Live.Run? {
        guard Records.isFolder(folder), let id = UUID(uuidString: folder.lastPathComponent) else { return nil }
        let data = try? PrivateFile.read(folder.appendingPathComponent("run.json"))
        if let run = data.flatMap(run), run.id == id { return run }
        func made(_ fields: [String: Any]) -> Live.Run? { (try? JSONSerialization.data(withJSONObject: fields)).flatMap(run) }
        let said = data.flatMap(Records.row) ?? [:]
        // The folder has the name that counts.
        if let run = made(said.merging(["id": id.uuidString]) { $1 }) { return run }
        guard let began = began(folder) else { return nil }
        var fields: [String: Any] = ["id": id.uuidString, "started": began.timeIntervalSinceReferenceDate, "label": "", "bundle": said["bundle"] as? String ?? DailyScope.bundle]
        for name in ["content", "actions", "mvp"] { fields[name] = Sent.truth(said[name]) ?? true }
        for name in ["textClipboard", "keyboardCommands", "keyboardText"] { fields[name] = Sent.truth(said[name]) }
        for name in ["scope", "excludedApps", "allowedDomains", "excludedDomains"] { fields[name] = said[name] as? [String] }
        return made(fields)
    }
    /// By what it has written.
    private static func began(_ folder: URL) -> Date? {
        let segments = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path + "/segments")) ?? []).compactMap(Erase.segmentStart)
        let others = ["health.jsonl", "clipboard.jsonl", "system.jsonl"].compactMap { name in
            Records.map(folder.appendingPathComponent(name)).flatMap { Rows($0).lazy.compactMap { Seen($0) }.first }.map { Limits.date($0.from) }
        }
        return (segments + others).min()
    }

    /// What it says about the session before is no reason to miss this one.
    static func run(_ data: Data) -> Live.Run? {
        if let run = try? JSONDecoder().decode(Live.Run.self, from: data) { return run }
        guard var fields = Records.row(data) else { return nil }
        for name in ["previousRunID", "updateBreakSeconds", "appVersion", "appBuild"] { fields[name] = nil }
        return (try? JSONSerialization.data(withJSONObject: fields)).flatMap { try? JSONDecoder().decode(Live.Run.self, from: $0) }
    }

    // MARK: Looking at every row

    struct Ask {
        var session: String?, app: String?, action: String?
        var since: Date?, before: Date?
        /// To be found in this field, or in any.
        var term: String?, field: String?
        var span: Range<Date> { (since ?? .distantPast) ..< max(since ?? .distantPast, before ?? .distantFuture) }
        var limits: Limits { Limits(span) }
    }

    /// A row that was asked for, without what it says.
    struct Hit {
        let file: Int, number: Int, line: Range<Int>
        let seen: Seen, tick: Int64?
        let action: String, app: String?
        /// The same in rows that a list may say once, see `folded`.
        var fold: Int?
        var possibleRestore = false
    }

    struct Scan {
        let session: Session, index: Int
        let data: Data
        var hits = [Hit]()
        /// Rows of that time, those of them that are not told, and those about the computer itself.
        var rows = 0, withheld = 0, states = 0, issues = Issues()
        var first: Int64?, last: Int64?
        /// A line of this file, for the window.
        func key(_ number: Int) -> String { "\(session.place(index)):\(number)" }
    }

    /// File names cannot establish a latest observation, especially for a
    /// session's single clipboard log. Cache only the bounds actually seen.
    /// A write or replacement makes its earlier bounds unusable.
    private final class Observations {
        let stamp: String
        var first = Int64.max, last = Int64.min
        init(stamp: String) { self.stamp = stamp }

        static func stamp(_ url: URL) -> String? {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            return "\(info.st_ino) \(info.st_size) \(info.st_ctimespec.tv_sec) \(info.st_ctimespec.tv_nsec)"
        }
        static let known: NSCache<NSURL, Observations> = {
            let known = NSCache<NSURL, Observations>()
            known.countLimit = 12_000
            return known
        }()
    }

    /// Every row that meets the question, with the file it is in. The oldest first.
    func scan(_ ask: Ask, clipboardFilesOnly: Bool = false, includeSystem: Bool = false, indexTimes: Bool = false, folding: Bool = false) throws -> (scans: [Scan], hits: [Hit], issues: Issues) {
        var issues = Issues()
        let limits = ask.limits, needle = ask.term.map(Needle.init)
        // A row is never stored before it was over, and lasts a day at most.
        func early(_ name: String) -> Bool { ask.since.flatMap { since in Erase.segmentStart(name).map { $0.addingTimeInterval(600 + 86_400) <= since } } == true }
        let files = try sessions(ask.session, &issues).flatMap { session in
            clipboardFilesOnly ? [(session, session.segments.count)] : session.files.indices.map { (session, $0) }
        }
            .filter { session, index in index >= session.segments.count || !early(session.segments[index]) }
        var found = [Scan?](repeating: nil, count: files.count)
        found.withUnsafeMutableBufferPointer { found in
            nonisolated(unsafe) let found = found
            DispatchQueue.concurrentPerform(iterations: files.count) { index in
                guard !cancelled() else { return }
                let (session, place) = files[index], url = session.files[place]
                let bounds: Observations?
                if indexTimes, let stamp = Observations.stamp(url) {
                    if let old = Observations.known.object(forKey: url as NSURL), old.stamp == stamp,
                       ask.since != nil, old.last < limits.from || old.first >= limits.to {
                        found[index] = Scan(session: session, index: place, data: Data())
                        return
                    }
                    bounds = Observations(stamp: stamp)
                } else { bounds = nil }
                guard let data = Records.map(url) else {
                    let missing = place >= session.segments.count && access(url.path, F_OK) != 0 && errno == ENOENT
                    found[index] = Scan(session: session, index: place, data: Data(), issues: Issues(unreadableFiles: missing ? 0 : 1))
                    return
                }
                // Only a complete pass establishes bounds for future queries.
                guard let result = look(session, place, data, file: index, ask, limits, needle, includeSystem, bounds, folding) else { return }
                found[index] = result
                if let bounds { Observations.known.setObject(bounds, forKey: url as NSURL) }
            }
        }
        let scans = found.compactMap { $0 }
        guard scans.count == files.count, !cancelled() else { throw CancellationError() }
        issues = scans.reduce(issues) { $0 + $1.issues }
        return (scans, Self.ordered(Dictionary(grouping: scans.flatMap(\.hits)) { scans[$0.file].session.id }), issues)
    }

    /// Within a session the counter says what came first. Between sessions
    /// only the clock does. Where it was set back, the rows before that were
    /// not later than the ones after it, whatever they say.
    private static func ordered(_ sessions: [String: [Hit]]) -> [Hit] {
        // Where they are breaks a tie, so that the order never depends on how many are asked for.
        var all = [(at: Int64, file: Int, place: Int, hit: Hit)]()
        for hits in sessions.values {
            let counted = hits.allSatisfy { $0.tick != nil }
            let own = hits.sorted { (counted ? $0.tick! : $0.seen.from, $0.file, $0.number) < (counted ? $1.tick! : $1.seen.from, $1.file, $1.number) }
            // No cross-session merge (or second sort) for a single session.
            if sessions.count == 1 { return own }
            guard let first = own.first else { continue }
            var at = Int64.max
            for (place, hit) in own.enumerated().reversed() {
                at = min(at, hit.seen.from)
                all.append((at, first.file, place, hit))
            }
        }
        return all.sorted { ($0.at, $0.file, $0.place) < ($1.at, $1.file, $1.place) }.map(\.hit)
    }

    /// What was looked at does not depend on what was looked for. Otherwise
    /// the difference would tell something about the rows that are held back.
    private func look(_ session: Session, _ place: Int, _ data: Data, file: Int, _ ask: Ask, _ limits: Limits, _ needle: Needle?, _ includeSystem: Bool, _ bounds: Observations?, _ folding: Bool) -> Scan? {
        var scan = Scan(session: session, index: place, data: data)
        var trail = ClipboardTrail(), earlier = 0, previous = 0
        var number = 0, offset = 0, damaged = 0
        for line in Rows(data) {
            number += 1
            if number.isMultiple(of: 64), cancelled() { return nil }
            let range = offset ..< offset + line.count
            offset += line.count
            defer { earlier = previous; previous = range.lowerBound }
            guard line.last == 10 || !session.isWriting(place) else { break }
            autoreleasepool {
                let seen = Seen(line)
                if let bounds, let seen {
                    bounds.first = min(bounds.first, seen.from)
                    bounds.last = max(bounds.last, seen.to)
                }
                guard seen?.meets(limits) != false else { return }
                guard line.last == 10, let seen, let row = Record(line, seen: seen) else { damaged += 1; return }
                guard !row.isMarker else { return }
                scan.count(seen)
                guard !row.isProtected, row.isCovered(session.run) else { scan.withheld += 1; return }
                if row.isSystem { scan.states += 1 }
                guard ask.app == nil || row.app == ask.app, row.isAsked(ask.action) else { return }
                // One reading a minute says nothing beside what was done.
                guard !row.isSystem || ask.action != nil || includeSystem else { return }
                // What is masked when it is given out is not found either.
                if let needle, !row.texts.contains(where: { (ask.field ?? $0.name) == $0.name && needle.finds($0.text) && needle.finds(Redaction.clean($0.text)) }) { return }
                let back = folding && row.isClip && trail.restored(row, at: number, in: data, starts: (earlier, previous, range.lowerBound))
                scan.hits.append(Hit(file: file, number: number, line: range, seen: seen, tick: row.tick,
                                     action: row.action, app: row.app, fold: folding ? row.fold : nil, possibleRestore: back))
            }
        }
        // Nobody can tell when a damaged row was. It counts wherever something else of its file was asked for.
        if damaged > 0, scan.rows > 0 || ask.since == nil { scan.issues.damagedRows = damaged }
        return scan
    }

    // MARK: Giving rows out

    /// The most that is given of one text at once, in characters.
    static let page = 4000
    private static let glimpse = 160

    func time(_ micros: Int64, whole: Bool = false) -> String { Limits.text(micros, zone, whole: whole) }

    /// Without its texts, but for the title and what was looked for.
    func describe(_ hit: Hit, in scans: [Scan], ask: Ask, preview: Bool = false) -> [String: Any] {
        let scan = scans[hit.file], line = scan.data[hit.line]
        guard let row = Record(line, seen: hit.seen) else { return [:] }
        var out = row.facts
        out["ref"] = "\(scan.session.id)/\(scan.session.place(scan.index))@\(Record.name(line)):\(hit.number)"
        if preview {
            out["time"] = Limits.date(hit.seen.from)
            if hit.seen.to > hit.seen.from { out["until"] = Limits.date(hit.seen.to) }
        } else {
            out["time"] = time(hit.seen.from, whole: hit.tick == nil)
            if hit.seen.to > hit.seen.from { out["until"] = time(hit.seen.to) }
        }
        out["app"] = row.app
        if row.isClip { out["app_is_only_in_front"] = true }
        let original = row.texts
        let texts = original.map { ($0.name, Redaction.clean($0.text)) }
        if !texts.isEmpty { out["fields"] = Dictionary(texts.map { ($0.0, $0.1.unicodeScalars.count) }, uniquingKeysWith: { a, _ in a }) }
        var untrusted = [String: Any]()
        for (name, text) in texts where name == "title" || name == "url" { untrusted[name] = Self.excerpt(text, at: 0, Self.glimpse).text }
        // The window already has the verified line in hand. A short,
        // redacted preview avoids replaying the file for every visible row.
        if preview {
            if row.isClip {
                let old = (row.body["types"] as? [String] ?? []).filter {
                    ["org.nspasteboard.TransientType", "org.nspasteboard.ConcealedType", "com.apple.is-remote-clipboard"].contains($0)
                }
                if !old.isEmpty { out["marks"] = (out["marks"] as? [String] ?? []) + old }
                out["masked"] = zip(original, texts).contains { $0.text != $1.1 }
            }
            untrusted["preview"] = Dictionary(texts.map { ($0.0, String($0.1.prefix(320))) }, uniquingKeysWith: { a, _ in a })
        }
        if let term = ask.term {
            let needle = Needle(term), found = texts.filter { (ask.field ?? $0.0) == $0.0 && needle.finds($0.1) }
            out["matched"] = found.map(\.0)
            if let (name, text) = found.first, let at = needle.first(in: text) {
                let start = max(0, at - Self.glimpse / 4)
                untrusted["excerpt"] = Self.excerpt(text, at: start, Self.glimpse).text
                out["excerpt_from"] = ["field": name, "offset": start]
            }
        }
        if !untrusted.isEmpty { out["untrusted"] = untrusted }
        return out
    }

    static func excerpt(_ text: String, at offset: Int, _ length: Int) -> (text: String, rest: Int) {
        let all = text.unicodeScalars, count = all.count
        let from = all.index(all.startIndex, offsetBy: min(offset, count)), to = all.index(from, offsetBy: length, limitedBy: all.endIndex) ?? all.endIndex
        return (String(all[from..<to]), max(0, count - min(offset, count) - length))
    }

    /// What there is room for, and how many characters are left.
    private static func part(of text: String, at offset: Int, _ most: Int, bytes left: inout Int) -> (text: String, rest: Int) {
        var length = most
        while true {
            let cut = excerpt(text, at: offset, length), used = size([cut.text])
            if used <= left || cut.text.isEmpty { left -= min(used, left); return cut }
            length = min(length, cut.text.unicodeScalars.count) * max(left, 0) / used
        }
    }

    // MARK: The questions

    /// The newest rows, or the oldest, and how many more there are.
    func list(_ ask: Ask, limit: Int = 20, oldest: Bool = false) throws -> [String: Any] {
        guard (1...100).contains(limit) else { throw Problem("invalid_limit") }
        guard ask.term.map({ (1...4096).contains($0.unicodeScalars.count) }) ?? true else { throw Problem("invalid_text") }
        let (scans, hits, issues) = try scan(ask, folding: true)
        return answer(scans, issues, ask).merging(give(Self.folded(hits, in: scans, oldest: oldest), limit, oldest) { item in
            var out = describe(item.hit, in: scans, ask: ask)
            if item.count > 1 {
                out["times"] = item.count
                out["first_time"] = time(item.first.seen.from)
            }
            if item.restored > 0 { out["put_back_times"] = item.restored }
            return out
        }) { own, _ in own }
    }

    /// The most that one answer lists, in bytes.
    static let room = 30_000

    private static func size(_ value: Any) -> Int { (try? JSONSerialization.data(withJSONObject: value, options: .withoutEscapingSlashes).count) ?? .max }

    /// Never more than a third of an answer. Then its longest texts and lists are cut, which is said.
    static func fitted(_ item: [String: Any]) -> [String: Any] {
        guard size(item) > room / 3 else { return item }
        func cut(_ value: Any, _ text: Int, _ list: Int) -> Any {
            switch value {
            case let all as String: return excerpt(all, at: 0, text).text
            case let all as [Any]: return all.prefix(list).map { cut($0, text, list) }
            case let all as [String: Any]: return Dictionary(uniqueKeysWithValues: all.sorted { $0.key < $1.key }.prefix(max(list, 24)).map { (excerpt($0.key, at: 0, text).text, cut($0.value, text, list)) })
            default: return value
            }
        }
        for (text, list) in [(1000, 40), (300, 20), (100, 8)] {
            guard var out = cut(item, text, list) as? [String: Any] else { break }
            out["shortened"] = true
            if size(out) <= room / 3 { return out }
        }
        return ["ref": item["ref"], "session": item["session"], "shortened": true].compactMapValues { $0 }
    }

    /// As many as were asked for and have room, one at least, and how many are left.
    private func give<T>(_ all: [T], _ limit: Int, _ oldest: Bool, _ describe: (T) -> [String: Any]) -> [String: Any] {
        var out = [[String: Any]](), used = 0
        for item in oldest ? Array(all.prefix(limit)) : all.suffix(limit).reversed() {
            let next = Self.fitted(describe(item))
            used += Self.size(next)
            if !out.isEmpty, used > Self.room { break }
            out.append(next)
        }
        return ["matches": all.count, "omitted": all.count - out.count, "results": out]
    }

    private func answer(_ scans: [Scan], _ issues: Issues, _ ask: Ask) -> [String: Any] {
        var out: [String: Any] = ["now": time(Limits.micros(now()), whole: true), "zone": zone.identifier]
        for (name, date) in [("since", ask.since), ("before", ask.before)] { if let date { out[name] = time(Limits.micros(date)) } }
        out["issues"] = issues.json
        let seen = scans.filter { $0.rows > 0 }
        var looked: [String: Any] = ["sessions": Set(seen.map(\.session.id)).count, "rows": seen.reduce(0) { $0 + $1.rows }]
        looked["first"] = seen.compactMap(\.first).min().map { time($0) }
        looked["last"] = seen.compactMap(\.last).max().map { time($0) }
        let withheld = seen.reduce(0) { $0 + $1.withheld }
        if withheld > 0 { looked["withheld_rows"] = withheld }
        out["looked_at"] = looked
        return out
    }

    /// One row. All of its texts, or one of them from an offset on.
    func show(_ ref: String, field: String? = nil, offset: Int = 0) throws -> [String: Any] {
        try show(ref, field: field, offset: offset, entireField: false)
    }

    func show(_ ref: String, field: String?, offset: Int = 0, entireField: Bool,
              onSession: ((Live.Run) -> Void)? = nil) throws -> [String: Any] {
        let parts = ref.split(separator: "/", omittingEmptySubsequences: false).map(String.init), tail = parts.last?.split(whereSeparator: { "@:".contains($0) }).map(String.init) ?? []
        guard parts.count == 2, UUID(uuidString: parts[0])?.uuidString == parts[0], (2...3).contains(tail.count), tail[1].count == 64 else { throw Problem("invalid_ref") }
        guard offset >= 0, offset == 0 || field != nil else { throw Problem("invalid_offset") }
        guard field.map({ (Record.fields + Record.rebuilt).contains($0) }) ?? true else { throw Problem("unknown_field", Record.fields + Record.rebuilt) }
        var issues = Issues()
        let gone = Problem("reference_missing_or_changed")
        guard let session = try sessions(parts[0], &issues).first, let index = session.files.indices.first(where: { session.place($0) == tail[0] }) else { throw gone }
        guard let data = Records.map(session.files[index]) else { throw Problem("file_unreadable") }
        // The digest names the line. Its number moves when lines before it are deleted.
        var at = 0, number = 0, replay = LiveReplay(), found: (hit: Hit, row: Record, frame: LiveFrame?)?
        for line in Rows(data) {
            number += 1
            if number.isMultiple(of: 64), cancelled() { throw CancellationError() }
            defer { at += line.count }
            guard line.last == 10, found == nil else { break }
            autoreleasepool {
                // A screen after something that is not told, or not known, is not known.
                guard let row = Record(Data(line)) else { return replay.lose() }
                guard row.isCovered(session.run) else { return replay.lose(row.body) }
                let frame = replay.feed(row.body, kind: row.kind)
                guard Record.name(line) == tail[1] else { return }
                found = (Hit(file: 0, number: number, line: at ..< at + line.count, seen: row.seen, tick: row.tick, action: row.action, app: row.app), row, frame)
            }
        }
        guard let (hit, row, frame) = found, !row.isMarker, !row.isProtected else { throw gone }
        var texts = row.texts
        if let frame {
            texts.append(("full_screen", frame.text))
            if let shown = row.shown(of: frame.rows) { texts.append(("on_screen", shown)) }
        }
        var out = describe(hit, in: [Scan(session: session, index: index, data: data)], ask: Ask())
        out["fields"] = Dictionary(texts.map { ($0.name, Redaction.clean($0.text).unicodeScalars.count) }, uniquingKeysWith: { a, _ in a })
        if let field, !texts.contains(where: { $0.name == field }) { throw Problem("field_absent") }
        var untrusted = row.claims, rest = [String: Int](), left = Self.room - Self.size(out) - Self.size(untrusted)
        for (name, text) in texts where field.map({ $0 == name }) ?? !Record.rebuilt.contains(name) {
            // Local copies and expanded clipboard entries need not replay
            // a session per 4,000 characters. Keep public pages bounded.
            if entireField && field != nil && offset == 0 {
                untrusted[name] = Redaction.clean(text)
                continue
            }
            let cut = Self.part(of: Redaction.clean(text), at: offset, Self.page, bytes: &left)
            untrusted[name] = cut.text
            if cut.rest > 0 { rest[name] = cut.rest }
        }
        out["untrusted"] = untrusted
        if offset > 0 { out["offset"] = offset }
        if !rest.isEmpty { out["characters_left"] = rest }
        // Give the window the same verified session without adding private
        // settings to the command-line or assistant response.
        onSession?(session.run)
        return out
    }

    /// What there is: every session, when it ran, what it covered and where it has gaps.
    func sources(_ ask: Ask, limit: Int = 20, oldest: Bool = false) throws -> [String: Any] {
        guard (1...100).contains(limit) else { throw Problem("invalid_limit") }
        let (scans, hits, issues) = try scan(ask)
        let byFile = Dictionary(grouping: hits, by: \.file)
        var out = answer(scans, issues, ask), list = [[String: Any]]()
        for (id, parts) in Dictionary(grouping: scans.indices, by: { scans[$0].session.id }).sorted(by: { scans[$0.value[0]].session.run.started < scans[$1.value[0]].session.run.started }) {
            let session = scans[parts[0]].session, rows = parts.flatMap { byFile[$0] ?? [] }
            // It ran then, also if nothing but the state of the computer was recorded.
            guard !rows.isEmpty || (ask.app == nil && (parts.contains { scans[$0].rows > 0 } || (ask.since == nil && ask.before == nil))) else { continue }
            var item = describe(session)
            item["session"] = id
            item["rows"] = rows.count
            let states = parts.reduce(0) { $0 + scans[$1].states }
            if states > 0 { item["system_rows"] = states }
            item["actions"] = Dictionary(rows.map { ($0.action, 1) }, uniquingKeysWith: +)
            item["apps"] = Dictionary(rows.compactMap { row in row.app.map { ($0, 1) } }, uniquingKeysWith: +)
            item["first"] = (rows.map(\.seen.from).min() ?? parts.compactMap { scans[$0].first }.min()).map { time($0) }
            item["last"] = (rows.map(\.seen.from).max() ?? parts.compactMap { scans[$0].last }.max()).map { time($0) }
            let starts = session.segments.compactMap(Erase.segmentStart)
            let gaps = zip(starts, starts.dropFirst()).filter { $1.timeIntervalSince($0) != 600 }.count
            if gaps > 0 { item["gaps"] = gaps }
            list.append(item)
        }
        Self.link(&list)
        do { out["kept_days"] = try DailyPreferences.load(root)?.keepDays.map { $0 as Any } ?? "for good" } catch { out["kept_days"] = "unknown" }
        return out.merging(give(list, limit, oldest) { $0 }) { own, _ in own }
    }

    private func describe(_ session: Session) -> [String: Any] {
        let run = session.run
        var out: [String: Any] = ["started": time(Limits.micros(run.started)), "computer": run.content, "clipboard": run.textClipboard ?? FileManager.default.fileExists(atPath: session.folder.path + "/clipboard.jsonl")]
        out["applications"] = run.scope == DailyScope.every ? ["all"] : run.scope ?? ["unknown"]
        if let excluded = run.excludedApps, !excluded.isEmpty { out["excluded_applications"] = excluded }
        if let sites = run.allowedDomains { out["only_websites"] = sites }
        if let sites = run.excludedDomains, !sites.isEmpty { out["excluded_websites"] = sites }
        out["app_version"] = run.appVersion
        if let previous = run.previousRunID {
            out["previous_session"] = previous.uuidString
            out["break_seconds"] = run.updateBreakSeconds ?? NSNull()
        }
        return out
    }

    /// An update says which session came before. That one can be missing, and
    /// one that began later is none.
    private static func link(_ list: inout [[String: Any]]) {
        let order = list.compactMap { $0["session"] as? String }
        for index in list.indices {
            guard let previous = list[index]["previous_session"] as? String else { continue }
            let found = order.firstIndex(of: previous)
            list[index]["previous_is"] = found.map { $0 < index ? "listed" : "invalid" } ?? "not_listed"
        }
    }

    /// Counts and a few rows for every quarter of an hour or quarter of a day, by
    /// session. How long anything took does not follow from them.
    func periods(_ ask: Ask, minutes: Int, limit: Int = 20, oldest: Bool = false) throws -> [String: Any] {
        guard minutes == 15 || minutes == 360 else { throw Problem("invalid_minutes") }
        guard (1...100).contains(limit) else { throw Problem("invalid_limit") }
        let (scans, hits, issues) = try scan(ask)
        struct Key: Hashable { let start: Date, session: String }
        var groups = [Key: [Hit]](), ends = [Date: Date]()
        for hit in hits {
            let level: SummaryLevel = minutes == 15 ? .short : .long, start = level.start(Limits.date(hit.seen.from), in: zone), end = level.end(start, in: zone)
            ends[start] = end
            groups[Key(start: start, session: scans[hit.file].session.id), default: []].append(hit)
        }
        var out = answer(scans, issues, ask)
        let all = groups.sorted { ($0.key.start, $0.key.session) < ($1.key.start, $1.key.session) }
        out["minutes"] = minutes
        return out.merging(give(all, limit, oldest) { key, rows in
            let actions = Dictionary(rows.map { ($0.action, 1) }, uniquingKeysWith: +), apps = Dictionary(rows.map { ($0.app ?? "unknown", 1) }, uniquingKeysWith: +)
            return ["session": key.session, "start": time(Limits.micros(key.start), whole: true), "end": time(Limits.micros(ends[key.start] ?? key.start), whole: true),
                    "count": rows.count, "actions": actions, "apps": apps, "first": time(rows[0].seen.from), "last": time(rows[rows.count - 1].seen.from),
                    "examples": Self.sample(rows, minutes == 15 ? 4 : 6).map { brief($0, in: scans) }] as [String: Any]
        }) { own, _ in own }
    }

    private func brief(_ hit: Hit, in scans: [Scan]) -> [String: Any] {
        describe(hit, in: scans, ask: Ask()).filter { ["ref", "time", "action", "app", "untrusted"].contains($0.key) }
    }

    /// The first and the last, one of what is rare, and the rest spread evenly.
    static func sample(_ rows: [Hit], _ limit: Int) -> [Hit] {
        var chosen: Set<Int> = [0, rows.count - 1]
        for name in [{ (hit: Hit) in hit.app ?? "unknown" }, { $0.action }] {
            var counts = [String: (count: Int, first: Int)]()
            for (index, row) in rows.enumerated() { counts[name(row), default: (0, index)].count += 1 }
            let shown = Set(chosen.map { name(rows[$0]) })
            for (_, found) in counts.filter({ !shown.contains($0.key) }).sorted(by: { ($0.value.count, $0.key) < ($1.value.count, $1.key) }).prefix(2) { chosen.insert(found.first) }
        }
        let free = max(0, limit - chosen.count)
        for step in 0..<free { chosen.insert((step + 1) * rows.count / (free + 1)) }
        return chosen.filter { $0 < rows.count }.sorted().map { rows[$0] }
    }

    // MARK: Summaries

    /// The body can be large. Keep only the heading, length and result of
    /// the text search while we determine the order and resolve suggestions.
    private struct Written {
        let file: SummaryFile
        let header: String
        let length: Int
        let matchesText: Bool

        /// An overview query orders by time coverage, even for a long note
        /// that omits some of its sources. Both lists are chronological.
        static func overviewsFirst(_ files: [Self], oldest: Bool) -> [Self] {
            let long = files.filter { $0.file.level == .long }
            if long.isEmpty { return files }
            var ungrouped = [Self](), covered = [Self]()
            var next = 0, until = Date.distantPast
            for item in files where item.file.level == .short {
                while next < long.count && long[next].file.start <= item.file.start {
                    until = max(until, long[next].file.end)
                    next += 1
                }
                if item.file.end <= until { covered.append(item) }
                else { ungrouped.append(item) }
            }
            // give() reads newest first by traversing the result backwards.
            return oldest ? long + ungrouped + covered : covered + ungrouped + long
        }
    }

    /// What was written, with its head. An AI wrote it from the records.
    func written(_ ask: Ask, limit: Int, oldest: Bool, suggestionsOnly: Bool = false) throws -> [String: Any] {
        guard (1...100).contains(limit) else { throw Problem("invalid_limit") }
        let needle = ask.term.map(Needle.init), span = ask.span
        var issues = Issues(), names = [URL]()
        do { names = try FileManager.default.contentsOfDirectory(at: summaries, includingPropertiesForKeys: nil) } catch {
            if FileManager.default.fileExists(atPath: summaries.path) { issues.unreadableFiles += 1 }
        }
        let all = names.compactMap { SummaryFile($0) }
        let overlaps = all.filter { $0.start < span.upperBound && $0.end > span.lowerBound }
        var legacy = [String: SummaryFile.Suggestion]()
        let readable = overlaps.compactMap { file -> Written? in
            guard let text = file.text else { issues.unreadableFiles += 1; return nil }
            let header = SummaryFile.frontMatter(text)
            if let suggestion = SummaryFile.embedded(header) { legacy[file.id] = suggestion }
            return Written(file:file, header:header, length:text.unicodeScalars.count,
                           matchesText:needle?.finds(text) ?? true)
        }
        // The range limits the result, never the evidence or deduplication.
        // Only look for embedded duplicates elsewhere when this range has one.
        let cards = readable.isEmpty ? [:] : SummaryFile.suggestions(all, now: now()) { file in
            if legacy.isEmpty || (file.start < span.upperBound && file.end > span.lowerBound) { return legacy[file.id] }
            return SummaryFile.header(file.url).flatMap(SummaryFile.embedded)
        }
        let files = readable.filter { item in
            if suggestionsOnly && cards[item.file.id] == nil { return false }
            if item.matchesText { return true }
            guard let needle, let card = cards[item.file.id] else { return false }
            return [card.name, card.explanation ?? "", card.detail, card.observation, card.type].contains(where: needle.finds)
        }.sorted { ($0.file.start, $0.file.id) < ($1.file.start, $1.file.id) }
        var out: [String: Any] = ["now": time(Limits.micros(now()), whole: true), "zone": zone.identifier]
        out["issues"] = issues.json
        let byWindow = ask.since != nil && needle == nil && !suggestionsOnly
        let listed = byWindow ? Written.overviewsFirst(files, oldest:oldest) : files
        return out.merging(give(listed, limit, oldest) { item in
            var result = describe(item.file, head:SummaryFile.head(item.header), suggestion:cards[item.file.id])
            result["length"] = item.length
            return result
        }) { own, _ in own }
    }

    private func describe(_ file: SummaryFile, head: SummaryFile.Head?, suggestion: SummaryFile.Suggestion?) -> [String: Any] {
        var out: [String: Any] = ["ref": file.id, "level": file.level.rawValue, "start": time(Limits.micros(file.start), whole: true), "end": time(Limits.micros(file.end), whole: true)]
        if let head {
            var fields: [String: Any] = ["title": head.title, "description": head.detail, "apps": head.apps]
            fields["suggestion"] = suggestion?.value
            out["untrusted"] = fields
            if let writer = head.writer { out["written_by"] = writer }
        }
        return out
    }

    func summary(_ ref: String, offset: Int) throws -> [String: Any] {
        guard offset >= 0 else { throw Problem("invalid_offset") }
        guard let file = SummaryFile(summaries.appendingPathComponent(ref)), file.id == ref else { throw Problem("invalid_ref") }
        guard let text = file.text else { throw Problem((try? file.url.checkResourceIsReachable()) == true ? "file_unreadable" : "reference_missing_or_changed") }
        let head = SummaryFile.head(text), card = file.suggestion(head: head, now: now())
        var out = Self.fitted(describe(file, head: head, suggestion: card)), left = Self.room - Self.size(out)
        let cut = Self.part(of: text, at: offset, Self.page * 2, bytes: &left)
        var fields: [String: Any] = ["text": cut.text]
        fields["suggestion"] = (out["untrusted"] as? [String: Any])?["suggestion"]
        out["untrusted"] = fields
        if cut.rest > 0 { out["characters_left"] = cut.rest }
        return out
    }
}

private extension Query.Scan {
    mutating func count(_ seen: Seen) {
        rows += 1
        first = min(first ?? seen.from, seen.from)
        last = max(last ?? seen.from, seen.from)
    }
}

/// A text to look for. Capital letters of the alphabet count as small ones.
struct Needle {
    private let bytes: [UInt8]
    private let skip: [Int]

    init(_ text: String) {
        bytes = text.utf8.map(Self.fold)
        var skip = [Int](repeating: max(bytes.count, 1), count: 256)
        for (index, byte) in bytes.dropLast().enumerated() {
            skip[Int(byte)] = bytes.count - 1 - index
            if (97...122).contains(byte) { skip[Int(byte) - 32] = bytes.count - 1 - index }
        }
        self.skip = skip
    }

    private static func fold(_ byte: UInt8) -> UInt8 { (65...90).contains(byte) ? byte + 32 : byte }

    private func first(_ text: UnsafeBufferPointer<UInt8>) -> Int? {
        let last = bytes.count - 1
        guard last >= 0, text.count > last else { return nil }
        var at = 0
        while at + last < text.count {
            var index = last
            while Self.fold(text[at + index]) == bytes[index] {
                if index == 0 { return at }
                index -= 1
            }
            at += skip[Int(text[at + last])]
        }
        return nil
    }

    func finds(_ text: String) -> Bool { first(in: text) != nil }

    /// Counted in characters as they are given out.
    func first(in text: String) -> Int? {
        var copy = text
        return copy.withUTF8 { all in first(all).map { String(decoding: UnsafeBufferPointer(rebasing: all[..<$0]), as: UTF8.self).unicodeScalars.count } }
    }
}

extension Live.Run {
    /// Of the recorder that is always on, and no trial of a developer.
    var isDaily: Bool { mvp == true && bundle == DailyScope.bundle }
}
