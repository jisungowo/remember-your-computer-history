import Foundation

/// One immutable list and its lookup tables. Construct on the query worker,
/// swap together, and release with the window. No file contents are cached here.
struct NoteIndex: Sendable {
    let all: [Note]
    private let byID: [String: Int]
    private let latestEnd: [Date]
    private let earliestEnd: [Date]

    /// Notes.changes orders by descending start and filename. End dates are
    /// *not* in that order: an overview can outlast several later notes.
    init(newestFirst notes: [Note] = []) {
        all = notes
        var ids = [String: Int]()
        ids.reserveCapacity(notes.count)
        var latest = [Date](repeating: .distantPast, count: notes.count)
        var earliest = [Date]()
        earliest.reserveCapacity(notes.count)
        for i in notes.indices {
            let note = notes[i]
            if ids[note.id] == nil { ids[note.id] = i }
            earliest.append(min(earliest.last ?? note.end, note.end))
        }
        for i in notes.indices.reversed() {
            let end = notes[i].end
            latest[i] = i + 1 < notes.count ? max(latest[i+1], end) : end
        }
        byID = ids
        earliestEnd = earliest
        latestEnd = latest
    }

    subscript(id: String) -> Note? { byID[id].map { all[$0] } }

    /// A topic may prepend more than one component. Filenames contain no slash.
    func row(_ id: String) -> Note? {
        guard let slash = id.lastIndex(of: "/") else { return self[id] }
        return self[String(id[id.index(after: slash)...])]
    }

    private func first(_ matches: (Int) -> Bool) -> Int {
        var low = 0, high = all.count
        while low < high {
            let middle = low + (high - low) / 2
            if matches(middle) { high = middle } else { low = middle + 1 }
        }
        return low
    }

    func previous(before date: Date) -> Note? {
        let index = first { earliestEnd[$0] <= date }
        return index == all.count ? nil : all[index]
    }

    func children(of note: Note, in span: Range<Date>) -> [Note] {
        guard note.long, note.readable, note.start < note.end else { return [] }
        let bounds = (note.start ..< note.end).clamped(to: span)
        return bounds.isEmpty ? [] : overlapping(bounds).filter(note.holds)
    }

    func overlapping(_ span: Range<Date>) -> [Note] {
        let start = first { all[$0].start < span.upperBound }
        let end = first { latestEnd[$0] <= span.lowerBound }
        guard start < end else { return [] }
        return all[start..<end].filter { $0.end > span.lowerBound }
    }
}
