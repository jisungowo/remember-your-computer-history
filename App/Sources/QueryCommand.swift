import Foundation

/// `--query`: the same questions as over MCP, for whoever can run a command.
enum QueryCommand {
    static let usage = """
    Usage: MacHistory --query COMMAND [OPTIONS]

      sessions                   List session starts, first and last record times, scope and counts of gaps between segments.
      periods [--minutes N]      Group rows by app and action in 15- or 360-minute windows (default 360).
      recent                     List recent records, newest first.
      find [--text 'term']       Search literal text, including the clipboard. Omit --text to read stdin.
      show 'ref'                 Read a record. Use --field NAME for one field and --offset N to continue.
      summaries                  List summaries. Filter with --text 'term' or --suggestions, or both.
      statistics                 Estimate time at the Mac and by app and site, and count actions.
                                 Defaults to today. The range expands to whole minutes up to now.
      summary 'file'             Read a summary by filename. Use --offset N to continue.

    Options for sessions, periods, recent, find, summaries and statistics
      --since TIME  --before TIME    ISO 8601 with a time zone. Include the start and exclude the end.
                                     For statistics, --before requires --since.
      --limit N                      Set the result limit per list, 1 to 100 (default 20).
      --oldest                       Start with the oldest match, except for statistics.

    Command-specific options
      --app BUNDLE_ID  --session ID  Filter sessions, periods, recent or find.
      --kind KIND                    Filter periods, recent or find. Request system rows explicitly.
      --field NAME                   Search one stored field with find or read one field with show.
      --offset N                     Zero-based Unicode scalar offset. With show, also specify --field.
      --suggestions                  Only list summaries with a skill or automation suggestion.

    Kinds: \(Record.actions.joined(separator: " "))
    Raw event names such as mouse.click also work.
    Fields: \((Record.fields + Record.rebuilt).joined(separator: " "))
    For reconstructed fields, use show 'ref' --field full_screen or show 'ref' --field on_screen.
    """

    /// A folder of its own, for the checks. Nothing else can point it elsewhere.
    private static func place(_ arguments: inout [String]) -> Query? {
        guard arguments.first == "--in" else { return .installed }
        guard arguments.count > 1, arguments[1].hasPrefix("/private/tmp/ch-"), !arguments[1].contains("..") else { return nil }
        let home = URL(fileURLWithPath: arguments[1])
        arguments.removeFirst(2)
        return Query(root: home.appendingPathComponent("Mac History/Data.noindex/Records"), summaries: home.appendingPathComponent("Memory/resources"))
    }

    static func run(_ arguments: [String]) -> Int32 {
        var arguments = arguments
        guard let query = place(&arguments), let command = arguments.first, !["help", "--help", "-h"].contains(command) else {
            print(usage)
            return arguments.isEmpty ? 2 : 0
        }
        do {
            print(json(try answer(query, command, Array(arguments.dropFirst()))))
            return 0
        } catch {
            print(json((error as? Query.Problem ?? Query.Problem("records_unreadable")).json))
            return 1
        }
    }

    static func json(_ value: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])).map { String(decoding: $0, as: UTF8.self) } ?? #"{"error":"no_answer"}"#
    }

    private static func answer(_ query: Query, _ command: String, _ arguments: [String]) throws -> [String: Any] {
        var sent = [String: Any](), free = [String](), rest = arguments[...]
        while let word = rest.popFirst() {
            guard word.hasPrefix("--") else { free.append(word); continue }
            let name = String(word.dropFirst(2))
            if name == "oldest" || name == "suggestions" { sent[name] = true; continue }
            guard let value = rest.popFirst() else { throw Query.Problem("missing_value_of_" + name) }
            sent[name] = ["limit", "offset", "minutes"].contains(name) ? Int(value) ?? -1 : value
        }
        if command == "find", sent["text"] == nil {
            sent["text"] = String(decoding: FileHandle.standardInput.readDataToEndOfFile().prefix(20_000), as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        if let first = free.first { sent["ref"] = first }
        guard free.count <= 1 else { throw Query.Problem("unknown_option") }
        return try query.answer(command, sent)
    }
}

extension Query {
    static func date(_ text: String) -> Date? {
        // Only take the fast path for the exact form that we write. A
        // normalized invalid day must never acquire a different meaning.
        let fractions = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        if text.hasSuffix("Z") {
            let bytes = text.utf8.count
            if bytes == 20, let time = try? Date(text, strategy: .iso8601),
               Limits.utc(time) == text { return time }
            if (bytes == 24 || bytes == 27), let time = try? Date(text, strategy: fractions),
               Limits.text(Limits.micros(time), .gmt) == text { return time }
        }
        return ISO8601DateFormatter().date(from: text) ?? (try? Date(text, strategy: fractions))
    }

    /// The options that each question takes.
    static let questions: [String: Set<String>] = [
        "sessions": ["since", "before", "app", "session", "limit", "oldest"],
        "periods": ["since", "before", "app", "session", "kind", "minutes", "limit", "oldest"],
        "recent": ["since", "before", "app", "session", "kind", "limit", "oldest"],
        "find": ["since", "before", "app", "session", "kind", "limit", "oldest", "field", "text"],
        "show": ["ref", "field", "offset"],
        "summaries": ["since", "before", "text", "limit", "oldest", "suggestions"],
        "summary": ["ref", "offset"],
        "statistics": ["since", "before", "limit"]
    ]

    /// One question from outside, by name. What it does not know is refused,
    /// since an option that is overlooked gives a wrong answer.
    func answer(_ name: String, _ sent: [String: Any]) throws -> [String: Any] {
        guard let known = Self.questions[name] else { throw Problem("unknown_command") }
        if let strange = sent.keys.sorted().first(where: { !known.contains($0) }) { throw Problem("unknown_option_" + strange) }
        func text(_ key: String) throws -> String? {
            guard let value = sent[key] else { return nil }
            guard let text = value as? String, !text.isEmpty else { throw Problem("invalid_" + key) }
            return text
        }
        func number(_ key: String, _ usual: Int) throws -> Int {
            guard let value = sent[key] else { return usual }
            guard Sent.number(value) != nil, let number = value as? Int else { throw Problem("invalid_" + key) }
            return number
        }
        func time(_ key: String) throws -> Date? {
            guard let text = try text(key) else { return nil }
            guard let date = Self.date(text) else { throw Problem("invalid_" + key + "_time_needs_a_zone") }
            return date
        }
        let ask = Ask(session: try text("session"), app: try text("app"), action: try text("kind"), since: try time("since"), before: try time("before"),
                      term: try text("text"), field: try text("field"))
        if let since = ask.since, let before = ask.before, since >= before { throw Problem("since_is_not_before_before") }
        if let action = ask.action, !Record.names.contains(action) { throw Problem("unknown_kind", Record.names) }
        if let field = ask.field, name == "find", !Record.fields.contains(field) { throw Problem("unknown_field", Record.fields) }
        guard sent["oldest"] == nil || Sent.truth(sent["oldest"]) != nil else { throw Problem("invalid_oldest") }
        let limit = try number("limit", 20), oldest = Sent.truth(sent["oldest"]) ?? false, offset = try number("offset", 0)
        switch name {
        case "sessions": return try sources(ask, limit: limit, oldest: oldest)
        case "periods": return try periods(ask, minutes: number("minutes", 360), limit: limit, oldest: oldest)
        case "recent": return try list(ask, limit: limit, oldest: oldest)
        case "find":
            guard ask.term != nil else { throw Problem("invalid_text") }
            return try list(ask, limit: limit, oldest: oldest)
        case "statistics": return try figures(ask, limit: limit)
        case "summaries":
            guard sent["suggestions"] == nil || Sent.truth(sent["suggestions"]) != nil else { throw Problem("invalid_suggestions") }
            return try written(ask, limit: limit, oldest: oldest, suggestionsOnly: Sent.truth(sent["suggestions"]) ?? false)
        default:
            guard let ref = try text("ref") else { throw Problem("invalid_ref") }
            return name == "show" ? try show(ref, field: ask.field, offset: offset) : try summary(ref, offset: offset)
        }
    }
}
