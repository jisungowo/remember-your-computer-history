import Foundation

/// Files that belong to somebody else, in which this app has one place of its
/// own. Only that place is ever touched: every other byte stays, and what
/// could not be done without touching more is not done.
enum OthersFiles {
    /// Nil if there is none. Throws for one that is there and cannot be read.
    static func read(_ file: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        guard let text = String(data: try Data(contentsOf: file), encoding: .utf8) else { throw PrivateFile.invalid }
        return text
    }

    /// In one step, with the permissions it had. A link stays one, and what it
    /// leads to is written, also if that is not there yet.
    static func write(_ text: String, to file: URL) throws {
        let files = FileManager.default
        var real = file
        for _ in 0..<16 {
            guard let next = try? files.destinationOfSymbolicLink(atPath: real.path) else { break }
            real = URL(fileURLWithPath: next, relativeTo: real.deletingLastPathComponent()).standardizedFileURL
        }
        guard (try? files.destinationOfSymbolicLink(atPath: real.path)) == nil else { throw PrivateFile.invalid }
        let mode = (try? files.attributesOfItem(atPath: real.path))?[.posixPermissions] as? Int ?? 0o600
        try files.createDirectory(at: real.deletingLastPathComponent(), withIntermediateDirectories: true)
        let pending = real.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString)
        defer { try? files.removeItem(at: pending) }
        try Data(text.utf8).write(to: pending)
        try files.setAttributes([.posixPermissions: mode], ofItemAtPath: pending.path)
        guard rename(pending.path, real.path) == 0 else { throw PrivateFile.invalid }
    }

    // MARK: One member of an object in JSON

    private struct Member { let key: String, start: Int, value: Range<Int> }

    /// The members of the object that begins there. Nil if this is no plain JSON.
    private static func members(_ text: [UInt8], at open: Int) -> (all: [Member], close: Int)? {
        var at = open + 1, out = [Member]()
        func skip() { while at < text.count, [9, 10, 13, 32].contains(text[at]) { at += 1 } }
        func string() -> Range<Int>? {
            guard at < text.count, text[at] == 34 else { return nil }
            let start = at
            at += 1
            while at < text.count, text[at] != 34 { at += text[at] == 92 ? 2 : 1 }
            guard at < text.count else { return nil }
            at += 1
            return start..<at
        }
        guard open < text.count, text[open] == 123 else { return nil }
        skip()
        if at < text.count, text[at] == 125 { return ([], at) }
        while true {
            skip()
            guard let name = string(), let key = try? JSONDecoder().decode(String.self, from: Data(text[name])) else { return nil }
            skip()
            guard at < text.count, text[at] == 58 else { return nil }
            at += 1
            skip()
            let start = at
            var depth = 0
            while at < text.count {
                if text[at] == 34 { guard string() != nil else { return nil }; continue }
                if [123, 91].contains(text[at]) { depth += 1 }
                if depth == 0, [44, 125].contains(text[at]) { break }
                if [125, 93].contains(text[at]) { depth -= 1 }
                at += 1
            }
            guard at < text.count else { return nil }
            var end = at
            while end > start, [9, 10, 13, 32].contains(text[end - 1]) { end -= 1 }
            out.append(Member(key: key, start: name.lowerBound, value: start..<end))
            if text[at] == 125 { return (out, at) }
            at += 1
        }
    }

    /// The same bytes with a space for each one of a comment and for a comma
    /// that nothing follows. Some write their settings that way.
    static func plain(_ text: String) -> String {
        var out = Array(text.utf8), at = 0, comma: Int?
        while at < out.count {
            let next = at + 1 < out.count ? out[at + 1] : 0
            switch out[at] {
            case 34:
                at += 1
                while at < out.count, out[at] != 34 { at += out[at] == 92 ? 2 : 1 }
                comma = nil
            case 47 where next == 47:
                while at < out.count, out[at] != 10 { out[at] = 32; at += 1 }
                continue
            case 47 where next == 42:
                (out[at], out[at + 1]) = (32, 32)
                at += 2
                while at < out.count {
                    let last = out[at] == 42 && at + 1 < out.count && out[at + 1] == 47
                    if out[at] != 10 { out[at] = 32 }
                    at += 1
                    if last { out[at] = 32; break }
                }
            case 44: comma = at
            case 125, 93:
                if let comma { out[comma] = 32 }
                comma = nil
            case 9, 10, 13, 32: break
            default: comma = nil
            }
            at += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func object(_ text: String, comments: Bool = false) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: Data((comments ? plain(text) : text).utf8))) as? [String: Any]
    }

    /// The file with this member of the object at that path, or without it. Nil
    /// if that cannot be had without changing anything else.
    /// `made`: how many objects of the path, from the end, go as well once
    /// nothing is left in them.
    static func json(_ text: String, set name: String, in path: [String], to value: [String: Any]?, comments: Bool = false, made: Int = 0) -> String? {
        let source = text.allSatisfy(\.isWhitespace) ? "{\n}\n" : text
        func read(_ text: String) -> String { comments ? plain(text) : text }
        var out = Array(source.utf8)
        let clean = Array(read(source).utf8)
        guard let before = object(source, comments: comments), let root = clean.firstIndex(of: 123), let top = members(clean, at: root) else { return nil }
        // The objects of the path that are there, and the member that each one is.
        var levels = [(all: top.all, open: root, member: Member?.none)]
        for key in path {
            let same = levels[levels.count - 1].all.filter { $0.key == key }
            guard same.count <= 1 else { return nil }
            guard let member = same.first else { break }
            guard let inner = members(clean, at: member.value.lowerBound) else { return nil }
            levels.append((inner.all, member.value.lowerBound, member))
        }
        let whole = levels.count > path.count, last = levels[levels.count - 1], same = whole ? last.all.filter { $0.key == name } : []
        guard same.count <= 1 else { return nil }
        var gone = 0
        if let value {
            guard let entry = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
            var line = "\"\(name)\": " + String(decoding: entry, as: UTF8.self)
            if let own = same.first { out.replaceSubrange(own.start..<own.value.upperBound, with: Array(line.utf8)) } else {
                func space(_ depth: Int) -> String { "\n" + String(repeating: "  ", count: depth) }
                for depth in stride(from: path.count, to: levels.count - 1, by: -1) { line = "\"\(path[depth - 1])\": {" + space(depth + 1) + line + space(depth) + "}" }
                // First in its object. An empty one that is all on one line is opened.
                let close = clean[last.open...].firstIndex(of: 125)!, open = last.all.isEmpty && !clean[last.open..<close].contains(10)
                out.insert(contentsOf: Array((space(levels.count) + line + (!last.all.isEmpty ? "," : open ? space(levels.count - 1) : "")).utf8), at: last.open + 1)
            }
        } else {
            guard var own = same.first else { return text }
            var level = levels.count - 1
            while gone < made, level > 0, levels[level].all.count == 1, let holder = levels[level].member { (own, level, gone) = (holder, level - 1, gone + 1) }
            var from = own.start, to = own.value.upperBound, after = to
            while [9, 10, 13, 32].contains(clean[after]) { after += 1 }
            // Its comma, or the one before it. What stands beside a comment stays on its line.
            if clean[after] == 44 { to = after + 1 }
            while from > 0, [9, 10, 13, 32].contains(out[from - 1]) { from -= 1 }
            if from > 0, clean[from - 1] == 32 { from = own.start }
            out.removeSubrange(from..<to)
            if clean[after] != 44, let index = levels[level].all.firstIndex(where: { $0.start == own.start }), index > 0,
               let comma = clean[levels[level].all[index - 1].value.upperBound...].firstIndex(of: 44) { out.remove(at: comma) }
        }
        let result = String(decoding: out, as: UTF8.self)
        func wanted(_ object: [String: Any], _ path: ArraySlice<String>) -> [String: Any]? {
            var object = object
            guard let key = path.first else { object[name] = value; return object }
            guard object[key] == nil || object[key] is [String: Any], let inner = wanted(object[key] as? [String: Any] ?? [:], path.dropFirst()) else { return nil }
            object[key] = value == nil && path.count <= gone ? nil : inner
            return object
        }
        guard let expected = wanted(before, path[...]), let now = object(result, comments: comments) else { return nil }
        return NSDictionary(dictionary: now).isEqual(to: expected) ? result : nil
    }

    // MARK: One line of a text

    /// By the line feed alone, so that joining them gives the same text.
    static func lines(_ text: String) -> [String] { text.utf8.split(separator: 10, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) } }

    /// At the end, on a line of its own.
    static func adding(_ line: String, to text: String) -> String { text + (text.isEmpty || text.utf8.last == 10 ? "" : "\n") + line + "\n" }

    /// Without the last line that is exactly one of these.
    static func removing(_ sentences: [String], from text: String) -> String {
        var all = lines(text)
        if let index = all.lastIndex(where: sentences.contains) { all.remove(at: index) }
        return all.joined(separator: "\n")
    }

    // MARK: The structure of TOML

    /// Every line, and whether it stands on its own: not inside a text or a
    /// list that began before it. Nil if the whole does not add up.
    static func toml(_ text: String) -> [(text: String, top: Bool)]? {
        let bytes = Array(text.utf8), triple: ([UInt8], Int) -> Bool = { $1 + 2 < $0.count && $0[$1 + 1] == $0[$1] && $0[$1 + 2] == $0[$1] }
        var out = [(text: String, top: Bool)](), start = 0, top = true, depth = 0, at = 0, long: UInt8?
        func end() {
            out.append((String(decoding: bytes[start..<at], as: UTF8.self), top))
            (start, top) = (at + 1, depth == 0 && long == nil)
        }
        while at < bytes.count {
            let byte = bytes[at]
            if let quote = long {
                if byte == 10 { end() } else if byte == 92, quote == 34 {
                    at += 1
                    if at < bytes.count, bytes[at] == 10 { end() }
                } else if byte == quote, triple(bytes, at) {
                    at += 2
                    // Up to two more belong to the text.
                    while at + 1 < bytes.count, bytes[at + 1] == quote { at += 1 }
                    long = nil
                }
                at += 1
                continue
            }
            switch byte {
            case 10: end()
            case 35: while at + 1 < bytes.count, bytes[at + 1] != 10 { at += 1 }
            case 34, 39:
                if triple(bytes, at) { (long, at) = (byte, at + 2) } else {
                    at += 1
                    while at < bytes.count, bytes[at] != byte, bytes[at] != 10 { at += byte == 34 && bytes[at] == 92 ? 2 : 1 }
                    guard at < bytes.count, bytes[at] == byte else { return nil }
                }
            case 91, 123: depth += 1
            case 93, 125:
                depth -= 1
                if depth < 0 { return nil }
            default: break
            }
            at += 1
        }
        guard depth == 0, long == nil else { return nil }
        end()
        return out
    }
}
