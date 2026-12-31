import Foundation
import RecorderCapture

/// Materialize the local recorder's numbered AX rows, in file order, before
/// sorting or filtering events. Pages share their storage across small edits.
struct LiveFrame {
    private static let pageSize = 128
    private var pages = [[String]]()
    private(set) var count = 0

    /// The whole tree as one text, as the recorder writes it.
    var text: String { CompactTree.text(pages.joined()) }
    var rows: [String] { Array(pages.joined()) }

    private enum Invalid: Error { case frame }
    private static func number(_ digits: Substring.UTF8View) throws -> Int {
        guard (1...9).contains(digits.count), digits.count == 1 || digits.first != 48,
              digits.allSatisfy({ (48...57).contains($0) }),
              let result = Int(String(decoding: digits, as: UTF8.self)), result < 100_000
        else { throw Invalid.frame }
        return result
    }

    private mutating func truncate(_ text: Substring.UTF8View) throws {
        // Events.swift emits one contiguous tail removal. Never expand an
        // arbitrary range supplied by a damaged or foreign file.
        let bounds = text.split(separator: 45, omittingEmptySubsequences: false)
        guard (1...2).contains(bounds.count) else { throw Invalid.frame }
        let first = try Self.number(bounds[0])
        let last = try Self.number(bounds[bounds.count - 1])
        guard first <= last, last == count - 1 else { throw Invalid.frame }
        let needed = (first + Self.pageSize - 1) / Self.pageSize
        pages.removeLast(pages.count - needed)
        if first % Self.pageSize != 0 {
            let n = pages[needed - 1].count - first % Self.pageSize
            pages[needed - 1].removeLast(n)
        }
        count = first
    }

    private mutating func put(_ slot: Int, add: Bool, text: String) throws {
        let page = slot / Self.pageSize, index = slot % Self.pageSize
        if add {
            guard slot == count else { throw Invalid.frame }
            if index == 0 { pages.append([]) }
            pages[page].append(text)
            count += 1
        } else {
            guard slot < count else { throw Invalid.frame }
            pages[page][index] = text
        }
    }

    /// Positions count rows of the frame before any of these edits.
    mutating func splice(_ edits: [[String: Any]]) throws {
        guard !edits.isEmpty else { return }
        let old = Array(pages.joined())
        var rows = [String](), at = 0
        for edit in edits {
            guard let start = edit["at"] as? Int, let removed = edit["remove"] as? Int, let added = edit["rows"] as? [String],
                  start >= at, removed >= 0, start <= old.count, removed <= old.count - start else { throw Invalid.frame }
            rows += old[at..<start]
            rows += added
            at = start + removed
        }
        rows += old[at...]
        guard rows.count <= 100_000 else { throw Invalid.frame }
        pages = stride(from: 0, to: rows.count, by: Self.pageSize).map { Array(rows[$0..<min($0 + Self.pageSize, rows.count)]) }
        count = rows.count
    }

    mutating func apply(_ text: String, full: Bool) throws {
        if !full && text == "no_change" { return }
        // Split on byte 10, including the LF inside a CRLF grapheme.
        let lines = text.utf8.split(separator: 10, omittingEmptySubsequences: false)
        let removal = "Removed element IDs: ".utf8
        var slot: Int?
        var add = full
        var content = ""
        var removed = false
        for (index, line) in lines.enumerated() {
            if index == 0 && !full && line.starts(with: removal) {
                try truncate(line.dropFirst(removal.count))
                removed = true
                continue
            }
            let operation = line.first
            let row = line.dropFirst(full ? 0 : 1), rest = row.drop(while: { $0 == 9 })
            let digits = rest.prefix(while: { (48...57).contains($0) })
            let tail = rest.dropFirst(digits.count)
            guard (full || operation == 43 || operation == 126), !digits.isEmpty, tail.first == 32 else {
                guard slot != nil else { throw Invalid.frame }
                content += "\n" + String(decoding: line, as: UTF8.self)
                continue
            }
            let next = try Self.number(digits)
            if let previous = slot {
                guard next > previous else { throw Invalid.frame }
                try put(previous, add: add, text: content)
            }
            slot = next
            add = full || operation == 43
            content = String(repeating: "\t", count: row.count - rest.count) + String(decoding: tail.dropFirst(), as: UTF8.self)
        }
        if let slot { try put(slot, add: add, text: content) }
        else if !removed { throw Invalid.frame }
    }
}

struct LiveReplay {
    private struct Scope: Hashable {
        let pid, window: Int64
        let bundle: String?
    }
    private var frames = [Scope: LiveFrame]()

    private func integer(_ value: Any?) -> Int64? {
        guard let n = value as? NSNumber,
              ["q", "i", "s", "l", "Q", "I"].contains(String(cString: n.objCType)) else { return nil }
        return n as? Int64
    }

    /// This row is not to be told, so the screens after it are unknown until
    /// the next whole one. Without the row that goes for every window.
    mutating func lose(_ row: [String: Any]? = nil) {
        guard let row, let app = row["app"] as? [String: Any], let pid = integer(app["processIdentifier"]),
              let window = integer((row["window"] as? [String: Any])?["windowID"]) else { return frames.removeAll() }
        frames = frames.filter { $0.key.pid != pid || $0.key.window != window }
    }

    mutating func feed(_ row: [String: Any], kind: String) -> LiveFrame? {
        if kind == "session.started" || kind == "session.ended" { frames.removeAll() }
        guard row["localAXOmission"] != nil || (row["ax"] != nil && !(row["ax"] is NSNull)) else {
            return nil
        }
        // What it shows is not told, and a later screen would tell it.
        guard !Record.isProtected(row) else { lose(row); return nil }
        guard let app = row["app"] as? [String: Any],
              let pid = integer(app["processIdentifier"]),
              let window = integer((row["window"] as? [String: Any])?["windowID"]) else {
            frames.removeAll()
            return nil
        }
        let key = Scope(pid: pid, window: window, bundle: app["bundleIdentifier"] as? String)
        let prior = frames.removeValue(forKey: key)
        guard row["localAXOmission"] == nil, let ax = row["ax"] as? [String: Any],
              let mode = ax["mode"] as? String else { return nil }
        if mode == "rowEdits" {
            guard var frame = prior, let edits = ax["edits"] as? [[String: Any]],
                  (try? frame.splice(edits)) != nil else { return nil }
            frames[key] = frame
            return frame
        }
        guard let text = ax["text"] as? String, !text.isEmpty else { return nil }
        var frame: LiveFrame
        switch mode {
        case "fullTree": frame = LiveFrame()
        case "diffFromPrevious":
            guard let prior else { return nil }
            frame = prior
        default: return nil
        }
        do {
            try frame.apply(text, full: mode == "fullTree")
            frames[key] = frame
            return frame
        } catch {
            // A partial edit is never a base for another event.
            return nil
        }
    }
}
