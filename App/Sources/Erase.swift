import Foundation
import RecorderStore

/// Deletes the user's own records of a span of time for good, and nothing
/// outside it. Every row counts by the time it was observed, wherever it is
/// stored. What could not be deleted is named, never left out.
enum Erase {
    /// Up to its end, which is not part of it.
    typealias Span = Range<Date>
    static let everything: Span = .distantPast ..< .distantFuture

    struct Left: Equatable, Sendable {
        enum Reason: String, Sendable {
            case notRemoved = "could not be deleted", unreadable = "could not be read", unknownTime = "its time is unknown"
            case foreign = "the recorder did not write it"
        }
        /// Below the folder of the records.
        let place: String
        let reason: Reason
        var rows = 1
    }

    struct Result: Equatable, Sendable {
        /// Rows that are gone, or would go.
        var rows = 0
        /// Of these, the ones that also reached outside the span, such as
        /// typing that went on across its edge.
        var crossed = 0
        var left = [Left]()
    }

    /// What there was at one moment. Rows are only ever added at the end of a
    /// file, so whatever is behind this length came later.
    struct Extent: Sendable {
        fileprivate(set) var taken = Date()
        fileprivate var sessions = [String: [String: Int]]()
        /// Places that could not be looked into then.
        fileprivate var unread = [String]()
        /// The same for two that hold the same.
        var mark: String {
            Records.digest(Data((unread.sorted() + sessions.sorted { $0.key < $1.key }.flatMap { name, lengths in [name] + lengths.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" } }).joined(separator: "\n").utf8))
        }
    }

    static func extent(_ root: URL) -> Extent {
        var out = Extent()
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: root.path) else {
            if present(root) != false { out.unread.append(".") }
            return out
        }
        for name in names where UUID(uuidString: name) != nil && Records.isFolder(root.appendingPathComponent(name)) {
            let folder = root.appendingPathComponent(name), segments = folder.appendingPathComponent("segments")
            var lengths = [String: Int]()
            func note(_ place: String) {
                var info = stat()
                if lstat(folder.path + "/" + place, &info) == 0 { lengths[place] = Int(info.st_size) } else if errno != ENOENT { out.unread.append(name + "/" + place) }
            }
            for place in sidecars.union(["health.json"]).union(copies(folder)) { note(place) }
            if let all = try? files.contentsOfDirectory(atPath: segments.path) {
                for segment in all where covered(segment) != nil { note("segments/\(segment)/events.jsonl") }
            } else if present(segments) != false { out.unread.append(name + "/segments") }
            out.sessions[name] = lengths
        }
        return out
    }

    /// What an interrupted write has left next to a file.
    private static func copies(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix(".") && UUID(uuidString: String($0.dropFirst())) != nil }
    }

    static func segmentStart(_ name: String) -> Date? { names.date(from: name) }
    /// Every name of every session goes through this. It is never changed.
    nonisolated(unsafe) private static let names: DateFormatter = {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(identifier: "UTC")
        format.dateFormat = "yyyy-MM-dd'T'HH-mm-ss'Z'"
        return format
    }()

    /// An interrupted write or a repair leaves `.mac-history-update.<segment>.…` or
    /// `.mac-history-repair.<segment>.…` with the rows of that segment.
    private static func covered(_ name: String) -> Date? {
        let parts = name.components(separatedBy: ".")
        guard parts.count == 5, parts[0].isEmpty, ["mac-history-update", "mac-history-repair"].contains(parts[1]) else { return segmentStart(name) }
        return segmentStart(parts[2])
    }

    /// The caller holds the writer lock, and no session but `skipping` is open.
    /// Without `apply` everything is counted and nothing changes. One thing
    /// that cannot be deleted does not keep the others. When old records
    /// expire, files that were begun later can wait until they are old, too.
    /// With `extent`, only what was there at that moment is looked at.
    static func run(_ root: URL, _ span: Span, within extent: Extent? = nil, apply: Bool, skipping open: UUID? = nil, expiring: Bool = false) -> Result {
        var result = Result()
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: root.path) } catch {
            if present(root) != false { result.left.append(Left(place: ".", reason: .unreadable)) }
            return result
        }
        for place in extent?.unread ?? [] { result.left.append(Left(place: place, reason: .unreadable)) }
        for name in names.sorted() where UUID(uuidString: name) != nil && UUID(uuidString: name) != open {
            guard Records.isFolder(root.appendingPathComponent(name)) else { result.left.append(Left(place: name, reason: .foreign)); continue }
            guard extent == nil || extent?.sessions[name] != nil else { continue }
            let session = Session(root: root, name: name, span: span, lengths: extent?.sessions[name], apply: apply, expiring: expiring)
            session.erase()
            result.rows += session.result.rows
            result.crossed += session.result.crossed
            result.left += session.result.left.filter { left in !result.left.contains { $0.place == left.place && left.reason == .unreadable } }
        }
        return result
    }

    /// Whether one session holds anything of that time, or something that
    /// cannot be told.
    static func concerns(_ root: URL, _ id: UUID, _ span: Span, within extent: Extent? = nil) -> Bool {
        let folder = root.appendingPathComponent(id.uuidString), segments = folder.appendingPathComponent("segments")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: segments.path) else { return true }
        let places = names.filter { $0 != ".DS_Store" }.map { "segments/" + $0 + "/events.jsonl" } + sidecars
        return glance(folder, places, span, extent.map { $0.sessions[id.uuidString] ?? [:] }).contains { $0?.meets != false } || (try? PrivateFile.read(folder.appendingPathComponent("health.json"))).map { data in
            Rows(data).contains { Seen($0).map { $0.meets(Limits(span)) } != false }
        } == true
    }

    /// Nil if it cannot be told.
    private static func present(_ file: URL) -> Bool? {
        var info = stat()
        if lstat(file.path, &info) == 0 { return true }
        return errno == ENOENT ? false : nil
    }

    /// Files with one row per line, next to the segments.
    fileprivate static let sidecars: Set<String> = ["clipboard.jsonl", "system.jsonl", "health.jsonl"]
    /// The files of a segment.
    private static let parts: Set<String> = ["events.jsonl", "metadata.json", "observed-through.json"]

    // MARK: One session

    private final class Session {
        let root: URL, name: String, span: Span, lengths: [String: Int]?, apply: Bool, expiring: Bool
        var result = Result()
        var folder: URL { root.appendingPathComponent(name) }
        private var files: FileManager { .default }

        init(root: URL, name: String, span: Span, lengths: [String: Int]?, apply: Bool, expiring: Bool) {
            (self.root, self.name, self.span, self.lengths, self.apply, self.expiring) = (root, name, span, lengths, apply, expiring)
        }

        /// How much of a file there was, or nil if there was none.
        private func length(_ place: String) -> Int? { lengths.map { $0[place] } ?? .max }

        private func leave(_ place: String, _ reason: Left.Reason, _ rows: Int = 1) {
            result.left.append(Left(place: place.isEmpty ? name : name + "/" + place, reason: reason, rows: rows))
        }

        /// Counts what went only once it has gone.
        private func count(_ rows: Int, _ crossed: Int = 0, at place: String, _ delete: () throws -> Void) {
            do {
                if apply { try delete() }
                result.rows += rows
                result.crossed += crossed
            } catch { leave(place, .notRemoved, max(rows, 1)) }
        }

        func erase() {
            let started = (try? PrivateFile.read(folder.appendingPathComponent("run.json"))).flatMap { try? JSONDecoder().decode(Live.Run.self, from: $0) }?.started
            var touched = eraseSegments()
            for place in Erase.sidecars.sorted() + Erase.copies(folder).sorted() { touched = eraseLines(place, started) || touched }
            touched = eraseState(started) || touched
            guard touched || span == Erase.everything, apply, result.left.isEmpty else { return }
            // Without anything but its own description it is no session any more.
            let segments = folder.appendingPathComponent("segments")
            guard let rest = try? files.contentsOfDirectory(atPath: folder.path),
                  !rest.contains("segments") || (try? files.contentsOfDirectory(atPath: segments.path)).map({ Set($0).isSubset(of: [".DS_Store"]) }) == true else { return }
            let others = Set(rest).subtracting(["run.json", "segments", ".DS_Store"])
            guard others.isDisjoint(with: Erase.sidecars.union(Erase.copies(folder)).union(["health.json"])) else { return }
            for other in others.sorted() { leave(other, .foreign) }
            guard others.isEmpty else { return }
            do { try files.removeItem(at: folder) } catch { leave("", .notRemoved) }
        }

        /// True if there was something to delete.
        private func eraseSegments() -> Bool {
            let segments = folder.appendingPathComponent("segments")
            guard Erase.present(segments) != false else { return false }
            guard Records.isFolder(segments) else { leave("segments", .foreign); return false }
            guard let all = try? files.contentsOfDirectory(atPath: segments.path) else { leave("segments", .unreadable); return true }
            let names = all.filter { name in
                name != ".DS_Store" && (Erase.covered(name) == nil || length("segments/\(name)/events.jsonl") != nil) && !(expiring && Erase.covered(name).map { $0 >= span.upperBound } == true)
            }.sorted { ($0.hasPrefix(".") ? 1 : 0, $0) < ($1.hasPrefix(".") ? 1 : 0, $1) }
            let places = names.map { "segments/\($0)/events.jsonl" }, events = places.map(folder.appendingPathComponent)
            let seen = zip(names, Erase.glance(folder, places, span, lengths)).map { Records.isFolder(segments.appendingPathComponent($0)) ? $1 : nil }
            var touched = false
            for (name, look) in zip(names, seen) where look == nil || Erase.covered(name) == nil {
                leave("segments/" + name, Erase.covered(name) == nil || !Records.isFolder(segments.appendingPathComponent(name)) ? .foreign : .unreadable)
            }
            var plan = [(name: String, cut: Cut)]()
            for (index, name) in names.enumerated() {
                guard let look = seen[index], let start = Erase.covered(name) else { continue }
                if look.rows == 0 {
                    // It holds nothing but the count of what was held back.
                    if start >= span.lowerBound, start.addingTimeInterval(600) <= span.upperBound { touched = remove(name, 0, 0) || touched }
                    continue
                }
                guard look.meets else { continue }
                guard let data = try? PrivateFile.read(events[index]) else { leave("segments/" + name, .unreadable); continue }
                var screens: Screens? = Screens()
                // A row is stored in the file of its own second. That is all a
                // line without a time says about it.
                let cut = Cut(data, span, upTo: length(places[index]) ?? 0, first: start, last: start.addingTimeInterval(600), screens: &screens)
                if cut.removed + cut.unknown > 0 { plan.append((name, cut)) }
            }
            for (name, cut) in plan {
                let place = "segments/" + name, hidden = name.hasPrefix(".")
                if cut.unknown > 0 { leave(place, .unknownTime, cut.unknown) }
                guard cut.removed > 0 else { continue }
                touched = true
                // The hidden ones repeat the rows of another.
                let rows = hidden ? 0 : cut.removed, crossed = hidden ? 0 : cut.crossed
                if cut.kept.isEmpty { _ = remove(name, rows, crossed) } else { count(rows, crossed, at: place) { try replace(name, cut) } }
            }
            return touched
        }

        private func replace(_ name: String, _ cut: Cut) throws {
            let segments = folder.appendingPathComponent("segments")
            if name.hasPrefix(".") { try PrivateFile.replace(segments.appendingPathComponent(name + "/events.jsonl"), with: cut.kept) }
            else { try SegmentEdit.replace(in: segments, name: name, events: cut.kept, count: cut.rows) }
        }

        /// A whole segment, but nothing in it that the recorder did not write.
        private func remove(_ name: String, _ rows: Int, _ crossed: Int) -> Bool {
            let place = "segments/" + name, segment = folder.appendingPathComponent(place)
            let others = ((try? files.contentsOfDirectory(atPath: segment.path)) ?? []).filter { !Erase.parts.contains($0) && $0 != ".DS_Store" }
            for other in others { leave(place + "/" + other, .foreign) }
            count(rows, crossed, at: place) {
                guard others.isEmpty else {
                    for part in Erase.parts where unlink(segment.appendingPathComponent(part).path) != 0 && errno != ENOENT { throw PrivateFile.invalid }
                    return
                }
                try files.removeItem(at: segment)
            }
            return true
        }

        private func eraseLines(_ place: String, _ started: Date?) -> Bool {
            let file = folder.appendingPathComponent(place)
            guard Erase.present(file) != false, let length = length(place) else { return false }
            guard let data = try? PrivateFile.read(file), let last = Erase.changed(file) else { leave(place, .unreadable); return true }
            var none: Screens?
            let cut = Cut(data, span, upTo: length, first: started ?? .distantPast, last: last, screens: &none)
            if cut.unknown > 0 { leave(place, .unknownTime, cut.unknown) }
            guard cut.removed > 0 else { return false }
            count(place == "clipboard.jsonl" || place == "system.jsonl" ? cut.removed : 0, at: place) {
                guard !cut.kept.isEmpty else { return try files.removeItem(at: file) }
                try PrivateFile.replace(file, with: cut.kept)
                // Says how late its last line can be.
                try? files.setAttributes([.modificationDate: last], ofItemAtPath: file.path)
            }
            return true
        }

        /// The last state goes back to the last one that stays and that a
        /// reader can use.
        private func eraseState(_ started: Date?) -> Bool {
            let place = "health.json", file = folder.appendingPathComponent(place)
            guard Erase.present(file) != false, length(place) != nil else { return false }
            guard let data = try? PrivateFile.read(file), let last = Erase.changed(file) else { leave(place, .unreadable); return true }
            let limits = Limits(span), states = (try? PrivateFile.read(folder.appendingPathComponent("health.jsonl"))) ?? Data()
            // Its line is still among the others, so it came later.
            guard lengths == nil || Rows(states).allSatisfy({ $0.dropLast() != data }) else { return false }
            var none: Screens?
            let cut = Cut(data, span, first: started ?? .distantPast, last: last, screens: &none)
            if cut.unknown > 0 { leave(place, .unknownTime) }
            guard cut.removed > 0 else { return false }
            let before = Rows(states).filter { line in
                Seen(line).map { !$0.meets(limits) } == true && (try? JSONDecoder().decode(DailyUpdate.Heartbeat.self, from: line)) != nil
            }.last
            count(0, at: place) {
                if let before { try PrivateFile.replace(file, with: before) } else { try files.removeItem(at: file) }
            }
            return true
        }
    }

    // MARK: Lines and their times

    private static func changed(_ file: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    private struct Glance { var rows = 0, meets = false }

    /// A first look at whole files, several at a time. Nil for one that cannot
    /// be read.
    private static func glance(_ folder: URL, _ places: [String], _ span: Span, _ lengths: [String: Int]? = nil) -> [Glance?] {
        let limits = Limits(span), files = places.map(folder.appendingPathComponent)
        return zip(files, Records.each(files) { index, data in
            var look = Glance(), end = 0
            let length = lengths.map { $0[places[index]] ?? 0 } ?? .max
            for line in Rows(data) {
                look.rows += 1
                end += line.count
                if !look.meets, end <= length { look.meets = Seen(line).map { $0.meets(limits) } ?? true }
            }
            return look
        }).map { file, look in look ?? (sidecars.contains(file.lastPathComponent) && present(file) == false ? Glance() : nil) }
    }

    // MARK: What stays

    /// Only what began to be observed in that time and may be told, each row
    /// as `told` gives it. What cannot be placed is left out as well.
    static func part(of data: Data, _ window: Span, told: (Data) -> Data?) -> (rows: Data, seen: [Seen]) {
        let limits = Limits(window), lines = Array(Rows(data)), times = lines.map { line in Seen(line).flatMap { (limits.from..<limits.to).contains($0.from) ? $0 : nil } }
        guard times.contains(where: { $0 != nil }) else { return (Data(), []) }
        var screens = Screens(), out = Data(), seen = [Seen]()
        for (line, time) in zip(lines, times) {
            autoreleasepool {
                let stays = time != nil && told(line) != nil, new = screens.feed(line, gone: !stays)
                guard stays, let time, let row = told(new) else { return }
                out.append(row)
                seen.append(time)
            }
        }
        return (out, seen)
    }

    /// What stays of a file. Every line that stays keeps its bytes, but for a
    /// screen that was stored as the difference from one that is gone.
    private struct Cut {
        var kept = Data()
        /// Rows that stay, rows that go, and lines that cannot be placed.
        var rows = 0, removed = 0, crossed = 0, unknown = 0

        /// Lines that end behind `length` came later and stay.
        init(_ data: Data, _ span: Span, upTo length: Int = .max, first: Date, last: Date, screens: inout Screens?) {
            let limits = Limits(span), lines = Array(Rows(data)), times = lines.map { Seen($0) }
            // Lines are only ever added at the end. One that says nothing about
            // its time was written between its neighbours. The time of the next
            // row may be the end of the span, which is not part of it.
            var next = [Int64](repeating: 0, count: lines.count), later = Limits.micros(last)
            for index in lines.indices.reversed() {
                next[index] = later
                if let time = times[index] { later = time.from + 1 }
            }
            var gone = [Bool](), before = Limits.micros(first), end = 0
            for index in lines.indices {
                end += lines[index].count
                if end > length { gone.append(false) } else if let time = times[index] {
                    gone.append(time.meets(limits))
                    if gone[index], time.reachesOut(limits) { crossed += 1 }
                    before = time.to
                } else {
                    let from = min(before, next[index]), to = max(before, next[index])
                    gone.append(from >= limits.from && to <= limits.to)
                    if !gone[index], from < limits.to, to > limits.from { unknown += 1 }
                }
            }
            removed = gone.lazy.filter { $0 }.count
            if removed == lines.count { return }
            guard removed > 0 else {
                kept = data
                rows = lines.lazy.filter { Records.row($0) != nil }.count
                return
            }
            for (index, line) in lines.enumerated() {
                autoreleasepool {
                    let new = screens?.feed(line, gone: gone[index]) ?? line
                    guard !gone[index] else { return }
                    if Records.row(line) != nil { rows += 1 }
                    kept.append(new)
                }
            }
        }
    }

    /// Screens follow each other as differences. The first one that stays
    /// after one that is gone is stored whole.
    private struct Screens {
        private var replay = LiveReplay(), nodes = [String: Any](), broken = Set<String>()

        mutating func feed(_ line: Data, gone: Bool) -> Data {
            guard var row = Records.row(line), let kind = row["kind"] as? String else { replay.lose(); return line }
            let frame = replay.feed(row, kind: kind)
            guard row["ax"] != nil || row["localAXOmission"] != nil else { return line }
            let app = row["app"] as? [String: Any], window = row["window"] as? [String: Any]
            let key = "\(app?["processIdentifier"] ?? "") \(window?["windowID"] ?? "") \(app?["bundleIdentifier"] ?? "")"
            if row["localAXNodesUnchanged"] == nil { nodes[key] = row["localAXNodes"] }
            if gone { broken.insert(key); return line }
            guard broken.remove(key) != nil, let frame, (row["ax"] as? [String: Any])?["mode"] as? String != "fullTree" else { return line }
            row["ax"] = ["mode": "fullTree", "text": frame.text]
            row["localAXNodesUnchanged"] = nil
            row["localAXNodes"] = nodes[key]
            row["was"] = nil
            guard let whole = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes]) else { return line }
            // References name a row by the digest of its line. The old name
            // goes with the new text, and with no other.
            return whole.dropLast() + Data(#","was":"\#(Records.digest(line)):\#(Records.digest(whole))"}"#.utf8) + (line.last == 10 ? Data([10]) : Data())
        }
    }
}
