import Foundation

enum HistoryRanker {
    private static func bag(_ text: String) -> Set<String> {
        let folded = text.precomposedStringWithCompatibilityMapping
            .folding(options: .caseInsensitive, locale: nil)
        let words = folded.unicodeScalars.split { scalar in
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter,
                 .otherLetter, .decimalNumber, .letterNumber, .otherNumber: return false
            default: return true
            }
        }
        var terms = Set<String>()
        for word in words {
            if word.allSatisfy({ $0.properties.numericType == .decimal || $0.properties.numericType == .digit }) {
                continue
            }
            let ascii = word.allSatisfy(\.isASCII)
            let letters = Array(word)
            if ascii && letters.count > 2 {
                let token = String(word)
                let suffix = ["ing", "ed", "s"].first(where: token.hasSuffix)
                terms.insert("w" + token.dropLast(suffix?.count ?? 0))
            }
            let width = ascii ? 4 : 2
            if letters.count >= width {
                for i in 0...(letters.count - width) {
                    terms.insert("x" + String(String.UnicodeScalarView(letters[i..<(i + width)])))
                }
            } else if !ascii {
                terms.insert("u" + String(word))
            }
        }
        return terms
    }

    // Count Unicode scalars in compact JSON, escaping quotes, backslashes and control characters.
    private static func length(_ item: WorkItem) -> Int {
        let empty = #"{"id":"","time":"","action":""}"#.utf8.count
        return [item.id, item.time, item.action].reduce(empty) { count, field in
            field.unicodeScalars.reduce(count) { n, scalar in
                switch scalar.value {
                case 8, 9, 10, 12, 13, 34, 92: return n + 2
                case 0...31: return n + 6
                default: return n + 1
                }
            }
        }
    }

    private struct Features {
        let keys: Set<String>
        let tags: Set<String>
        let minute: Int?

        init(_ item: WorkItem) {
            let terms = item.tags.joined(separator: " ")
            keys = bag(item.action + " " + terms)
            let parts = terms.lowercased().unicodeScalars.split { !(97...122).contains($0.value) }
            tags = Set(parts.filter { $0.count >= 3 }.map { String($0) })
            let clock = item.time.suffix(5).split(separator: ":")
            if clock.count == 2, let h = Int(clock[0]), let m = Int(clock[1]),
               (0..<24).contains(h), (0..<60).contains(m) {
                minute = h * 60 + m
            } else {
                minute = nil
            }
        }
    }

    static func select(current: [WorkItem], history: [WorkItem], budget: Int = 2380) -> [WorkItem] {
        guard !history.isEmpty, budget >= 2 else { return [] }
        let sizes = history.map(length)
        if sizes.reduce(1 + history.count, +) <= budget { return history }
        guard !current.isEmpty else { return [] }

        let items = (current + history).map(Features.init)
        var df = [String: Int]()
        for item in items {
            for key in item.keys { df[key, default: 0] += 1 }
        }
        var weights = [String: Double]()
        for (key, count) in df {
            let idf = 1 + log(Double(items.count + 1) / Double(count + 1))
            weights[key] = idf * idf * (key.hasPrefix("w") ? 1.45 : 1)
        }
        func mass(_ keys: Set<String>) -> Double {
            keys.sorted().reduce(0) { $0 + weights[$1, default: 0] }
        }
        let norms = items.map { max(0.01, sqrt(mass($0.keys))) }
        var links = [Int: (score: Double, target: Int)]()
        for j in history.indices where sizes[j] + 2 <= budget {
            let k = current.count + j
            let past = items[k]
            for i in current.indices {
                let now = items[i]
                let overlap = now.keys.intersection(past.keys)
                guard !overlap.isEmpty else { continue }
                let sim = mass(overlap) / (norms[i] * norms[k])
                let shared = now.tags.intersection(past.tags).count
                let tagSim = Double(shared) / Double(max(1, now.tags.count + past.tags.count - shared))
                var bonus = 1.0
                if let a = now.minute, let b = past.minute {
                    let delta = abs(a - b)
                    bonus += 0.08 * exp(-Double(min(delta, 1440 - delta)) / 90)
                }
                let score = (sim + 0.36 * tagSim) * bonus
                if score >= 0.024 && score >= (links[j]?.score ?? 0) {
                    links[j] = (score, i)
                }
            }
        }

        var selected = [Int]()
        var remaining = budget - 2
        var counts = [Int](repeating: 0, count: current.count)
        var days = [[Substring: Int]](repeating: [:], count: current.count)
        func rank(_ link: (key: Int, value: (score: Double, target: Int))) -> (Double, String, Int) {
            let i = link.value.target
            let time = history[link.key].time
            let dayCount = days[i][time.prefix(10), default: 0]
            let penalty = 1 + 0.14 * Double(counts[i]) + 0.20 * Double(dayCount)
            return (link.value.score / penalty, time, link.key)
        }
        while !links.isEmpty {
            let separator = selected.isEmpty ? 0 : 1
            let fitting = links.lazy.filter { sizes[$0.key] + separator <= remaining }
            guard let best = fitting.max(by: { rank($0) < rank($1) }) else { break }
            let j = best.key, i = best.value.target
            links.removeValue(forKey: j)
            remaining -= sizes[j] + separator
            selected.append(j)
            counts[i] += 1
            days[i][history[j].time.prefix(10), default: 0] += 1
        }
        return selected.sorted().map { history[$0] }
    }
}
