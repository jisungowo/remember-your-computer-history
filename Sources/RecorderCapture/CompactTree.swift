import AppKit
import Foundation
import RecorderStore

/// A window tree as it is stored for daily use. Anonymous groups carry no
/// words and only push everything below them to the right, so they are left
/// out. All other rows stay, in order, with their depth among kept rows.
package struct CompactTree: Equatable {
    /// `at` counts rows of the previous tree, before any edit is applied.
    struct Edit: Equatable {
        let at: Int, remove: Int, rows: [String]
    }

    static let edits = "rowEdits"
    /// Depth as tabs, then the content. No row number: one insertion must
    /// not rewrite everything after it.
    private(set) var rows: [String] = []
    /// Row positions with a property the words do not show. A row without
    /// `disabled` is enabled or of unknown state.
    private(set) var marks: [String: [Int64]] = [:]
    /// Which of these rows were on the screen. Never compared with another tree.
    private(set) var shown: JSONValue?

    private static let anonymous: Set<String> = {
        let group = NSAccessibility.Role.group
        return Set(["container", group.description(with: nil)].compactMap { $0 })
    }()

    init(_ frame: Snapshot) {
        let named = frame.nodeIDs.filter { $0.key != "enabled" }
        let pinned = Set(named.values.joined())
        var slots = [Int64: Int64]()
        var parents: [(depth: Int, shown: Int)] = []
        rows.reserveCapacity(frame.rows.count / 2)
        for (index, row) in frame.rows.enumerated() {
            let bytes = row.utf8
            let depth = bytes.prefix { $0 == 9 }.count
            let content = bytes.dropFirst(depth).drop { (48...57).contains($0) }.dropFirst()
            while let last = parents.last, last.depth >= depth { parents.removeLast() }
            let shown = (parents.last?.shown ?? -1) + 1
            let body = String(decoding: content, as: UTF8.self)
            if index > 0, !pinned.contains(Int64(index)), Self.anonymous.contains(body) {
                parents.append((depth, shown - 1))
                continue
            }
            parents.append((depth, shown))
            slots[Int64(index)] = Int64(rows.count)
            rows.append(String(repeating: "\t", count: shown) + body)
        }
        for (name, ids) in named {
            let kept = ids.compactMap { slots[$0] }
            if !kept.isEmpty { marks[name] = kept }
        }
        shown = frame.shown?.json { slots[Int64($0)] }
    }

    init(rows: [String]) { self.rows = rows }

    private var full: JSONValue {
        .object(["mode": .string("fullTree"), "text": .string(Self.text(rows))])
    }

    /// Rows, each with its depth as tabs, as one text with their numbers.
    package static func text(_ rows: some Sequence<String>) -> String {
        rows.enumerated().map { index, row in
            let depth = row.utf8.prefix { $0 == 9 }.count
            return String(repeating: "\t", count: depth) + "\(index) " + Self.guarded(row.utf8.dropFirst(depth))
        }.joined(separator: "\n")
    }

    /// A row can hold a text of several lines. One that reads like a numbered
    /// row, such as an item of a list, gets a space in front, because the whole
    /// tree is a single text and readers tell rows apart by their numbers.
    private static func guarded(_ row: Substring.UTF8View) -> String {
        guard row.contains(10) else { return String(decoding: row, as: UTF8.self) }
        var result = [UInt8]()
        for (index, line) in row.split(separator: 10, omittingEmptySubsequences: false).enumerated() {
            if index > 0 {
                result.append(10)
                let rest = line.drop { $0 == 9 }, digits = rest.prefix { (48...57).contains($0) }.count
                if digits > 0, rest.dropFirst(digits).first == 32 { result.append(32) }
            }
            result.append(contentsOf: line)
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// The tree fields of one event.
    func fields(since previous: CompactTree?) -> [String: JSONValue] {
        var result = [String: JSONValue]()
        var whole = true
        if let previous {
            let edits = Self.difference(previous.rows, rows)
            let cost = edits.reduce(0) { $0 + 34 + $1.rows.reduce(0) { $0 + $1.utf8.count + 4 } }
            if cost <= rows.reduce(0, { $0 + $1.utf8.count + 4 }) {
                whole = false
                result["ax"] = .object(["mode": .string(Self.edits), "edits": .array(edits.map {
                    .object(["at": .int(Int64($0.at)), "remove": .int(Int64($0.remove)), "rows": .array($0.rows.map(JSONValue.string))])
                })])
            }
        }
        if whole { result["ax"] = full }
        if !whole, previous?.marks == marks {
            if !marks.isEmpty { result["localAXNodesUnchanged"] = .bool(true) }
        } else if !marks.isEmpty || !whole {
            result["localAXNodes"] = .object(marks.mapValues { .array($0.map(JSONValue.int)) })
        }
        result["shown"] = shown
        return result
    }

    /// Equal ends are skipped, then rows that occur once on both sides
    /// divide the rest. Near linear even when every row changes.
    static func difference(_ old: [String], _ new: [String]) -> [Edit] {
        var ids = [Data: Int](minimumCapacity: old.count)
        // Bytes decide. Swift strings also equate other spellings of a character.
        func number(_ row: String) -> Int {
            let key = Data(row.utf8)
            if let id = ids[key] { return id }
            ids[key] = ids.count
            return ids.count - 1
        }
        let a = old.map(number), b = new.map(number)
        var edits = [Edit]()
        func compare(_ left: Range<Int>, _ right: Range<Int>) {
            var i = left.lowerBound, j = right.lowerBound, m = left.upperBound, n = right.upperBound
            while i < m, j < n, a[i] == b[j] { i += 1; j += 1 }
            while i < m, j < n, a[m - 1] == b[n - 1] { m -= 1; n -= 1 }
            guard i < m || j < n else { return }
            if i < m, j < n {
                let pairs = anchors(i..<m, j..<n)
                if !pairs.isEmpty {
                    for (x, y) in pairs {
                        compare(i..<x, j..<y)
                        i = x + 1
                        j = y + 1
                    }
                    compare(i..<m, j..<n)
                    return
                }
            }
            edits.append(Edit(at: i, remove: m - i, rows: Array(new[j..<n])))
        }
        /// The longest run of unique common rows that keeps both orders.
        func anchors(_ left: Range<Int>, _ right: Range<Int>) -> [(Int, Int)] {
            var seen = [Int: (count: Int, at: Int)]()
            for j in right { seen[b[j]] = ((seen[b[j]]?.count ?? 0) + 1, j) }
            var times = [Int: Int]()
            for i in left { times[a[i], default: 0] += 1 }
            let pairs = left.compactMap { i -> (Int, Int)? in
                guard times[a[i]] == 1, let hit = seen[a[i]], hit.count == 1 else { return nil }
                return (i, hit.at)
            }
            var tails = [Int](), before = [Int](repeating: -1, count: pairs.count)
            for (p, pair) in pairs.enumerated() {
                var low = 0, high = tails.count
                while low < high {
                    let middle = (low + high) / 2
                    if pairs[tails[middle]].1 < pair.1 { low = middle + 1 } else { high = middle }
                }
                if low > 0 { before[p] = tails[low - 1] }
                if low == tails.count { tails.append(p) } else { tails[low] = p }
            }
            var chain = [(Int, Int)](), next = tails.last ?? -1
            while next >= 0 { chain.append(pairs[next]); next = before[next] }
            return chain.reversed()
        }
        compare(0..<a.count, 0..<b.count)
        return edits
    }

    static func apply(_ edits: [Edit], to old: [String]) -> [String] {
        var result = [String](), at = 0
        for edit in edits {
            result += old[at..<edit.at] + edit.rows
            at = edit.at + edit.remove
        }
        return result + old[at...]
    }
}

/// The last stored tree of every window in the current segment. Returning
/// to a window continues its chain. Each segment can be read on its own.
struct CompactTrees {
    private struct Key: Hashable { let pid: pid_t, window: Int64 }
    private var segment: Int64?
    private var last = [Key: CompactTree]()

    mutating func fields(_ frame: Snapshot, pid: pid_t, window: Int64, segment: Int64) -> [String: JSONValue] {
        if self.segment != segment { last.removeAll() }
        self.segment = segment
        let key = Key(pid: pid, window: window), tree = CompactTree(frame)
        defer { last[key] = tree }
        return tree.fields(since: last[key])
    }

    /// The row with this tree was not stored, or it had none.
    mutating func forget(pid: pid_t, window: Int64) { last[Key(pid: pid, window: window)] = nil }
    mutating func reset() { last.removeAll() }
}
