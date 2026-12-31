import Foundation

struct Proposal: Codable {
    let start: String
    let name: String
    let description: String
    let citations: [String]
    var explanation: String? = nil
    var language: String? = nil
}

struct Card: Codable {
    let kind: String
    let name: String
    let description: String
    let dates: [String]
    let weekdays: [Int]
    let ids: [String]
    var explanation: String? = nil
    var language: String? = nil
    var start: String? = nil
}

/// Fold authoritative batches chronologically. After replacement or deletion,
/// replay the surviving batches on a fresh board so obsolete links disappear.
struct SuggestionBoard {
    var cards: [Card] = []

    @discardableResult
    mutating func apply(_ proposal: Proposal, current: [WorkItem], history: [WorkItem]) -> Bool {
        let kind: String
        switch proposal.start {
        case "request": kind = "skill"
        case "obligation", "arrival": kind = "automation"
        default: return false
        }
        let name = proposal.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = proposal.description.trimmingCharacters(in: .whitespacesAndNewlines)
        let cited = Set(proposal.citations)
        guard !name.isEmpty, !description.isEmpty,
              cited.count >= 2, cited.count == proposal.citations.count, current.contains(where: { cited.contains($0.id) }) else { return false }

        // Validate every reference before changing the board. IDs are opaque.
        let timestamp = Self.formatter("yyyy-MM-dd HH:mm")
        var dates = Set<String>()
        var ids = Set<String>()
        for item in current + history where cited.contains(item.id) {
            guard !item.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  ids.insert(item.id).inserted,
                  let date = timestamp.date(from: item.time),
                  timestamp.string(from: date) == item.time else { return false }
            dates.insert(String(item.time.prefix(10)))
        }
        guard ids == cited else { return false }

        // A single proposal can connect multiple formerly separate cards.
        let matches = cards.indices.filter { !cited.isDisjoint(with: cards[$0].ids) }
        var retained: Card?
        for index in matches {
            let card = cards[index]
            ids.formUnion(card.ids)
            dates.formUnion(card.dates)
            // Preserve the first visible on-demand action. Later uses add evidence.
            // A newly observed automatic start can still replace a manual action.
            if kind == "skill", card.kind == "automation", retained?.kind != "automation" {
                retained = card
            } else if kind == "skill", card.kind == "skill", card.readyToSuggest, retained == nil {
                retained = card
            }
        }
        // Upgrade old manual cards as a unit. Never pair an old request
        // with a new explanation or a different language. A manual proposal
        // cannot supply copy for an already established automatic trigger.
        if let old = retained, old.kind == kind,
           (old.explanation == nil && proposal.explanation != nil) ||
           (proposal.language != nil && old.language != proposal.language) {
            retained = nil
        }
        let finalKind = retained?.kind ?? kind
        let days = dates.sorted()
        let merged = Card(kind: finalKind, name: retained?.name ?? name,
                          description: retained?.description ?? description, dates: days,
                          weekdays: Self.weekdays(kind: finalKind, dates: days), ids: ids.sorted(),
                          explanation: retained == nil ? proposal.explanation : retained?.explanation,
                          language: retained == nil ? proposal.language : retained?.language,
                          start: retained?.start ?? proposal.start)
        if let first = matches.first {
            cards[first] = merged
            for index in matches.dropFirst().reversed() { cards.remove(at: index) }
        } else {
            cards.append(merged)
        }
        return true
    }

    /// Display only. Never let a paraphrase contribute evidence, change
    /// eligibility or bridge two otherwise independent sets of citations.
    static func distinct(_ newestFirst: [Card]) -> [Card] {
        func wording(_ text: String) -> String {
            let value = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
                .replacingOccurrences(of: #"[。.!！]+$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"(?<=\p{Han}) (?=[A-Za-z0-9])|(?<=[A-Za-z0-9]) (?=\p{Han})"#,
                                      with: "", options: .regularExpression)
            // Allow sentence case without equating e.g. two branch names.
            guard let initial = value.first, initial.isUppercase, value.dropFirst().first?.isLowercase == true else { return value }
            return initial.lowercased() + value.dropFirst()
        }
        var seen = Set<[String]>()
        return newestFirst.filter { card in
            // Compare both texts. Ignore polite prefixes and explicit
            // repetition in a title, never the object, quantities or cadence.
            let request = wording(card.description.replacingOccurrences(
                of: #"(?i)^\s*(?:(?:请|麻烦)?帮我|请你|麻烦你|please |(?:could|can) you (?:please )?)"#,
                with: "", options: .regularExpression))
            var title = wording(card.name)
            // An explicit "each" can be redundant for an item-by-item
            // check. Keep it when it changes the scale of a calculation.
            if title.range(of: #"(?i)[\p{N}总数量额均率]|合计|小计|\b(total|sum|count|average|amount|rate|quantity)\b"#,
                           options: .regularExpression) == nil {
                title = title.replacingOccurrences(
                    of: #"^(核对|比对|检查|校验|复核|校对)每[批笔份条张封](?![一二三四五六七八九十百千万亿两])"#,
                    with: "$1", options: .regularExpression)
                    .replacingOccurrences(of: #"^(check|compare|verify|review) each batch of "#, with: "$1 ", options: .regularExpression)
            }
            return seen.insert([card.kind, card.start ?? "", title, request]).inserted
        }
    }

    // Use a fixed zone for arithmetic on local civil dates. No conversion from
    // the device's current zone or daylight-saving transition should shift a day.
    private static func formatter(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = pattern
        return formatter
    }

    static func weekdays(kind: String, dates: [String]) -> [Int] {
        guard kind == "automation", dates.count >= 2 else { return [] }
        let formatter = formatter("yyyy-MM-dd")
        var calendar = Calendar(identifier: .iso8601)
        calendar.timeZone = formatter.timeZone
        var weeks: [Date: Set<Int>] = [:]
        for day in dates {
            guard let date = formatter.date(from: day), formatter.string(from: date) == day,
                  let monday = calendar.dateInterval(of: .weekOfYear, for: date)?.start else { return [] }
            let weekday = (calendar.component(.weekday, from: date) + 5) % 7
            weeks[monday, default: []].insert(weekday)
        }
        guard let latest = weeks.keys.max(),
              let previous = calendar.date(byAdding: .day, value: -7, to: latest),
              let days = weeks[latest], days == weeks[previous] else { return [] }
        return days.sorted()
    }
}
