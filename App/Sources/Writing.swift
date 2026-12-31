import CFNetwork
import Foundation

/// Who writes summaries, as the user has chosen it. One at a time, and
/// nothing goes to any other.
enum SummaryWriter: Codable, Hashable, Sendable {
    /// Installed on this Mac, with the sign-in of the user.
    case codex, claude
    case assistant(AssistantCLI)
    /// A model behind an address, with a key of the user.
    case service(ModelService)

    var name: String {
        switch self {
        case .codex: return "Codex"
        case .claude: return "Claude Code"
        case .assistant(let cli): return cli.agent.name
        case .service(let service): return service.name
        }
    }
    /// Where what it reads goes.
    var company: String {
        switch self {
        case .codex: return "OpenAI"
        case .claude: return ClaudeCode.company()
        case .assistant(let cli): return cli.company
        case .service(let service): return service.host
        }
    }
    /// Who reads what and who gets it, for an AI that has to ask.
    /// Ask mode still permits file reads in Cursor. A normal summary
    /// can use it but the additional, input-only passes cannot.
    var supportsWorkflows: Bool { self != .assistant(.cursor) }
    var workflowNotice: String {
        supportsWorkflows ? "长摘要写完后，同一个 AI 还会分两步寻找建议。先从短摘要提取任务，再结合此前 14 天内相关的摘要片段判断是否值得推荐，可能额外占用额度或产生费用。" : ""
    }
    var workflowUsage: String {
        supportsWorkflows ? "For each long summary this same writer may perform two additional steps, extracting tasks and reviewing them against relevant summary excerpts from the preceding 14 days. This can consume quota or incur additional charges." : ""
    }
    var sends: String { [delivery, workflowUsage].filter { !$0.isEmpty }.joined(separator: " ") }
    private var delivery: String {
        let files = "It may open files of this Mac that were used then, and what it reads is sent as well."
        switch self {
        case .codex, .claude: return "\(name) on this Mac reads the raw records of that time and the summaries before, and sends them to \(company) with the account of the user, which uses up its quota. " + files
        case .assistant: return "\(name) on this Mac sends the raw records of that time and the summaries before to \(company) and its model provider using the signed-in account. This uses its quota, can incur extra charges and may leave session history in that client." + (self == .assistant(.copilot) ? " With a Microsoft 365 model, Microsoft receives the input and the organization is billed." : "") + (opensFiles ? " " + files : "")
        case .service(let service): return "the raw records of that time and the summaries before are sent to \(service.name) (\(company), model \(service.model)) with the key of the user, which can cost money there."
        }
    }
    /// The same for the user.
    var consequence: String { notice + workflowNotice }
    private var notice: String {
        switch self {
        case .codex, .claude: return "有活动的每 15 分钟和每 6 小时，本机的 \(name) 会读这段时间的原始记录和之前的摘要，用你的账号发给 \(company)，占用你的 \(name) 额度。原始记录包括剪贴板，在排除的应用和隐身窗口里复制的也在内。写的时候它可能打开这段时间用到的本机文件，读到的内容也会发给它。文件在桌面、文稿这些位置时，macOS 会先问你。"
        case .assistant: return "有活动的每 15 分钟和每 6 小时，本机的 \(name) 会用已登录的账号，把这段时间的原始记录和之前的摘要发给 \(company) 及所用模型的提供方。原始记录包括剪贴板，在排除的应用和隐身窗口里复制的也在内。会占用账号额度，按套餐和模型可能另收费。助手可能保留会话。" + (self == .assistant(.copilot) ? "选用 Microsoft 365 模型时，记录交给 Microsoft，计入组织额度。" : "") + (opensFiles ? "它还可能只读打开本机文件，内容也会发出去。" : "")
        case .service(let service): return "有活动的每 15 分钟和每 6 小时，这段时间的原始记录和之前的摘要会发给 \(service.name)（\(company)，模型 \(service.model)），用你填的密钥，费用由你和它结算。原始记录包括剪贴板，在排除的应用和隐身窗口里复制的也在内。它读不到本机文件。"
        }
    }
    var charge: String {
        switch self {
        case .service: return "费用由你和它结算"
        case .assistant: return "占用你的 \(name) 额度，可能另收费"
        case .codex, .claude: return "占用你的 \(name) 额度"
        }
    }
    /// It looks through the files of records itself. The others get them as text.
    var opensRecords: Bool { self == .codex }
    /// It can open files of this Mac that the user worked on.
    var opensFiles: Bool { self == .codex || self == .claude || self == .assistant(.cursor) }
    /// The one it writes with where the user has not chosen another.
    var usual: String {
        switch self {
        case .codex: return Codex.model
        case .claude: return ClaudeCode.model
        case .assistant(let cli): return cli.usual
        case .service(let service): return service.model
        }
    }
    /// How a setting names it. No two services have the same name.
    var id: String {
        switch self {
        case .codex: return "codex"
        case .claude: return "claude-code"
        case .assistant(let cli): return cli.agent.rawValue
        case .service(let service): return Self.own + service.name
        }
    }
    static let own = "own:"
    static let local: [SummaryWriter] = [.codex, .claude] + AssistantCLI.allCases.map(SummaryWriter.assistant)

    /// Check only what the sender itself would find. The paths searched for
    /// registering an MCP server can include other copies of the programs.
    enum Setup: String { case detected, notFound, configured, missingKey }
    func setup(_ keys: Keys) -> Setup {
        switch self {
        case .codex: return Codex.locate() == nil ? .notFound : .detected
        case .claude: return ClaudeCode.locate() == nil ? .notFound : .detected
        case .assistant(let cli): return cli.locate() == nil ? .notFound : .detected
        case .service(let service): return keys.has(service.url) ? .configured : .missingKey
        }
    }
}

extension Summaries {
    struct Candidate {
        let writer: SummaryWriter
        let status: SummaryWriter.Setup
        /// The last failure reported by this writer, independent of setup.
        let problem: String?
    }

    var candidates: [Candidate] {
        (SummaryWriter.local + services.map(SummaryWriter.service)).map { one in
            let down = one == writer ? first.down : one == backup ? second.down : nil
            return Candidate(writer: one, status: one.setup(keys), problem: down?.why)
        }
    }
}

enum Writing {
    /// Good as the name of a model. It is an argument of a program.
    static func isModel(_ text: String) -> Bool { (1...200).contains(text.utf8.count) && text.utf8.allSatisfy { (33...126).contains($0) } && !text.hasPrefix("-") }

    struct Answer: Sendable {
        let text: String
        var model = "", usage: [String: Int] = [:]
    }
    enum Failure: Error, Equatable {
        case missing, unsupported, hooks, customProvider, signedOut, timedOut, noAnswer, invalid, failed(String)
        /// It says that this is more than it can read at once.
        case tooLong
        /// For the user, without what follows from it.
        func why(_ writer: SummaryWriter) -> String {
            let own: Bool
            if case .service = writer { own = true } else { own = false }
            switch self {
            case .missing: return own ? "连不上 \(writer.name)" : "没有找到 \(writer.name)"
            case .signedOut: return own ? "\(writer.name) 不认这个密钥，请在窗口里重新填一次" : "\(writer.name) 未登录，请先在它里面登录"
            case .hooks: return "\(writer.name) 配置了可能读取摘要请求的钩子，请检查它的设置"
            case .customProvider: return "\(writer.name) 的模型设置可能改用其他服务，请检查它的配置"
            case .unsupported: return "\(writer.name) 命令行不支持这次调用，请检查版本"
            case .timedOut: return "\(writer.name) 上一次超时"
            case .noAnswer, .invalid: return "\(writer.name) 上一次写的摘要不完整"
            case .tooLong: return "这段记录太长，\(writer.name) 一次读不完"
            case .failed:
                switch kind {
                case .spent: return "\(writer.name) 的额度用完了"
                case .busy: return "\(writer.name) 暂时限制了请求的次数"
                case .broken: return "\(writer.name) 的服务端出错"
                case .away: return "连不上 \(writer.name)"
                default: return "\(writer.name) 上一次没有写成"
                }
            }
        }

        /// One of each that is told differently.
        static let samples: [Self] = [.missing, .signedOut, .hooks, .customProvider, .unsupported, .timedOut, .invalid, .tooLong,
                                      .failed("HTTP 402"), .failed("HTTP 429"), .failed("HTTP 500"), .failed("connection refused"), .failed("")]
        /// The same as `why`, for an AI.
        func reason(_ writer: SummaryWriter) -> String {
            let name = writer.name, own = if case .service = writer { true } else { false }
            switch self {
            case .missing: return own ? "\(name) could not be reached" : "\(name) was not found"
            case .signedOut: return own ? "\(name) rejects the key, and the user has to enter it again in the window of Mac History" : "\(name) is not signed in, and the user has to sign in there"
            case .hooks: return "\(name) has hooks that could read summary requests, and the user has to check its settings"
            case .customProvider: return "\(name) may send requests to another service, and the user has to check its model settings"
            case .unsupported: return "The command line program of \(name) does not support this request, and the user has to check its version"
            case .timedOut: return "\(name) timed out"
            case .noAnswer, .invalid: return "\(name) returned an incomplete summary"
            case .tooLong: return "The records of this window are too long for \(name)"
            case .failed:
                switch kind {
                case .spent: return "The quota of \(name) is used up"
                case .busy: return "\(name) is limiting requests"
                case .broken: return "\(name) reported a server error"
                case .away: return "\(name) could not be reached"
                default: return "\(name) did not write the last summary"
                }
            }
        }
        /// What is kept and shown is what the user reads. This finds what it says in English.
        static func reason(in text: String, _ writer: SummaryWriter) -> String? { samples.first { text.contains($0.why(writer)) }?.reason(writer) }

        enum Kind {
            /// About this window, and not about the one that writes.
            case own
            /// Nothing helps until something changes: the quota is used up,
            /// nobody is signed in, or there is no connection.
            case spent, signedOut, away
            /// Too much at the moment, or something is wrong on the other side. That passes, often in a minute.
            case busy, broken
            case other
        }
        /// By the number that it answered with, and else by its words. A word
        /// about a rate comes before one about a limit, which both can have.
        var kind: Kind {
            guard case .failed(let text) = self else {
                switch self {
                case .missing, .unsupported, .hooks, .customProvider: return .away
                case .signedOut: return .signedOut
                case .invalid, .noAnswer, .tooLong: return .own
                default: return .other
                }
            }
            func says(_ pattern: String) -> Bool { text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
            let answered = #"(HTTP|API Error:?|status( code)?:?) *"#
            if says(answered + "529") || says("overloaded") { return .busy }
            if says(answered + #"5\d\d"#) { return .broken }
            if says(answered + "402") || says(#"insufficient[_ ](quota|balance|credits|funds)|exceeded your (current )?quota|usage limit|credit balance|purchase more credits|out of credits|(\d+[- ]hour|daily|weekly|monthly|session) limit|余额|额度|欠费"#) { return .spent }
            if says(answered + "429") || says("rate[ _-]?limit|too many requests|per (minute|second)") { return .busy }
            if says("hit your|limit reached|quota|credits") { return .spent }
            if says("internal server error|bad gateway|service unavailable|gateway timeout") { return .broken }
            if says("stream disconnected before completion|error sending request|connection reset|connection refused|unable to connect|timed out") { return .away }
            return .other
        }
        var isOwn: Bool { kind == .own }
        var isOut: Bool { [.spent, .signedOut, .away].contains(kind) }
        var isBrief: Bool { [.busy, .broken].contains(kind) }
        /// When it can be used again, where it says so.
        func back(_ now: Date, _ zone: TimeZone = SummaryLevel.zone) -> Date? {
            if case .failed(let text) = self { return Writing.back(text, now, zone) } else { return nil }
        }
        /// The connection broke off. Asking once more in a moment often helps.
        var transient: Bool { self != .missing && kind == .away }
    }
    struct Request: Sendable {
        let instructions: String
        var input: String
        /// The same with less of the records, for one that cannot read that much.
        var shorter: @Sendable () -> String? = { nil }
        /// A folder that is not read whatever the input names.
        var closed: String?
        /// Discovery requests contain all their evidence in the JSON input.
        var inputOnly = false
    }

    /// `model`: another one than the usual.
    static func send(_ request: Request, to writer: SummaryWriter, model: String? = nil, keys: Keys = .own, allowed: @escaping @Sendable () -> Bool) async throws -> Answer {
        guard !request.inputOnly || writer.supportsWorkflows else { throw Failure.unsupported }
        switch writer {
        case .codex: return try await Codex.summarize(instructions: request.instructions, input: request.input, model: model, closed: request.closed, inputOnly: request.inputOnly, allowed: allowed)
        case .claude: return try await ClaudeCode.summarize(instructions: request.instructions, input: request.input, model: model, inputOnly: request.inputOnly, allowed: allowed)
        case .assistant(let cli): return try await cli.summarize(request, model: model, program: cli.locate(), allowed: allowed)
        case .service(let service): return try await service.summarize(request, keys: keys, allowed: allowed)
        }
    }

    // MARK: One program at a time

    /// In a check nobody is found, so that none of them can use the account of the user.
    nonisolated(unsafe) static var checking = false

    static func locate(_ command: String, first: [String] = []) -> String? {
        guard !checking else { return nil }
        let home = URL.homeDirectory.path
        return (first + [".local/bin", ".claude/local", ".npm-global/bin", ".bun/bin", ".volta/bin"].map { home + "/\($0)/" + command } + ["/opt/homebrew/bin/" + command, "/usr/local/bin/" + command])
            .first(where: FileManager.default.isExecutableFile)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var running = [Process]()
    /// Whoever began before the last stop starts nothing more.
    nonisolated(unsafe) private static var stops = 0
    static var count: Int { lock.withLock { stops } }

    static func stop() {
        lock.lock()
        defer { lock.unlock() }
        stops += 1
        for process in running where process.isRunning { process.terminate() }
    }

    static func run(_ program: String, _ arguments: [String], _ environment: [String: String]? = nil, input: Data, limit: Double, since seen: Int, allowed: () -> Bool, directory: URL = URL(fileURLWithPath: "/"),
                    until finished: (@Sendable (Data) -> Bool)? = nil) throws -> (Int32, Data, Data) {
        let process = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        if let environment { process.environment = environment }
        process.currentDirectoryURL = directory
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        try lock.withLock {
            guard stops == seen, allowed() else { throw CancellationError() }
            do { try process.run() } catch { throw Failure.missing }
            running.append(process)
        }
        defer { lock.withLock { running.removeAll { $0 === process } } }
        let expired = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + limit, execute: expired)
        let began = Date()
        let errors = DispatchQueue(label: "writer.stderr")
        nonisolated(unsafe) var trouble = Data()
        errors.async { trouble = stderr.fileHandleForReading.readDataToEndOfFile() }
        _ = signal(SIGPIPE, SIG_IGN)
        // An assistant can announce progress before reading a large request.
        // Drain both output pipes while feeding stdin, even after cancellation.
        let feeding = DispatchQueue(label: "writer.stdin")
        let once = finished == nil
        feeding.async {
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            if once { try? stdin.fileHandleForWriting.close() }
        }
        var output = Data()
        if let finished {
            while true {
                let chunk = stdout.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                output.append(chunk)
                if finished(output) { break }
            }
            try? stdin.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
        } else {
            output = stdout.fileHandleForReading.readDataToEndOfFile()
        }
        process.waitUntilExit()
        feeding.sync {}
        expired.cancel()
        errors.sync {}
        if finished == nil, process.terminationReason == .uncaughtSignal || process.terminationStatus == 143, Date().timeIntervalSince(began) >= limit - 1 { throw Failure.timedOut }
        return (process.terminationStatus, output, trouble)
    }

    /// As Codex says it, `try again at Dec 27th, 2026 8:58 AM` or only the
    /// time, as Claude Code does, `resets Dec 27, 9am (Europe/Rome)`, and as a
    /// service puts it into the head of its answer.
    static func back(_ text: String, _ now: Date, _ zone: TimeZone) -> Date? {
        func parts(_ pattern: String) -> [String?]? {
            guard let found = (try? NSRegularExpression(pattern: pattern))?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            return (0..<found.numberOfRanges).map { Range(found.range(at: $0), in: text).map { String(text[$0]) } }
        }
        var time: Date?
        if let found = parts(#"retry-after: (\d{1,8})\b"#) { time = found[1].flatMap(Double.init).map(now.addingTimeInterval) }
        else if let found = parts(#"(?:[Tt]ry again at|resets) (?:([A-Z][a-z]{2}) (\d{1,2})(?:st|nd|rd|th)?,?(?: (\d{4}),?)? (?:at )?)?(\d{1,2})(?::(\d\d))? ?([AaPp])[Mm](?: \(([\w/+-]+)\))?"#) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = found[7].flatMap(TimeZone.init(identifier:)) ?? zone
            var when = DateComponents()
            guard let hour = found[4].flatMap(Int.init), (1...12).contains(hour) else { return nil }
            (when.hour, when.minute) = (hour % 12 + (found[6]?.lowercased() == "p" ? 12 : 0), found[5].flatMap(Int.init) ?? 0)
            if let name = found[1] {
                guard let month = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"].firstIndex(of: name) else { return nil }
                (when.month, when.day, when.year) = (month + 1, found[2].flatMap(Int.init), found[3].flatMap(Int.init))
            }
            time = when.year != nil ? calendar.date(from: when) : calendar.nextDate(after: now, matching: when, matchingPolicy: .nextTime)
        }
        // Anything else is no time that a quota comes back at.
        return time.flatMap { $0 > now && $0 < now.addingTimeInterval(62 * 86_400) ? $0 : nil }
    }

    /// What is around the note is not part of it: thoughts, and a frame of code.
    static func note(_ text: String) -> String {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("<think>"), let end = text.range(of: "</think>") { text = String(text[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines) }
        let lines = text.components(separatedBy: "\n")
        guard lines.count > 2, ["```", "```markdown", "```md", "```json"].contains(lines[0].trimmingCharacters(in: .whitespaces)), lines.last?.trimmingCharacters(in: .whitespaces) == "```" else { return text }
        return lines.dropFirst().dropLast().joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Claude Code without anybody present, with the sign-in of the user and none
/// of their hooks, skills, servers or instructions. It gets the records as
/// text and can read files, and has no other tool.
enum ClaudeCode {
    static func locate() -> String? { Writing.locate("claude") }
    static let model = "sonnet"
    /// The names that always mean the latest of their kind. It has no list of its own.
    static let models = ["sonnet", "opus", "haiku", "fable"]

    static func arguments(instructions: String, model: String = model, inputOnly: Bool = false) -> [String] {
        ["--print", "--output-format", "json", "--safe-mode", "--strict-mcp-config", "--no-session-persistence", "--tools"] + (inputOnly ? [""] : ["Read", "--allowedTools", "Read"]) + [
         "--permission-mode", "dontAsk", "--model", model, "--effort", "medium", "--system-prompt", instructions]
    }

    /// Who gets what it reads. Its own setup can name another one than Anthropic.
    static func company(_ own: [String: String] = ProcessInfo.processInfo.environment, settings: URL = URL.homeDirectory.appendingPathComponent(".claude/settings.json")) -> String {
        let set = (try? Data(contentsOf: settings)).flatMap(Records.row)?["env"] as? [String: Any] ?? [:]
        func on(_ name: String) -> Bool { [own[name], set[name].map { "\($0)" }].contains { $0 != nil && !["", "0", "false"].contains($0!.lowercased()) } }
        return on("CLAUDE_CODE_USE_BEDROCK") ? "Amazon Bedrock" : on("CLAUDE_CODE_USE_VERTEX") ? "Google Vertex AI" : on("CLAUDE_CODE_USE_FOUNDRY") ? "Microsoft Foundry"
            : (set["ANTHROPIC_BASE_URL"] as? String).flatMap { URL(string: $0)?.host }.flatMap { $0 == "api.anthropic.com" ? nil : $0 } ?? "Anthropic"
    }

    /// The proxy of this Mac, which it does not look up itself. A key in the
    /// surroundings would be used instead of the sign-in.
    static func environment(_ own: [String: String] = ProcessInfo.processInfo.environment, proxies: [String: Any]? = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any]) -> [String: String] {
        var out = own.filter { one in !(one.key.hasPrefix("ANTHROPIC_") && !["VERTEX", "BEDROCK", "FOUNDRY"].contains { one.key.hasPrefix("ANTHROPIC_" + $0) }) && !["CLAUDE_CONFIG_DIR", "CLAUDECODE"].contains(one.key) }
        if out["HTTPS_PROXY"] == nil, out["https_proxy"] == nil, proxies?["HTTPSEnable"] as? Int == 1, let host = proxies?["HTTPSProxy"] as? String, let port = proxies?["HTTPSPort"] as? Int {
            out["HTTPS_PROXY"] = "http://\(host.contains(":") ? "[\(host)]" : host):\(port)"
        }
        return out
    }

    static func summarize(instructions: String, input: String, model: String? = nil, inputOnly: Bool = false, program: String? = locate(), allowed: @escaping @Sendable () -> Bool = { true }) async throws -> Writing.Answer {
        let began = Writing.count
        try Task.checkCancellation()
        return try await Task.detached(priority: .utility) {
            guard let program else { throw Writing.Failure.missing }
            let (status, output, trouble) = try Writing.run(program, arguments(instructions: instructions, model: model ?? Self.model, inputOnly: inputOnly), environment(), input: Data(input.utf8), limit: Codex.timeout, since: began, allowed: allowed)
            let result = (try? JSONSerialization.jsonObject(with: output)) as? [String: Any], text = result?["result"] as? String
            if status == 0, result?["is_error"] as? Bool == false, let text, !text.isEmpty {
                let usage = result?["usage"] as? [String: Any] ?? [:]
                return Writing.Answer(text: text, model: (result?["modelUsage"] as? [String: Any])?.keys.sorted().joined(separator: ", ") ?? model ?? Self.model, usage: usage.compactMapValues { $0 as? Int })
            }
            let message = text ?? String(decoding: trouble.suffix(600), as: UTF8.self)
            if ["/login", "not logged in", "401", "authentication", "oauth token"].contains(where: { message.localizedCaseInsensitiveContains($0) }) { throw Writing.Failure.signedOut }
            if message.localizedCaseInsensitiveContains("too long") { throw Writing.Failure.tooLong }
            throw status == 0 && text == nil ? Writing.Failure.noAnswer : .failed(String(message.prefix(300)))
        }.value
    }
}
