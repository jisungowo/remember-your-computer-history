extension SourceNote {
    /// Use the summary's original local minute and its redacted display fields.
    init(time: String, title: String, description: String, overview: String?, activity: String?) {
        let id = WorkDiscovery.identifier(time + "|" + title + "|" + description)
        self.init(id: id, time: time, title: title, description: description,
                  overview: overview, activity: activity)
    }
}

extension SuggestionBoard {
    var visibleCards: [Card] { cards.filter(\.readyToSuggest) }
}
