import Darwin
import Foundation

/// One written summary. The window comes from the file name and everything
/// shown comes from the YAML head.
struct SummaryFile: Identifiable, Equatable {
    struct Suggestion: Equatable {
        let type, name, detail: String
        var weekdays = [Int]()
        var references = [String]()
        var explanation: String?
        var english = false
        var evidence: String {
            guard !references.isEmpty else { return "" }
            if english { return references.count == 1 ? "1 summary linked." : "\(references.count) summaries linked." }
            return "附 \(references.count) 份摘要。"
        }
        var observation: String {
            guard !weekdays.isEmpty else { return "" }
            if english {
                let names = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"]
                let days = weekdays.map { names[$0] }.formatted(.list(type: .and).locale(Locale(identifier: "en")))
                return "You did this on \(days) in each of the last two consecutive weeks on record."
            }
            let names = ["周一", "周二", "周三", "周四", "周五", "周六", "周日"]
            return "最近两个有记录的相邻周都在" + weekdays.map { names[$0] }.joined(separator: "、") + "做过。"
        }
        var value: [String: Any] {
            var out: [String: Any] = ["type": type, "name": name, "description": detail]
            if let explanation { out["explanation"] = explanation }
            if !references.isEmpty { out["references"] = references }
            if !observation.isEmpty { out["observation"] = observation }
            return out
        }
    }
    struct Head: Equatable {
        let title, detail: String
        let apps: [String]
        var suggestion: Suggestion?
        /// Who wrote it. Nil where the file does not say.
        var writer: String?
    }
    let url: URL
    let level: SummaryLevel
    let start: Date
    /// By the clock of the zone in which it was written, which a long one says itself.
    let end: Date
    /// The beginnings of the short ones that a long one was written from. Nil
    /// where the file does not say.
    let parts: Set<Date>?
    var head: Head?
    let id: String
    /// Present when the header determined the window or the displayed
    /// title. Never join that metadata to a different version of the body.
    let revision: Revision?
    /// Replacing a file can leave its size and modification time intact.
    /// The window and the reader use the same identity, even across edits
    /// in place. Keep no content or paths in the window cache.
    struct Revision: Hashable {
        let device: dev_t
        let inode: ino_t
        let size: off_t
        let seconds, nanos: Int
        init?(_ url: URL) {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { return nil }
            self.init(info)
        }
        fileprivate init?(_ info: stat) {
            guard info.st_mode & S_IFMT == S_IFREG else { return nil }
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
        var key: NSString { "\(device)/\(inode)/\(size)/\(seconds)/\(nanos)" as NSString }
    }

    /// The check and the read refer to the same open file. A link at
    /// this path can never redirect a header or body read.
    var text: String? {
        guard level != .long || revision != nil else { return nil }
        return Self.read(url, headerOnly:false, matching:revision)
    }
    static func header(_ url: URL) -> String? { read(url, headerOnly:true) }

    private static func read(_ url: URL, headerOnly: Bool, matching revision: Revision? = nil) -> String? {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor:fd, closeOnDealloc:true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, let initial = Revision(info),
              revision == nil || initial == revision else { return nil }
        do {
            let data = try headerOnly ? readHeader(file) : file.readToEnd() ?? Data()
            guard fstat(fd, &info) == 0, Revision(info) == initial else { return nil }
            return String(data:data, encoding:.utf8)
        } catch { return nil }
    }

    private static func readHeader(_ file: FileHandle) throws -> Data {
        let delimiter = Data("\n---\n".utf8)
        var data = Data()
        while let chunk = try file.read(upToCount:2048), !chunk.isEmpty {
            let from = max(0, data.count - delimiter.count + 1)
            data.append(chunk)
            if let close = data.range(of:delimiter, in:from..<data.count) { return data.prefix(close.upperBound) }
            if !data.starts(with: "---\n".utf8) { break }
        }
        return data
    }

    private static let pattern = try! NSRegularExpression(
        pattern: #"^(\d{4}-\d\d-\d\dT\d\d-\d\d-\d\d)-[A-Za-z]+-(15min|6h)-memory-summary\.md$"#)

    static func identify(_ url: URL) -> (level: SummaryLevel, start: Date)? {
        let name = url.lastPathComponent as NSString
        guard let found = Self.pattern.firstMatch(in: name as String, range: NSRange(location: 0, length: name.length)),
              let start = Erase.segmentStart(name.substring(with: found.range(at: 1)) + "Z"),
              let level = SummaryLevel(rawValue: name.substring(with: found.range(at: 2))) else { return nil }
        return (level, start)
    }

    private init(_ url: URL, _ identity: (level:SummaryLevel, start:Date),
                 revision: Revision?, window: Window?, head: Head? = nil) {
        self.url = url
        self.revision = revision
        id = url.lastPathComponent
        (level, start) = identity
        (end, parts) = (window?.end ?? level.end(start), window?.parts)
        self.head = head
    }

    init?(_ url: URL) {
        guard let identity = Self.identify(url) else { return nil }
        let revision = identity.level == .long ? Revision(url) : nil
        let window = revision.flatMap { Self.window(url, revision:$0) }
        self.init(url, identity, revision:revision, window:window)
    }

    /// A malformed header and an unreadable file mean different things in
    /// the desktop list. A single read supplies both the window and heading.
    static func preview(_ url: URL, revision: Revision?) -> (file: Self, readable: Bool)? {
        guard let identity = identify(url) else { return nil }
        guard let revision, let text = read(url, headerOnly:true, matching:revision) else {
            return (Self(url, identity, revision:revision, window:nil), false)
        }
        let window = identity.level == .long ? Window(text) : nil
        if let window { windows.setObject(window, forKey:revision.key) }
        return (Self(url, identity, revision:revision, window:window, head:head(text)), true)
    }

    /// A long summary says which quarters it covers. The scheduler often
    /// needs only these dates. Cache them by file revision, with a bound.
    private final class Window {
        let end: Date?
        let parts: Set<Date>?
        init(_ text: String) {
            let head = text.components(separatedBy:"\n---").first ?? ""
            let fields = head.components(separatedBy:"\n")
            func value(_ name: String) -> String? {
                fields.first { $0.hasPrefix(name + ": ") }.map { String($0.dropFirst(name.count + 2)) }
            }
            let stamps = ISO8601DateFormatter()
            end = value(until).flatMap(stamps.date)
            parts = value(from).map { list in
                Set(list.split { !($0.isLetter || $0.isNumber || "-:".contains($0)) }
                    .compactMap { stamps.date(from:String($0)) })
            }
        }
    }

    private static let windows: NSCache<NSString, Window> = {
        let cache = NSCache<NSString, Window>()
        cache.countLimit = 4096
        return cache
    }()

    private static func window(_ url: URL, revision: Revision) -> Window? {
        if let hit = windows.object(forKey:revision.key) { return hit }
        guard let text = read(url, headerOnly:true, matching:revision) else { return nil }
        let result = Window(text)
        windows.setObject(result, forKey:revision.key)
        return result
    }

    private static func prefix(_ start: Date) -> String {
        SummaryInput.stamp(start).replacingOccurrences(of:":", with:"-").dropLast() + "-"
    }

    static func name(_ level: SummaryLevel, _ start: Date) -> String {
        let letters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
        let tag = String((0..<4).map { _ in letters.randomElement()! })
        return prefix(start) + "\(tag)-\(level.rawValue)-memory-summary.md"
    }

    /// The ones of a window. Throws where they cannot be looked for.
    static func find(_ folder: URL, _ level: SummaryLevel, _ start: Date) throws -> [SummaryFile] {
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        // A single write or deletion concerns one exact window. Avoid
        // parsing unrelated timestamps or opening other long summaries.
        let prefix = Self.prefix(start), suffix = "-\(level.rawValue)-memory-summary.md"
        let names = try FileManager.default.contentsOfDirectory(atPath:folder.path)
        return names.lazy.filter { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }
            .compactMap { SummaryFile(folder.appendingPathComponent($0)) }
            .filter { $0.level == level && $0.start == start }.sorted { $0.id < $1.id }
    }

    static func list(_ folder: URL, reading: Bool = false) -> [SummaryFile] {
        ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .compactMap { reading ? preview($0, revision:Revision($0))?.file : SummaryFile($0) }
            .sorted { $0.start < $1.start }
    }

    /// Old summaries may have a suggestion embedded in the Markdown header.
    /// Most have none. Don't parse the full header just to rule that out.
    static func embedded(_ text: String) -> Suggestion? {
        guard text.contains("suggestion:") || text.contains("suggestion.") else { return nil }
        return head(text)?.suggestion
    }

    /// A damaged body cannot own a suggestion. Only a candidate with an
    /// embedded card warrants a full read outside the requested interval.
    var embeddedSuggestion: Suggestion? {
        guard let header = Self.header(url), Self.embedded(header) != nil else { return nil }
        return text.flatMap(Self.embedded)
    }

    /// Prefer a visible owner for duplicate legacy suggestions. A unique
    /// suggestion in a folded short note remains queryable on its own file.
    static func suggestions(_ files: [SummaryFile], now: Date,
                            legacy: (SummaryFile) -> Suggestion? = { $0.head?.suggestion }) -> [String: Suggestion] {
        var found = WorkflowBatch.suggestions(files, now: now)
        let long = Longs(files)
        var names = Set(found.values.map(\.name))
        let old = files.compactMap { file -> (file: SummaryFile, card: Suggestion, visible: Bool)? in
            guard file.start <= now, found[file.id] == nil, let card = legacy(file) else { return nil }
            let visible = !long.hides(file)
            return (file, card, visible)
        }.sorted {
            if $0.visible != $1.visible { return $0.visible }
            return ($0.file.start, $0.file.id) > ($1.file.start, $1.file.id)
        }
        for item in old where names.insert(item.card.name).inserted { found[item.file.id] = item.card }
        return found
    }

    /// Most files have neither an embedded suggestion nor a proposal.
    func suggestion(head: Head?, now: Date) -> Suggestion? {
        guard let head else { return nil }
        if head.suggestion != nil {
            let files = Self.list(url.deletingLastPathComponent())
            return Self.suggestions(files, now: now, legacy: { $0.embeddedSuggestion })[id]
        }
        return WorkflowBatch.suggestion(self, now: now)
    }

    /// Whether that one went into this one, as far as it says so.
    func holds(_ short: SummaryFile) -> Bool { parts?.contains(short.start) != false }

    /// The long ones, to be looked up by time.
    struct Longs {
        private let all: [SummaryFile]
        init(_ files: [SummaryFile]) { all = files.filter { $0.level == .long }.sorted { $0.start < $1.start } }
        func hides(_ file: SummaryFile) -> Bool {
            file.level != .long && around(file).contains { file.end <= $0.end && $0.holds(file) }
        }
        /// Those in whose time that one begins.
        func around(_ file: SummaryFile) -> [SummaryFile] {
            var low = 0, high = all.count
            while low < high { let middle = (low + high) / 2; if all[middle].start <= file.start { low = middle + 1 } else { high = middle } }
            // None is longer than that, also when the clocks change.
            return all[..<low].reversed().prefix { $0.start > file.start.addingTimeInterval(-36_000) }.filter { file.start < $0.end }
        }
    }

    /// Copy the front matter only. A final delimiter without a newline is
    /// valid too. Never keep a slice backed by the entire Markdown body.
    static func frontMatter(_ text: String) -> String {
        guard text.hasPrefix("---\n") else { return "" }
        if let close = text.range(of:"\n---\n") { return String(text[..<close.upperBound]) }
        return text.hasSuffix("\n---") ? text : ""
    }

    static func head(_ text: String) -> Head? {
        let lines = frontMatter(text).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.first == "---", let close = lines.dropFirst().firstIndex(of: "---") else { return nil }
        func plain(_ raw: Substring) -> String {
            var value = raw.trimmingCharacters(in: .whitespaces)
            for mark in ["\"", "'"] where value.count >= 2 && value.hasPrefix(mark) && value.hasSuffix(mark) {
                value = String(value.dropFirst().dropLast())
                if mark == "\"" { value = value.replacingOccurrences(of: "\\\"", with: "\"") }
            }
            return value
        }
        var fields = [String: String](), section = "", apps = [String]()
        for line in lines[1..<close] {
            let inner = line.hasPrefix(" ") || line.hasPrefix("-")
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if inner, section == "applications", trimmed.hasPrefix("-") { apps.append(plain(trimmed.dropFirst())); continue }
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let name = String(trimmed[..<colon])
            let value = plain(trimmed[trimmed.index(after: colon)...])
            if !inner { section = name }
            fields[inner ? section + "." + name : name] = value
        }
        if let list = fields["applications"], list.hasPrefix("["), list.hasSuffix("]") {
            apps = list.dropFirst().dropLast().split(separator: ",").map(plain).filter { !$0.isEmpty }
        } else if apps.isEmpty { return nil }
        guard let title = fields["title"], !title.isEmpty, let detail = fields["description"], !detail.isEmpty else { return nil }
        var head = Head(title: title, detail: detail, apps: apps, writer: fields[by])
        if let type = fields["suggestion.type"], ["skill", "automation"].contains(type),
           let name = fields["suggestion.name"], !name.isEmpty,
           let about = fields["suggestion.description"], !about.isEmpty {
            head.suggestion = Suggestion(type: type, name: name, detail: about)
        }
        return head
    }

    private static let by = "written_by", until = "window_end", from = "written_from"
    /// With what the app knows about it at the end of the head: who wrote it,
    /// and for a long one until when it goes and which short ones went into
    /// it. That is not up to the AI.
    static func signed(_ text: String, by writer: String, until end: Date? = nil, from parts: [SummaryFile] = []) -> String {
        var lines = text.components(separatedBy: "\n")
        guard lines.first == "---", let close = lines.dropFirst().firstIndex(of: "---") else { return text }
        let name = String(writer.map { $0.isNewline || "\"\\".contains($0) ? " " : $0 }.prefix(160))
        lines.insert(contentsOf: [by + ": \"\(name)\""] + (end.map { [until + ": " + SummaryInput.stamp($0), from + ": [" + Set(parts.map(\.start)).sorted().map(SummaryInput.stamp).joined(separator: ", ") + "]"] } ?? []), at: close)
        // A suggestion on a newly written note goes through cross-window
        // review only. Existing notes and everything in the body stay intact.
        var dropping = false
        let fields = lines[1..<close].filter { line in
            if !line.isEmpty, !line.hasPrefix(" "), !line.hasPrefix("\t") {
                dropping = line.hasPrefix("suggestion:") || line.hasPrefix("suggestion.")
            }
            return !dropping && ![by, until, from].contains(where: line.hasPrefix)
        }
        lines.replaceSubrange(1..<close, with: fields)
        return lines.joined(separator: "\n")
    }

    /// The list of sources with nothing in it that was not there. A name of
    /// which a part is missing or a guess is put right where only one fits.
    static func cited(_ text: String, notes: Set<String>, records: [String]) -> String {
        var inside = false
        return text.components(separatedBy: "\n").compactMap { line -> String? in
            if line.hasPrefix("## ") { inside = line.trimmingCharacters(in: .whitespaces) == "## Citations" }
            guard inside else { return line }
            if let found = line.firstMatch(of: #/(\d{4}-\d\d-\d\dT\d\d-\d\d-\d\d)[^\/`\s]*?(15min|6h)-memory-summary\.md/#) {
                if notes.contains(String(found.0)) { return line }
                let fits = notes.filter { $0.hasPrefix(found.1 + "-") && $0.hasSuffix("-\(found.2)-memory-summary.md") }
                return fits.count == 1 ? line.replacingCharacters(in: found.range, with: fits.first!) : nil
            }
            // A file of records is named by its place.
            if line.contains("/"), line.contains(".jsonl") { return records.contains(where: line.contains) ? line : nil }
            return line
        }.joined(separator: "\n")
    }

    /// What has to be there before an answer counts as a summary.
    static func valid(_ text: String) -> Bool {
        guard head(text) != nil else { return false }
        var parts = [String: Bool](), name = ""
        for line in text.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
            if line.hasPrefix("## ") { name = line; parts[name] = parts[name] ?? false } else if !line.hasPrefix("#") { parts[name] = true }
        }
        // Headings with nothing under them say nothing.
        return parts["## Memory summary"] == true && parts["## Recording summary"] == true && parts["## Citations"] != nil
    }
}
