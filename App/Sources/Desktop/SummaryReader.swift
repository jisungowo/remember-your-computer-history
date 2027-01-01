import SwiftUI

/// The reader and its table of contents display the same parse. Titles of
/// built-in sections are localized when displayed, even after a language change.
struct Passage: Identifiable, Sendable {
    let id: Int
    let heading: String
    var text: [String]
    let kind: String
    var compact: Bool { kind == "prior" || kind == "context" || kind == "sources" }
    var title: String {
        switch kind {
        case "intro": return ""
        case "prior": return Words.summaries.earlierProgress
        case "context": return Words.summaries.background
        case "topics": return Words.summaries.details
        case "sources": return Words.summaries.sources
        default: return heading
        }
    }

    static func read(_ body: String) -> [Passage] {
        var items = [Passage(id: 0, heading: "", text: [], kind: "body")]
        for raw in body.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if line.hasPrefix("#") {
                let title = String(line.drop(while: { $0 == "#" || $0 == " " }))
                let kind: String
                switch title.lowercased() {
                case "memory summary": kind = "intro"
                case "relevant prior context": kind = "prior"
                case "important non-obvious context about the user": kind = "context"
                case "recording summary": kind = "topics"
                case "citations": kind = "sources"
                default: kind = "body"
                }
                items.append(Passage(id: items.count, heading: title, text: [], kind: kind))
            } else { items[items.count-1].text.append(line) }
        }
        return items.filter { !$0.text.isEmpty || $0.kind == "body" && !$0.heading.isEmpty }
    }
}

struct ReaderDocument: Sendable {
    let sections: [Passage]
    let firstCompact: Int?

    init(_ note: Note) {
        let original = Passage.read(note.body)
        let folded = original.filter(\.compact)
        firstCompact = folded.first?.id
        sections = original.filter { !$0.compact } + folded
    }
}

/// One in-flight read per window. Selection changes before a new document
/// arrives, so neither the previous text nor its outline can be shown.
@MainActor @Observable
final class SummaryReader {
    private(set) var note: Note?
    private(set) var document: ReaderDocument?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored var pendingY: CGFloat?

    func show(_ next: Note?, in store: DesktopStore) {
        guard next != note else { return }
        task?.cancel()
        task = nil
        pendingY = note?.id == next?.id ? store.readerMarker?.enclosingScrollView?.contentView.bounds.origin.y : nil
        note = next
        document = nil
        guard let next else { return }
        task = Task { [weak self, weak store] in
            guard let loaded = try? await DesktopQuery.read({ _ in ReaderDocument(next) }),
                  !Task.isCancelled, let self, self.note == next, let store else { return }
            document = loaded
            task = nil
            // Restore only after the target paragraphs exist, including
            // when a slow disk read outlasts the original navigation.
            let offset = pendingY
            pendingY = nil
            guard store.query.isEmpty else { return }
            if let y = offset {
                store.restoreScrollPosition(y)
            } else if !store.readerSection.isEmpty {
                store.scrollTo(store.readerSection)
            }
        }
    }
}
