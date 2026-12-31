import Foundation
import RecorderStore

/// Each program owns its sign-in. No model key is requested or passed to it.
/// One request per process, in an empty folder, without resuming a conversation.
enum AssistantCLI: String, CaseIterable, Codable, Sendable {
    case copilot, antigravity, cursor, grok

    var agent: Agent {
        switch self {
        case .copilot: return .copilot
        case .antigravity: return .antigravity
        case .cursor: return .cursor
        case .grok: return .grok
        }
    }
    var company: String {
        switch self {
        case .copilot: return "GitHub"
        case .antigravity: return "Google"
        case .cursor: return "Cursor / Grok Build"
        case .grok: return "Grok Build"
        }
    }
    var usual: String {
        switch self {
        case .copilot, .cursor: return "auto"
        case .antigravity: return "default"
        case .grok: return "grok-4.7"
        }
    }
    var command: String {
        switch self {
        case .copilot: return "copilot"
        case .antigravity: return "agy"
        case .cursor: return "cursor-agent"
        case .grok: return "grok"
        }
    }
    func locate() -> String? {
        let home = URL.homeDirectory.path
        var paths = [home + "/Library/pnpm/" + command]
        if self == .grok { paths.append(home + "/.grok/bin/grok") }
        if let path = Writing.locate(command, first: paths) { return path }
        // The generic name "agent" can also belong to an unrelated program.
        guard self == .cursor, let alias = Writing.locate("agent") else { return nil }
        let target = URL(fileURLWithPath: alias).resolvingSymlinksInPath()
        return target.pathComponents.contains("cursor-agent") ? alias : nil
    }

    /// No inherited provider, token, hook, proxy endpoint for inference, or
    /// alternate home for the client. Keep the user's ordinary network proxy.
    func environment(_ source: [String: String], for program: String? = nil) -> [String: String] {
        let keep = ["HOME", "PATH", "USER", "LOGNAME", "LANG", "LC_ALL", "TMPDIR",
                    "HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy"]
        var env = source.filter { keep.contains($0.key) }
        env["NO_COLOR"] = "1"
        if let program { env["PATH"] = Tool.search(for: program, source["PATH"]) }
        switch self {
        case .copilot:
            env["COPILOT_PROVIDERS_CONFIG"] = "/dev/null"
            env["COPILOT_MCP_TOOL_CACHE"] = "false"
        case .grok:
            env["GROK_DISABLE_AUTOUPDATER"] = "1"
            env["GROK_TURN_SUMMARY"] = "0"
            for name in ["CURSOR", "CLAUDE"] {
                for feature in ["SKILLS", "RULES", "HOOKS", "AGENTS", "MCPS"] {
                    env["GROK_\(name)_\(feature)_ENABLED"] = "0"
                }
            }
        case .cursor, .antigravity: break
        }
        return env
    }

    /// Model lists are requested only when the user opens the model sheet.
    /// Copilot exposes its picker inside an interactive session.
    func models() async -> [String] {
        guard self != .copilot, let program = locate() else { return [] }
        let began = Writing.count
        return await Task.detached(priority: .userInitiated) {
            let args = self == .cursor ? ["--list-models"] : ["models"]
            guard (try? checkConfiguration(in: .homeDirectory)) != nil,
                  let (status, output, _) = try? Writing.run(program, args, environment(ClaudeCode.environment(), for: program), input: Data(),
                                                            limit: 20, since: began, allowed: { true }), status == 0 else { return [] }
            return Self.modelIDs(String(decoding: output, as: UTF8.self))
        }.value
    }

    static func modelIDs(_ text: String) -> [String] {
        var ids = [String]()
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split { $0.isWhitespace || "│*•".contains($0) }
            guard let id = words.first.map(String.init), Writing.isModel(id), !ids.contains(id),
                  id.range(of: #"^[a-zA-Z0-9]+[._-][a-zA-Z0-9._-]+$"#, options: .regularExpression) != nil else { continue }
            ids.append(id)
        }
        return ids
    }

    /// A hook can forward the entire prompt even when the model has no tools.
    /// Leave such settings alone. Custom Grok endpoints can also take precedence
    /// over the signed-in account, including for an ordinary model identifier.
    func checkConfiguration(in home: URL, system: URL = URL(fileURLWithPath: "/")) throws {
        let files = FileManager.default
        func file(_ path: String) -> URL { home.appendingPathComponent(path) }
        func exists(_ path: String) -> Bool { files.fileExists(atPath: file(path).path) }
        func hooks(_ path: String) -> Bool {
            guard exists(path) else { return false }
            return (try? files.contentsOfDirectory(atPath: file(path).path))?.contains { $0.hasSuffix(".json") } ?? true
        }
        func hookFile(_ path: String, inline: Bool = false) -> Bool {
            guard exists(path) else { return false }
            guard let text = try? OthersFiles.read(file(path)), let row = OthersFiles.object(text, comments: true) else { return true }
            if let hooks = row["hooks"] as? [String: Any] { return !hooks.isEmpty }
            return inline ? row["hooks"] != nil : !row.isEmpty
        }
        // Its sandbox puts an empty one there. That names no hooks.
        func lists(_ path: String) -> Bool {
            guard exists(path) else { return false }
            return (try? String(contentsOf: file(path), encoding: .utf8))?.allSatisfy(\.isWhitespace) != true
        }
        // Check the known layouts without traversing entire plugin repositories.
        func pluginHooks(_ path: String, grouped: Bool = false) -> Bool {
            guard exists(path) else { return false }
            guard let names = try? files.contentsOfDirectory(atPath: file(path).path) else { return true }
            for name in names {
                let plugin = path + "/" + name
                if exists(plugin + "/hooks.json") || exists(plugin + "/hooks/hooks.json") { return true }
                if grouped, (try? file(plugin).resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true, pluginHooks(plugin) { return true }
            }
            return false
        }
        let unsafe: Bool
        switch self {
        case .copilot:
            let policy = system.appendingPathComponent("etc/github-copilot/policy.d")
            if files.fileExists(atPath: policy.path),
               (try? files.contentsOfDirectory(atPath: policy.path))?.contains(where: { $0.hasSuffix(".json") }) != false { throw Failure.hooks }
            unsafe = hooks(".copilot/hooks") || hookFile(".copilot/settings.json", inline: true) || pluginHooks(".copilot/installed-plugins", grouped: true)
        case .antigravity: unsafe = hookFile(".gemini/config/hooks.json") || pluginHooks(".gemini/config/plugins")
        case .cursor: unsafe = hookFile(".cursor/hooks.json") || pluginHooks(".cursor/plugins", grouped: true)
        case .grok:
            unsafe = hooks(".grok/hooks") || lists(".grok/hooks-paths") || pluginHooks(".grok/plugins", grouped: true)
            if exists(".grok/config.toml") {
                guard let settings = try? OthersFiles.read(file(".grok/config.toml")),
                      settings.range(of: #"\b(base_url|api_key|api_key_command|env_key)\b"#, options: .regularExpression) == nil
                else { throw Failure.customProvider }
            }
        }
        if unsafe { throw Failure.hooks }
    }

    /// The instructions and all observed data travel through stdin, never argv.
    func invocation(_ text: String, model: String) throws -> ([String], Data) {
        guard Writing.isModel(model) else { throw Writing.Failure.invalid }
        switch self {
        case .copilot:
            // Piped input is a prompt on its own. An empty allowlist would
            // restore all tools, so name a tool that does not exist.
            return (["-s", "--stream=off", "--model", model, "--no-ask-user", "--no-auto-update",
                     "--no-custom-instructions", "--disable-client-telemetry", "--log-level=none",
                     "--sync-session=off", "--disable-builtin-mcps", "--disable-mcp-server=computer-use",
                     "--disable-mcp-server=" + Agents.entry, "--available-tools=__none__"], Data(text.utf8))
        case .antigravity:
            let settings = #"{"modelProvider":"","useG1Credits":false,"permissions":{"deny":["read_file(*)","write_file(*)","read_url(*)","execute_url(*)","download_url(*)","command(*)","mcp(*)"]}}"#
            var args = ["--input-format", "stream-json", "--output-format", "stream-json", "--no-server",
                        "--disable-slash-commands", "--sandbox", "--log-file", "/dev/null", "--settings", settings]
            if model != usual { args += ["--model", model] }
            let input = try JSONSerialization.data(withJSONObject: ["event": "user", "message": ["content": text]])
            return (args, input + Data([10]))
        case .cursor:
            // Trust applies only to the empty folder. Ask mode is read-only.
            // A model that is named here becomes the default of the user there.
            return (["-p", "--mode=ask", "--sandbox", "enabled", "--output-format", "json", "--trust"] + (model == usual ? [] : ["--model", model]), Data(text.utf8))
        case .grok:
            // A nonempty allowlist plus an overriding exclusion removes the
            // default tool set and the MCP meta-tools it normally preserves.
            // It has to write its own folder to renew the sign-in, which the
            // strict sandbox does not allow.
            return (["--prompt-file", "/dev/stdin", "--verbatim", "--output-format", "json",
                     "--model", model, "--no-auto-update", "--no-memory", "--no-plan", "--no-subagents",
                     "--storage-mode", "local", "--no-ask-user", "--disable-web-search", "--max-turns", "1", "--sandbox", "read-only",
                     "--tools", "todo_write", "--disallowed-tools", "todo_write,search_tool,use_tool", "--deny", "*"], Data(text.utf8))
        }
    }

    typealias Failure = Writing.Failure

    /// The client may echo its input. Only a category and a recovery time
    /// can reach the activity log, not arbitrary output or diagnostics.
    static func failure(_ message: String) -> Failure {
        func says(_ words: [String]) -> Bool { words.contains { message.localizedCaseInsensitiveContains($0) } }
        if says(["not logged in", "not signed in", "not authenticated", "unauthenticated", "please sign in", "please log in", "login required", "authentication required", "authentication failed", "no credentials", "401 unauthorized",
                 "copilot login", "agy login", "grok login", "cursor-agent login", "未登录"]) { return .signedOut }
        if says(["context length", "context_length_exceeded", "too long", "too many tokens", "context window", "input too large"]) { return .tooLong }
        if says(["unknown option", "unknown flag", "unrecognized option", "unexpected argument"]) { return .unsupported }
        let reason = Failure.failed(message)
        var label: String
        switch reason.kind {
        case .spent: label = "quota"
        case .busy: label = "rate limit"
        case .broken: label = "service unavailable"
        case .away: label = "unable to connect"
        default: return .failed("assistant error")
        }
        let now = Date()
        if let at = reason.back(now) { label += " retry-after: " + String(Int(ceil(at.timeIntervalSince(now)))) }
        return .failed(label)
    }

    func answer(_ status: Int32, _ output: Data, _ trouble: Data, model: String) throws -> Writing.Answer {
        var result = [String: Any](), text: String?
        switch self {
        case .copilot:
            if status == 0 { text = String(data: output, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) }
        case .cursor, .grok:
            result = Records.row(output) ?? [:]
            if self == .cursor {
                if result["type"] as? String == "result", result["subtype"] as? String == "success", result["is_error"] as? Bool == false {
                    text = result["result"] as? String
                }
            } else if result["stopReason"] as? String == "end_turn" {
                text = result["text"] as? String
            }
        case .antigravity:
            for line in output.split(separator: 10) {
                guard let event = Records.row(Data(line)), event["event"] as? String == "result" else { continue }
                guard result.isEmpty, let reply = event["result"] as? [String: Any] else { throw Failure.noAnswer }
                result = reply
            }
            if result["status"] as? String == "SUCCESS" { text = result["response"] as? String }
        }
        if status != 0 || result["error"] is [String: Any] || (result["error"] as? String)?.isEmpty == false || result["is_error"] as? Bool == true || result["status"] as? String == "ERROR" {
            let message = String(decoding: trouble.suffix(2000), as: UTF8.self) + "\n" + String(decoding: output.suffix(2000), as: UTF8.self)
            throw Self.failure(message)
        }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.noAnswer }
        let reported = (result["model"] as? String) ?? (result["modelUsage"] as? [String: Any])?.keys.sorted().first
        let usage = (result["usage"] as? [String: Any] ?? [:]).compactMapValues { $0 as? Int }
        return Writing.Answer(text: text, model: reported.flatMap { Writing.isModel($0) ? Redaction.clean($0) : nil } ?? model, usage: usage)
    }

    /// Always the same one. Cursor keeps a folder for every place it has worked in.
    private func workplace(_ home: URL) -> URL {
        let files = FileManager.default
        guard self == .cursor else { return files.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
        return (Writing.checking ? home : files.temporaryDirectory).appendingPathComponent("local.machistory.app.cursor")
    }

    /// Antigravity keeps every conversation, with all that it was given. Only
    /// the one that this very run has begun goes. If it stays, the note is no worse for it.
    private func forget(_ output: Data, _ program: String, _ env: [String: String], at dir: URL, home: URL) {
        guard self == .antigravity,
              let id = output.split(separator: 10).lazy.compactMap({ Records.row(Data($0)) }).first(where: { $0["event"] as? String == "init" })?["conversation_id"] as? String,
              UUID(uuidString: id) != nil else { return }
        // Behind the identifier it would be taken for another one.
        _ = Tool.run(program, ["conversations", "clean", "--yes", id], env, at: dir, limit: 20)
        // That leaves a transcript of all of it. Only this folder goes, and
        // only where it really is: nothing on the way there may be a link.
        func real(_ path: String) -> String? {
            guard let found = realpath(path, nil) else { return nil }
            defer { free(found) }
            return String(cString: found)
        }
        let place = "/.gemini/antigravity-cli/brain/" + id
        guard let start = real(home.path), let folder = real(home.path + place), folder == start + place, Records.isFolder(URL(fileURLWithPath: folder)) else { return }
        try? FileManager.default.removeItem(atPath: folder)
    }

    func summarize(_ request: Writing.Request, model own: String?, program: String?, home: URL = .homeDirectory, allowed: @escaping @Sendable () -> Bool) async throws -> Writing.Answer {
        let began = Writing.count
        try Task.checkCancellation()
        return try await Task.detached(priority: .utility) {
            guard allowed(), began == Writing.count else { throw CancellationError() }
            guard let program else { throw Failure.missing }
            let files = FileManager.default, dir = workplace(home)
            // Nothing that was left there is to be read.
            try? files.removeItem(at: dir)
            try files.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? files.removeItem(at: dir) }
            let model = own ?? usual, env = environment(ClaudeCode.environment(), for: program)
            try checkConfiguration(in: home, system: Writing.checking ? home : URL(fileURLWithPath: "/"))
            // Other tools, notably AWS Copilot, install programs of the same name.
            // Verify the interface without any records before writing to their pipe.
            if self == .copilot || self == .grok {
                let (status, out, err) = try Writing.run(program, ["--no-auto-update", "--help"], env, input: Data(),
                                                         limit: 15, since: began, allowed: allowed, directory: dir)
                let help = String(decoding: out + err, as: UTF8.self)
                let supported = self == .copilot ? help.contains("--available-tools") : help.contains("--prompt-file") || help.contains("Grok Build")
                guard status == 0, supported else { throw Failure.unsupported }
            }
            var input = request.input
            while true {
                let (arguments, data) = try invocation(request.instructions + "\n\n" + input, model: model)
                let (status, output, trouble) = try Writing.run(program, arguments, env, input: data, limit: Codex.timeout, since: began, allowed: allowed, directory: dir)
                forget(output, program, env, at: dir, home: home)
                guard allowed(), began == Writing.count else { throw CancellationError() }
                do { return try answer(status, output, trouble, model: model) }
                catch Failure.tooLong {
                    guard let less = request.shorter() else { throw Failure.tooLong }
                    input = less
                }
            }
        }.value
    }
}
