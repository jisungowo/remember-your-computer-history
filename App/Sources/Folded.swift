import Foundation

/// What a list says once although it has many rows: the same text on the
/// clipboard, and a key that repeats. The rows themselves stay as they are.
extension Query {
    struct Folded {
        /// The latest of them, but for one that a tool only put back. The first where the oldest are asked for.
        var hit: Hit
        var count = 1, first: Hit, restored = 0
        var isRestored: Bool { restored == count }
    }

    /// A, B, A across consecutive physical lines of one file. When filters
    /// skip rows, recover only the two neighbours of the next match.
    struct ClipboardTrail {
        private struct Change {
            let number: Int64, digest: String, kind: String, missed: Int64, at: Int64

            init?(_ row: Record?) {
                guard let row, row.isClip, let value = row.body["change"] as? NSNumber,
                      let digest = row.body["digest"] as? String, !digest.isEmpty else { return nil }
                number = value.int64Value
                self.digest = digest
                kind = row.kind
                missed = (row.body["missed"] as? NSNumber)?.int64Value ?? 0
                at = row.seen.from
            }
        }
        private var first: Change?, last: Change?, line = 0

        mutating func restored(_ row: Record, at number: Int, in data: Data, starts: (Int, Int, Int)) -> Bool {
            if line + 1 != number {
                let (a, b, c) = starts
                first = a < b ? Change(Record(data[a..<b])) : nil
                last = b < c ? Change(Record(data[b..<c])) : nil
            }
            let next = Change(row)
            defer { first = last; last = next; line = number }
            guard let a = first, let b = last, let c = next else { return false }
            return b.number == a.number &+ 1 && c.number == b.number &+ 1 && b.missed == 0 && c.missed == 0 &&
                a.digest == c.digest && a.kind == c.kind && a.digest != b.digest && (0...2_000_000).contains(c.at - b.at)
        }
    }

    /// In the order of the latest of each. What was put back does not make a text the latest.
    /// For the oldest it is the order of the first of each.
    static func folded(_ hits: [Hit], in scans: [Scan], oldest: Bool = false) -> [Folded] {
        var out = [(at: Double, item: Folded)](), clips = [Int: Int](), end = Int64.min / 4
        for (index, hit) in hits.enumerated() {
            guard let fold = hit.fold else { out.append((Double(index), Folded(hit: hit, first: hit))); continue }
            if hit.action != "clipboard" {
                // A key that is held or struck again and again in one window.
                if let last = out.last?.item, last.hit.fold == fold, last.hit.action == hit.action, scans[last.hit.file].session.id == scans[hit.file].session.id,
                   (0...2_000_000).contains(hit.seen.from - end) {
                    if !oldest { out[out.count - 1].item.hit = hit }
                    end = hit.seen.to
                    out[out.count - 1].item.count += 1
                    if !oldest { out[out.count - 1].at = Double(index) }
                } else { out.append((Double(index), Folded(hit: hit, first: hit))); end = hit.seen.to }
                continue
            }
            let back = hit.possibleRestore
            guard let place = clips[fold] else {
                clips[fold] = out.count
                // Below what was there for a moment, which is the newer one.
                out.append((back && !oldest ? Double(index) - 1.5 : Double(index), Folded(hit: hit, first: hit, restored: back ? 1 : 0)))
                continue
            }
            let known = out[place].item.isRestored
            out[place].item.count += 1
            if back { out[place].item.restored += 1 }
            if !oldest, !back || known { (out[place].item.hit, out[place].at) = (hit, back ? Double(index) - 1.5 : Double(index)) }
        }
        return out.sorted { $0.at < $1.at }.map(\.item)
    }
}
