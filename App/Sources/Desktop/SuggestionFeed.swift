import Foundation

// 应用核对工作依据，界面按返回的引用找来源。已生成的建议没有展示期限。
struct Suggestion: Hashable, Sendable {
    let type, name, detail: String
    let explanation, observation: String?
    let references: [String]

    init?(_ row: [String:Any]) {
        func text(_ key:String) -> String? {
            guard let value = (row[key] as? String)?.trimmingCharacters(in:.whitespacesAndNewlines),
                  !value.isEmpty else { return nil }
            return value
        }
        guard let type = text("type"), ["skill","automation"].contains(type),
              let title = text("name"), let request = text("description") else { return nil }
        self.type = type
        name = title
        detail = request
        explanation = text("explanation")
        observation = text("observation")
        if let value = row["references"] {
            guard let refs = value as? [String] else { return nil }
            var seen = Set<String>()
            references = refs.filter { seen.insert($0).inserted }
        } else { references = [] }
    }
    var summary: String { explanation ?? detail }
}

struct SuggestionFeed {
    enum Status { case ready, loading, partial, failed }
    var items: [Idea] = []
    var status: Status = .ready

    mutating func keepSources(in index: NoteIndex) {
        items.removeAll { item in
            index[item.id] != item.origin || item.sources.contains { index[$0.id] != $0 }
        }
    }

    /// Use the same global evidence and legacy deduplication as the AI tools.
    /// Folding a summary, or moving to a different day, never expires a card.
    static func load(_ index: NoteIndex, now: Date = Date()) async throws -> Self {
        try await DesktopQuery.read { _ in try collect(index, now: now) }
    }

    static func collect(_ index: NoteIndex, now: Date) throws -> Self {
        let notes = index.all
        let cards = SummaryFile.suggestions(notes.map(\.file), now: now)
        var partial = notes.contains { !$0.readable }
        var items = [Idea]()
        for (id, value) in cards {
            try Task.checkCancellation()
            guard let card = Suggestion(value.value), let origin = index[id], origin.readable else {
                partial = true
                continue
            }
            let refs = card.references.isEmpty ? [id] : card.references
            let sources = refs.compactMap { index[$0] }.filter(\.readable)
            guard sources.count == refs.count else { partial = true; continue }
            items.append(Idea(origin: origin, suggestion: card, sources: sources))
        }
        items.sort { ($0.origin.end, $0.id) > ($1.origin.end, $1.id) }
        return Self(items: items, status: partial ? .partial : .ready)
    }
}
