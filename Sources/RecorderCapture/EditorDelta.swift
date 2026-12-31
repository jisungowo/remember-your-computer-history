import Foundation
import RecorderStore

/// One replacement between two complete, verified editor values. The old
/// range and the inserted length are both measured in UTF-16 code units.
package struct EditorDelta: Sendable {
    package let oldRange: NSRange
    package let insertedText: String
    package var insertedUTF16Length: Int { insertedText.utf16.count }
}

/// The difference between two values as they are stored. Credentials are
/// masked in both first, so no part of one can be left over.
package func storedDelta(from old: String, to new: String) -> EditorDelta {
    editorDelta(from: Redaction.clean(old), to: Redaction.clean(new))
}

/// Keep the longest byte-identical prefix of whole graphemes, then the
/// longest non-overlapping suffix. Equal values give an empty edit at the end.
/// For "aaaa" → "aaa" this selects the last "a". The range is replayable,
/// but does not establish the actual edit location or sequence of actions.
package func editorDelta(from old: String, to new: String) -> EditorDelta {
    var oldStart = old.startIndex, newStart = new.startIndex
    // String and Character equality would conflate canonically equivalent spellings.
    while oldStart < old.endIndex, newStart < new.endIndex {
        let a = old.index(after: oldStart), b = new.index(after: newStart)
        guard old.utf8[oldStart..<a].elementsEqual(new.utf8[newStart..<b]) else { break }
        oldStart = a
        newStart = b
    }

    // Align the remaining graphemes by their ends. The suffix starts after
    // the last mismatch. Walking forward avoids repeatedly scanning back
    // through a long run of regional indicators to find flag boundaries.
    let extra = old[oldStart...].count - new[newStart...].count
    var i = old.index(oldStart, offsetBy: max(0, extra))
    var j = new.index(newStart, offsetBy: max(0, -extra))
    var oldEnd = i, newEnd = j
    while i < old.endIndex, j < new.endIndex {
        let a = old.index(after: i), b = new.index(after: j)
        if !old.utf8[i..<a].elementsEqual(new.utf8[j..<b]) {
            oldEnd = a
            newEnd = b
        }
        i = a
        j = b
    }
    return EditorDelta(oldRange: NSRange(oldStart..<oldEnd, in: old),
                       insertedText: String(new[newStart..<newEnd]))
}
