import Foundation
import RecorderStore

/// The two independent requests take only JSON. Neither receives the summary
/// instructions, record locations, previous proposals or the private index.
struct WorkflowInstructions {
    let extract: String
    let decide: String

    init?(in folder: URL? = Bundle.main.resourceURL) {
        guard let folder,
              let first = try? String(contentsOf: folder.appendingPathComponent("WorkItems.md"), encoding: .utf8),
              let second = try? String(contentsOf: folder.appendingPathComponent("SuggestionDecision.md"), encoding: .utf8),
              !first.isEmpty, !second.isEmpty else { return nil }
        extract = first
        decide = second
    }
}

extension WorkDiscovery {
    // Mask before shortening. The last identifier may otherwise be only a fragment.
    private static let privateText = try! NSRegularExpression(pattern:
        #"(?i)sk-[\w-]{8,}|gh[pousr]_[a-z0-9_]{10,}|AKIA[a-z0-9]{12,}|Bearer\s+\S+|[\w.%+\-]+@[\w.\-]+\.\w+|(?:https?|file)://\S+|(?:key|token|password|secret)\s*[:=]\s*\S+|(?:~?/)(?:[\w.\-]+/)+[^\s`，。]*|[a-f0-9]{8}-(?:[a-f0-9]{4}-){3}[a-f0-9]{12}|[a-z0-9_=\-]{36,}|(?:\+?\d[ -]?){10,}"#)

    static func masked(_ text: String) -> String {
        let clean = Redaction.clean(text)
        let hidden = privateText.stringByReplacingMatches(in: clean, range: NSRange(clean.startIndex..., in: clean), withTemplate: "[masked]")
        return hidden.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

extension SourceNote {
    init?(_ text: String, time: String, full: Bool) {
        guard let head = SummaryFile.head(text) else { return nil }
        var opening = [String](), details = [String]()
        if full {
            enum Section { case opening, details, other }
            var section = Section.other
            for line in text.components(separatedBy: "\n") {
                let heading = line.trimmingCharacters(in: .whitespaces).lowercased()
                if heading == "## citations" { break }
                if heading == "## memory summary" { section = .opening; continue }
                if heading == "## recording summary" { section = .details; continue }
                if section == .opening && heading.hasPrefix("##") { section = .other }
                if section == .opening { opening.append(line) }
                if section == .details { details.append(line) }
            }
        }
        let clean = WorkDiscovery.masked
        self.init(time: time, title: clean(head.title), description: clean(head.detail),
                  overview: full ? clean(opening.joined(separator: "\n")) : nil,
                  activity: full ? clean(details.joined(separator: "\n")) : nil)
    }
}
