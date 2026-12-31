import Foundation
import RecorderCapture

/// Check both grapheme boundaries and a replay using just the wire offsets.
/// Spec: architecture.md 承诺
private func replays(_ delta: EditorDelta, from old: String, to new: String) -> Bool {
    let range = delta.oldRange
    let inserted = NSRange(location: range.location, length: delta.insertedUTF16Length)
    guard let source = Range(range, in: old), let target = Range(inserted, in: new),
          delta.insertedUTF16Length == delta.insertedText.utf16.count,
          new[target].utf8.elementsEqual(delta.insertedText.utf8),
          (range.length == 0 && delta.insertedText.isEmpty) == old.utf8.elementsEqual(new.utf8)
    else { return false }

    var units = Array(old.utf16)
    units.replaceSubrange(range.location..<NSMaxRange(range), with: delta.insertedText.utf16)
    let replay = old.replacingCharacters(in: source, with: delta.insertedText)
    return units.elementsEqual(new.utf16) && replay.utf8.elementsEqual(new.utf8)
}

/// Spec: architecture.md 承诺
/// Spec: capture.md 记录项
func editorDeltaChecks() throws {
    // Keep both spellings of é. A Set<String> would collapse them.
    let units = ["a", "b", "é", "e\u{301}", "\u{301}", "👩‍💻", "中", "\r", "\n", "\0",
                 "\u{200D}", "\u{FE0F}", "\u{1F1E8}", "\u{1F1F3}"]
    let values = [""] + units + units.flatMap { first in units.map { first + $0 } }
    var pairs = 0
    for (i, old) in values.enumerated() {
        for (j, new) in values.enumerated() {
            let delta = editorDelta(from: old, to: new)
            guard replays(delta, from: old, to: new) else {
                throw Failed(label: "editor delta replay pair \(i), \(j)")
            }
            pairs += 1
        }
    }
    try check("editor delta replays \(pairs) pairs in UTF-16 and UTF-8", pairs == 44_521)

    let long = String(repeating: "x", count: 998) + "😺" + String(repeating: "中", count: 501)
    let flags = String(repeating: "🇨🇳", count: 4_000)
    let cases: [(String, String, Int, Int, String)] = [
        ("", "", 0, 0, ""),
        ("😺", "😺", 2, 0, ""),
        ("", "👩‍💻", 0, 0, "👩‍💻"),
        ("A😺B", "", 0, 4, ""),
        ("旧值", "new", 0, 2, "new"),
        ("aaaa", "aaa", 3, 1, ""),
        ("aaa", "aaaa", 3, 0, "a"),
        ("aXbYc", "a1b2c", 1, 3, "1b2"),
        ("A😺B", "A😸B", 1, 2, "😸"),
        ("A👩‍💻B", "A中B", 1, 5, "中"),
        ("👩‍💻a", "👩‍💻ba", 5, 0, "b"),
        ("🇨🇳", "🇨🇦", 0, 4, "🇨🇦"),
        ("A\r\nB", "A\nB", 1, 2, "\n"),
        ("é", "e\u{301}", 0, 1, "e\u{301}"),
        ("e\u{301}", "é", 0, 2, "é"),
        ("e", "e\u{301}", 0, 1, "e\u{301}"),
        ("x" + flags, "yz" + flags, 0, 1, "yz"),
        ("AB", "A" + long + "B", 1, 0, long),
        ("A" + long + "B", "AB", 1, 1501, ""),
        (long + "a" + long, long + "b" + long, 1501, 1, "b")
    ]
    for (i, sample) in cases.enumerated() {
        let (old, new, location, length, text) = sample
        let delta = editorDelta(from: old, to: new)
        guard delta.oldRange == NSRange(location: location, length: length),
              delta.insertedUTF16Length == text.utf16.count,
              delta.insertedText.utf8.elementsEqual(text.utf8),
              replays(delta, from: old, to: new) else {
            throw Failed(label: "editor delta exact replacement \(i)")
        }
    }
    print("PASS editor delta exact ranges, lengths and inserted bytes for \(cases.count) cases")
}
