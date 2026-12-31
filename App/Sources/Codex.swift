import Foundation

/// Runs one summary through the Codex CLI and the user's own sign-in: nothing
/// saved, no user rules or extensions, no web search, and files readable but
/// not writable. For a folder that macOS protects, macOS asks the user.
enum Codex {
    typealias Failure = Writing.Failure

    static let model = "gpt-6.1-terra"
    static let timeout = 600.0

    static let bundled = "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex"

    static func locate() -> String? { Writing.locate("codex", first: [bundled]) }

    /// A TOML basic string. JSON escapes are the same apart from the slash.
    static func quoted(_ text: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return (try? encoder.encode(text)).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
    }

    static func arguments(instructions: String, model: String?, credentials: String?, closed: String? = nil, inputOnly: Bool = false) -> [String] {
        var out = ["exec", "--json", "--skip-git-repo-check", "--ephemeral", "--ignore-user-config", "--ignore-rules"]
        if let model { out += ["--model", model] }
        var settings = [
            "model_reasoning_effort=\"medium\"", "developer_instructions=" + quoted(instructions), "approval_policy=\"never\"",
            "features.memories=false", "features.apps=false", "features.plugins=false", "features.multi_agent=false",
            "features.tool_search=false", "features.tool_suggest=false", "web_search=\"disabled\"", "mcp_servers={}",
            "plugins={}", "apps._default.enabled=false", "analytics.enabled=false", "otel.exporter=\"none\"",
            "otel.trace_exporter=\"none\"", "otel.metrics_exporter=\"none\"", "project_doc_max_bytes=0",
            "skills.bundled.enabled=false", "skills.config=[]", "default_permissions=\"history\"",
            "permissions.history={extends=\":read-only\"" + (closed.map { ",filesystem={" + quoted($0) + "=\"deny\"}" } ?? "") + "}"
        ]
        if inputOnly { settings.append("features.shell_tool=false") }
        if let credentials { settings.append("cli_auth_credentials_store=" + quoted(credentials)) }
        return out + settings.flatMap { ["--config", $0] } + ["-"]
    }

    /// The last agent message is the answer. Other lines are progress.
    static func parse(_ data: Data) -> (text: String?, error: String?, usage: [String: Int]) {
        var text: String?, error: String?, usage = [String: Int]()
        for line in data.split(separator: 10) {
            guard let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            for part in [row["item"], row["details"]] {
                if let item = part as? [String: Any], item["type"] as? String == "agent_message",
                   let value = item["text"] as? String { text = value }
            }
            if let counts = row["usage"] as? [String: Any] { usage = counts.compactMapValues { $0 as? Int } }
            switch row["type"] as? String {
            case "error": error = row["message"] as? String ?? error
            case "turn.failed": error = (row["error"] as? [String: Any])?["message"] as? String ?? error ?? "turn failed"
            default: break
            }
        }
        return (text, error, usage)
    }

    /// One question to it about itself. No model answers that.
    private static func ask(_ program: String, _ method: String, _ sent: String, since began: Int, allowed: () -> Bool) -> [String: Any]? {
        let ask = """
        {"id":1,"method":"initialize","params":{"clientInfo":{"name":"mac-history","version":"1"},"capabilities":{"experimentalApi":true}}}
        {"method":"initialized"}
        {"id":2,"method":"\(method)","params":\(sent)}

        """
        @Sendable func reply(_ data: Data) -> [String: Any]? {
            for line in data.split(separator: 10) {
                if let row = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any], row["id"] as? Int == 2 { return row }
            }
            return nil
        }
        guard let (_, output, _) = try? Writing.run(program, ["app-server"], environment(for: program), input: Data(ask.utf8), limit: 30, since: began, allowed: allowed, until: { reply($0) != nil }) else { return nil }
        return reply(output)?["result"] as? [String: Any]
    }

    /// The models that the user can choose from.
    static func models(program: String? = locate()) async -> [String] {
        await Task.detached(priority: .userInitiated) {
            guard let program, let found = ask(program, "model/list", #"{"limit":100}"#, since: Writing.count, allowed: { true })?["data"] as? [[String: Any]] else { return [] }
            return found.filter { $0["hidden"] as? Bool != true }.compactMap { $0["model"] as? String }
        }.value
    }

    /// The sign-in of the user, and not a key or an address that lies around.
    /// The one from npm is a script that needs its interpreter.
    static func environment(_ own: [String: String] = ProcessInfo.processInfo.environment, for program: String? = nil) -> [String: String] {
        var out = own.filter { !$0.key.hasPrefix("OPENAI_") && $0.key != "CODEX_API_KEY" }
        if let program { out["PATH"] = Tool.search(for: program, own["PATH"]) }
        return out
    }

    /// `allowed` is asked again before every attempt.
    static func summarize(instructions: String, input: String, model own: String? = nil, closed: String? = nil, inputOnly: Bool = false, program: String? = locate(), allowed: @escaping @Sendable () -> Bool = { true }) async throws -> Writing.Answer {
        // Counted before looking whether it was called off, since a stop cancels
        // first and counts then. Either shows here or before anything is started.
        let began = Writing.count
        try Task.checkCancellation()
        return try await Task.detached(priority: .utility) {
            guard let program else { throw Failure.missing }
            // Where the sign-in is kept.
            let credentials = (ask(program, "config/read", #"{"includeLayers":false}"#, since: began, allowed: allowed)?["config"] as? [String: Any])?["cli_auth_credentials_store"] as? String
            var model = own ?? Self.model as String?
            var last = Failure.noAnswer
            for attempt in 1...3 {
                let options = arguments(instructions: instructions, model: model, credentials: credentials, closed: closed, inputOnly: inputOnly)
                let (status, output, trouble) = try Writing.run(program, options, environment(for: program), input: Data(input.utf8), limit: timeout, since: began, allowed: allowed)
                let result = parse(output)
                if status == 0, let text = result.text {
                    return Writing.Answer(text: text, model: model ?? "default", usage: result.usage)
                }
                let message = result.error ?? String(decoding: trouble.suffix(600), as: UTF8.self)
                if message.localizedCaseInsensitiveContains("not logged in") || message.contains("401 Unauthorized") { throw Failure.signedOut }
                last = status == 0 ? .noAnswer : .failed(String(message.prefix(300)))
                if inputOnly { break }
                // One that the user has named is not given up for another. Nor is any for a limit, which counts for all of them.
                if own == nil, model != nil, last.kind == .other, message.localizedCaseInsensitiveContains("model") {
                    model = nil // The named model is gone. Let Codex choose.
                } else if !last.transient { break }
                if attempt < 3 { try await Task.sleep(nanoseconds: 2_000_000_000) }
            }
            throw last
        }.value
    }
}
