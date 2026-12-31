import Foundation
import RecorderStore

/// The records of a window as text, for a writer that cannot look through the
/// files. What a window went on showing is told once. Whatever is left out is
/// said, so that nobody takes the rest for all there was.
struct SummaryText: Sendable {
    private struct Entry: Sendable {
        let head: String, isScreen: Bool
        let texts: [(name: String, text: String)]
    }
    private let entries: [Entry]
    private let hidden: Int

    /// About as many letters as a window has room for with every model there is a preset for.
    static let limits = [120_000, 50_000, 20_000]

    init(_ files: [URL]) {
        var rows = [(from: Int64, row: Record)](), hidden = 0
        for file in files {
            guard let data = Records.map(file) else { continue }
            for line in Rows(data) {
                autoreleasepool {
                    guard let row = Record(line) else { return }
                    if row.isProtected { hidden += 1 } else if !row.isMarker { rows.append((row.seen.from, row)) }
                }
            }
        }
        // As they were written where the time is the same.
        let ordered = rows.enumerated().sorted { ($0.element.from, $0.offset) < ($1.element.from, $1.offset) }.map(\.element)
        var shown = [String: Set<String>](), last = [String: String](), found = [Entry]()
        for (from, row) in ordered {
            autoreleasepool {
                let app = row.app ?? "", place = (row.body["window"] as? [String: Any])?["windowID"].map { app + " \($0)" } ?? app
                var texts = [(name: String, text: String)]()
                for (name, text) in row.texts where name != "app" {
                    if ["title", "url", "document", "window_identifier"].contains(name) {
                        // Only where it is another one than before.
                        guard last[name] != place + text else { continue }
                        last[name] = place + text
                        texts.append((name, text))
                    } else if name == "screen" {
                        let new = text.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && shown[place, default: []].insert($0).inserted }
                        if !new.isEmpty { texts.append((name, new.joined(separator: "\n"))) }
                    } else { texts.append((name, text)) }
                }
                let screen = row.action == "snapshot"
                // Nothing new was seen.
                guard !texts.isEmpty || !screen else { return }
                found.append(Entry(head: Limits.text(from, SummaryLevel.zone).dropFirst(11).prefix(12) + " " + row.kind + (app.isEmpty ? "" : " " + app), isScreen: screen, texts: texts))
            }
        }
        (entries, self.hidden) = (found, hidden)
    }

    /// At most about that many letters. Long texts get shorter first, then
    /// what windows showed by themselves goes, and at last the end.
    /// Nil if there is nothing to tell, or no room for any of it.
    func text(_ limit: Int) -> String? {
        let done = entries.filter { !$0.isScreen }, rest = done.isEmpty ? entries : done
        guard !entries.isEmpty else { return nil }
        for (most, screens) in [(Int.max, true), (6000, true), (2000, true), (800, true), (300, true), (300, false), (120, false)] where screens || !done.isEmpty {
            let all = entries.filter { screens || !$0.isScreen }.map { Self.line($0, most) }, size = all.reduce(0) { $0 + $1.count + 1 }
            if size <= limit { return note(entries.count - all.count, most < .max) + all.joined(separator: "\n") }
        }
        var out = [String](), left = limit
        for entry in rest {
            let line = Self.line(entry, 120)
            left -= line.count + 1
            guard left > 0 else { break }
            out.append(line)
        }
        guard !out.isEmpty else { return nil }
        let end = out.count < rest.count ? " The rows from \(rest[out.count].head.prefix(12)) on are left out for lack of room, so nothing is known here about what came then." : ""
        return note(entries.count - rest.count, true, end) + out.joined(separator: "\n")
    }

    private func note(_ screens: Int, _ cut: Bool, _ more: String = "") -> String {
        (cut ? "Long texts are cut, and it is said how much is missing. " : "") + (screens > 0 ? "\(screens) rows with what windows showed by themselves are left out. " : "") +
            (hidden > 0 ? "\(hidden) rows about password fields are not told. " : "") + "Times are local. What a window showed is told only once." + more + "\n\n"
    }

    private static func line(_ entry: Entry, _ most: Int) -> String {
        entry.head + entry.texts.map { name, text in
            let left = text.count - most
            return "\n  \(name): " + (left > 0 ? text.prefix(most) + "… (\(left) more letters)" : text).replacingOccurrences(of: "\n", with: "\n    ")
        }.joined()
    }
}
