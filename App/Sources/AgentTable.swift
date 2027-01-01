import Foundation

/// The one MCP table we know how to manage. Retain the original lines and
/// their offsets so removing the entry never requires a second parse or a
/// search for similar text in comments, examples, or other sections.
struct AgentTable {
    private typealias Line = (text: String, top: Bool)
    private let lines: [Line]
    private let range: Range<Int>?

    private static let name = #"(?:mac-history|"mac-history"|'mac-history')"#
    private static let root = try! NSRegularExpression(pattern: #"^(?:mcp_servers|"mcp_servers"|'mcp_servers')\s*[.=]"#)
    private static let head = try! NSRegularExpression(pattern: #"^\[\s*(?:mcp_servers|"mcp_servers"|'mcp_servers')\s*\.\s*"# + name + #"\s*\]\s*(?:#.*)?$"#)
    private static let mention = try! NSRegularExpression(pattern: #"(?:^|[.\[{,\s])"# + name + #"\s*[.\]=]"#)
    private static let command = try! NSRegularExpression(pattern: #"^command\s*=\s*(?:"([^"\\]*)"|'([^']*)')\s*(?:#.*)?$"#)
    private static let arguments = try! NSRegularExpression(pattern: #"^args\s*=\s*\[\s*(?:"([^"\\]*)"|'([^']*)')\s*,?\s*\]\s*(?:#.*)?$"#)

    private static func match(_ rule: NSRegularExpression, _ text: String) -> NSTextCheckingResult? {
        rule.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
    }

    /// Nil means we cannot tell, including a root entry occupying the key.
    /// A valid file with no table has a nil registration.
    init?(_ text: String) {
        guard let lines = OthersFiles.toml(text) else { return nil }
        self.lines = lines
        guard text.contains("mcp_servers") || text.contains(Agents.entry) else { range = nil; return }
        var start: Int?, end = lines.endIndex
        var beforeSections = true, mentioned = false
        for (i, line) in lines.enumerated() where line.top {
            let bare = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if bare.hasPrefix("[") {
                beforeSections = false
                if start != nil { end = min(end, i) }
                if bare.contains(Agents.entry), Self.match(Self.head, bare) != nil {
                    guard start == nil else { return nil }
                    start = i
                }
            } else if beforeSections && bare.contains("mcp_servers") && Self.match(Self.root, bare) != nil {
                return nil
            }
            if start == nil && !mentioned && !bare.hasPrefix("#") && bare.contains(Agents.entry) {
                mentioned = Self.match(Self.mention, bare) != nil
            }
        }
        guard let start else {
            if mentioned { return nil }
            range = nil
            return
        }
        while end > start + 1, lines[end - 1].top, lines[end - 1].text.allSatisfy(\.isWhitespace) { end -= 1 }
        range = start..<end
    }

    var present: Bool { range != nil }
    var registration: String? {
        range.map { lines[$0].map(\.text).joined(separator: "\n") }
    }

    func calls(_ executable: String) -> Bool {
        guard let range else { return false }
        func value(_ rule: NSRegularExpression, _ text: String) -> String? {
            guard let found = Self.match(rule, text) else { return nil }
            for i in 1..<found.numberOfRanges {
                if let range = Range(found.range(at: i), in: text) { return String(text[range]) }
            }
            return nil
        }
        var command: String?, arguments: String?
        for line in lines[range].dropFirst() where line.top {
            let bare = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if bare.hasPrefix("command"), let path = value(Self.command, bare) { command = path }
            if bare.hasPrefix("args"), let args = value(Self.arguments, bare) { arguments = args }
        }
        return command == executable && arguments == "--mcp"
    }

    func removingRegistration() -> String? {
        guard let range else { return nil }
        var rest = lines.map(\.text)
        let start = range.lowerBound
        rest.removeSubrange(range)
        if start > 0, rest[start - 1].isEmpty, rest[start...].first.map(\.isEmpty) ?? true {
            rest.remove(at: start - 1)
        }
        return rest.joined(separator: "\n")
    }
}
