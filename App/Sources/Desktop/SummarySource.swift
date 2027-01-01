import Foundation
import Darwin

/// Only headings and the source file's identity are held in the list. A
/// file retains its own reference even when several share a time window.
struct Note: Identifiable, Hashable, Sendable {
    let file: SummaryFile
    fileprivate let mark: Notes.Mark?
    let readable: Bool
    var url: URL { file.url }
    let id: String
    init(file: SummaryFile, mark: Notes.Mark?, readable: Bool) {
        self.file = file
        self.mark = mark
        self.readable = readable
        id = file.id
    }
    var start: Date { file.start }
    var end: Date { file.end }
    var long: Bool { file.level == .long }
    var parts: Set<Date>? { file.parts }
    var writer: String? { file.head?.writer }
    var apps: [String] { file.head?.apps ?? [] }
    var title: String {
        guard readable else { return L("无法读取摘要", "Summary unavailable") }
        return file.head?.title ?? (long ? L("无标题汇总", "Untitled overview") : L("无标题摘要", "Untitled summary"))
    }
    var detail: String {
        readable ? (file.head?.detail ?? "") : L("文件可能已移除或无权访问，请刷新后重试。", "File missing or inaccessible. Refresh to try again.")
    }
    var body: String { Notes.body(self) ?? "" }
    static func == (a: Note, b: Note) -> Bool { a.file == b.file && a.mark == b.mark && a.readable == b.readable }
    func hash(into hasher: inout Hasher) { hasher.combine(url); hasher.combine(mark) }
    func holds(_ short: Note) -> Bool {
        long && readable && !short.long && start <= short.start && short.end <= end && file.holds(short.file)
    }
}

enum Notes {
    /// A write can replace the contents without changing the file's name.
    struct Mark: Hashable {
        let inode: ino_t
        let size: off_t
        let seconds, nanos: Int
        init?(_ file: URL) {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }
    private static let bodies: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 32
        cache.totalCostLimit = 2_000_000
        return cache
    }()

    static func invalidate() { bodies.removeAllObjects() }

    /// The window already owns the sorted headings. Check each file against
    /// that immutable snapshot. Never trust a directory date for edits made
    /// in place. Returning nil also avoids sorting and replacing an equal list.
    static func changes(in folder: URL, from previous: NoteIndex) throws -> NoteIndex? {
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return previous.all.isEmpty ? nil : NoteIndex() }

        var current = [Note](), changed = false
        current.reserveCapacity(files.count)
        for url in files {
            try Task.checkCancellation()
            guard url.pathExtension == "md" else { continue }
            let mark = Mark(url), old = previous[url.lastPathComponent]
            if let old, old.url == url, mark != nil, old.mark == mark, old.readable {
                current.append(old)
                continue
            }
            guard var file = SummaryFile(url) else { continue }
            let header = SummaryFile.header(url)
            file.head = header.flatMap(SummaryFile.head)
            let next = Note(file: file, mark: mark, readable: header != nil)
            if old != next { changed = true }
            current.append(next)
        }
        guard changed || previous.all.count != current.count else { return nil }
        current.sort { ($0.start, $0.id) > ($1.start, $1.id) }
        return NoteIndex(newestFirst: current)
    }

    /// The reader, search and local topic view ask for text only when needed.
    /// A deleted or replaced file must not surface from a cached search hit.
    static func body(_ note: Note) -> String? {
        guard let mark = note.mark, note.readable, mark == Mark(note.url) else { return nil }
        let key = "\(note.url.path)#\(mark.inode)/\(mark.size)/\(mark.seconds)/\(mark.nanos)" as NSString
        if let text = bodies.object(forKey: key) { return text as String }
        guard let text = note.file.text, mark == Mark(note.url) else { return nil }
        let result: String
        if text.hasPrefix("---\n"), let close = text.range(of: "\n---\n") {
            result = String(text[close.upperBound...])
        } else { result = text }
        bodies.setObject(result as NSString, forKey: key, cost: result.utf8.count)
        return result
    }

    /// Filtering preserves the order already established by load.
    static func timeline(_ all: [Note]) -> [Note] {
        let longs = SummaryFile.Longs(all.filter { $0.long && $0.readable }.map(\.file))
        return all.filter { !longs.hides($0.file) }
    }
}
