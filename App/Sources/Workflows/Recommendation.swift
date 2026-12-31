import Foundation

struct WorkWindow: Codable {
    let start, end: Date
    let items: [WorkItem]
    let notes: [SourceNote]
}

struct Recommendation {
    struct Response: Decodable {
        let suggestion: Proposal?
        enum CodingKeys: CodingKey { case suggestion }
        init(from decoder: Decoder) throws {
            let box = try decoder.container(keyedBy: CodingKeys.self)
            guard box.contains(.suggestion) else { throw WorkDiscovery.Invalid.format }
            suggestion = try box.decodeIfPresent(Proposal.self, forKey: .suggestion)
        }
    }
    let current: [WorkItem]
    let history: [WorkItem]
    let payload: WorkDiscovery.DecisionInput

    init(window: WorkWindow, earlier: [WorkWindow], language: String) throws {
        guard window.start < window.end else { throw WorkDiscovery.Invalid.format }
        let prior = earlier.filter { $0.start < $0.end && $0.end <= window.start }
            .sorted { $0.start < $1.start }
        current = window.items
        history = HistoryRanker.select(current: current, history: prior.flatMap(\.items))
        let wanted = Set((current + history).flatMap(\.sources))
        var notes = [String: SourceNote]()
        for batch in prior + [window] {
            for note in batch.notes where wanted.contains(note.id) {
                guard notes.updateValue(note, forKey: note.id) == nil else { throw WorkDiscovery.Invalid.duplicate }
            }
        }
        payload = try WorkDiscovery.decision(current: current, history: history, sources: notes, language: language)
    }
}
