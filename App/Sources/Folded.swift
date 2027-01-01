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

    /// Lines of a clipboard file, by number, in which a tool put back what was
    /// there before it wrote something for a moment: A, B and A again.
    static func restores(_ data: Data) -> Set<Int> {
        struct Change { let number: Int64, digest: String, kind: String, missed: Int64, at: Int64 }
        var out = Set<Int>(), before: (Change?, Change?) = (nil, nil), line = 0
        for row in Rows(data) {
            line += 1
            let next: Change? = autoreleasepool {
                guard let row = Record(Data(row)), row.isClip, let number = (row.body["change"] as? NSNumber)?.int64Value, let digest = row.body["digest"] as? String, !digest.isEmpty else { return nil }
                return Change(number: number, digest: digest, kind: row.kind, missed: (row.body["missed"] as? NSNumber)?.int64Value ?? 0, at: row.seen.from)
            }
            if let a = before.0, let b = before.1, let c = next, b.number == a.number &+ 1, c.number == b.number &+ 1, b.missed == 0, c.missed == 0,
               a.digest == c.digest, a.kind == c.kind, a.digest != b.digest, (0...2_000_000).contains(c.at - b.at) { out.insert(line) }
            before = (before.1, next)
        }
        return out
    }

    /// In the order of the latest of each. What was put back does not make a text the latest.
    /// For the oldest it is the order of the first of each.
    static func folded(_ hits: [Hit], in scans: [Scan], oldest: Bool = false) -> [Folded] {
        var restored = [Int: Set<Int>](), out = [(at: Double, item: Folded)](), clips = [Int: Int](), end = Int64.min / 4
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
            if restored[hit.file] == nil { restored[hit.file] = restores(scans[hit.file].data) }
            let back = restored[hit.file]!.contains(hit.number)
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
