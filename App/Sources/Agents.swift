import AppKit

/// The assistants that may look things up. Each gets an entry for the MCP
/// server or, where the user keeps no list of servers in a file, the skill.
/// Claude Code and Codex get both. Some assistants also get one sentence
/// in the instructions they read in every conversation. Only what this app put
/// there is ever taken away, and whether one is connected is read from those
/// places, so one that was removed is not added again by an update.
enum Agent: String, CaseIterable, Sendable {
    case claude = "claude-code", codex, desktop = "claude-desktop", cursor, antigravity, copilot = "github-copilot", opencode,
         grok = "grok-build", dsh, kimi = "kimi-code", pi, qwen = "qwen-code", zcode, minimax = "minimax-code"

    /// Where each one keeps what is its own, below the home folder. The sources are in docs/agents.md.
    fileprivate struct Place {
        let name: String
        /// Application paths and configuration traces. These can survive an uninstall.
        let traces: [String]
        /// What it is known by where an application of it was put somewhere else.
        var bundle: String?
        /// Its list of MCP servers. The first that is there counts, or else the first.
        var settings = [String]()
        /// The object in it that holds the servers.
        var path = ["mcpServers"]
        /// Its settings may hold comments.
        var comments = false
        /// They are TOML, with a table for each server in `mcp_servers`.
        var toml = false
        var skills: String?
        /// The instructions it reads in every conversation: the first that is there, or else `usual`.
        var instructions = [String]()
        var usual = 0
        /// The program that keeps its own settings.
        var command: String?
        /// It reads its settings only when it starts.
        var restarts = false
    }
    fileprivate var place: Place {
        switch self {
        case .claude: return Place(name: "Claude Code", traces: [".claude.json"], settings: [".claude.json"], skills: ".claude/skills", instructions: [".claude/CLAUDE.md"], command: "claude")
        case .codex: return Place(name: "Codex", traces: [".codex"], settings: [".codex/config.toml"], toml: true, skills: ".agents/skills", command: "codex")
        case .grok: return Place(name: "Grok Build", traces: [".grok"], settings: [".grok/config.toml"], toml: true, instructions: [".grok/AGENTS.md"])
        case .desktop: return Place(name: "Claude 桌面 App", traces: ["Applications/Claude.app"], bundle: "com.anthropic.claudefordesktop", settings: ["Library/Application Support/Claude/claude_desktop_config.json"], restarts: true)
        case .cursor: return Place(name: "Cursor", traces: ["Applications/Cursor.app"], bundle: "com.todesktop.230313mzl4w4u92", settings: [".cursor/mcp.json"], restarts: true)
        case .antigravity: return Place(name: "Antigravity", traces: ["Applications/Antigravity.app"], bundle: "com.google.antigravity", settings: [".gemini/config/mcp_config.json"], restarts: true)
        case .copilot: return Place(name: "GitHub Copilot", traces: [".copilot", "Applications/Visual Studio Code.app"], bundle: "com.microsoft.VSCode", settings: [".copilot/mcp-config.json"],
                                    instructions: [".copilot/copilot-instructions.md"])
        case .opencode: return Place(name: "OpenCode", traces: [".config/opencode", ".opencode", "Applications/OpenCode.app"], settings: [".config/opencode/opencode.jsonc", ".config/opencode/opencode.json"],
                                     path: ["mcp"], comments: true, instructions: [".config/opencode/AGENTS.md"])
        case .dsh: return Place(name: "DSH（DeepSeek）", traces: [".dsh"], skills: ".dsh/skills", instructions: [".dsh/AGENTS.md"])
        case .kimi: return Place(name: "Kimi Code", traces: [".kimi-code"], settings: [".kimi-code/mcp.json"], instructions: [".kimi-code/AGENTS.md"])
        case .pi: return Place(name: "Pi", traces: [".pi/agent"], settings: [".pi/agent/mcp.json"],
                               instructions: [".pi/agent/AGENTS.override.md", ".pi/agent/AGENTS.md", ".pi/agent/CLAUDE.md"], usual: 1)
        case .qwen: return Place(name: "Qwen Code", traces: [".qwen"], settings: [".qwen/settings.json"], comments: true, instructions: [".qwen/QWEN.md"])
        case .zcode: return Place(name: "ZCode", traces: [".zcode", "Applications/ZCode.app"], settings: [".zcode/cli/config.json"], path: ["mcp", "servers"], instructions: [".zcode/AGENTS.md"])
        case .minimax: return Place(name: "MiniMax Code", traces: [".minimax", "Applications/MiniMax Code.app"], settings: [".minimax/mcp.json"], instructions: [".minimax/AGENTS.md"])
        }
    }
    var name: String { place.name }
    var receiptName: String {
        switch self {
        case .desktop: return "Claude Desktop"
        case .dsh: return "DSH (DeepSeek)"
        default: return name
        }
    }
    /// Takes up what was added only after it was opened again.
    var restarts: Bool { place.restarts }
    fileprivate var command: String? { place.command }
    fileprivate var scope: [String] { self == .claude ? ["--scope", "user"] : [] }
}

struct Agents: Sendable {
    typealias Runner = @Sendable (_ program: String, _ arguments: [String]) -> Bool
    static let entry = "mac-history"
    /// The reminder in the global instructions of the assistants that have them.
    static let sentences = ["To find what the user previously did, saw or wrote on this Mac, use the mac-history skill or the mac_history_* tools."]

    let home: URL
    /// The server that is registered.
    let executable: String
    let skill: String
    /// What the version before put there. Any other text is somebody's own.
    var earlier: [String] = []
    /// Where applications for everybody are.
    var shared = URL(fileURLWithPath: "/")
    /// Whether an application with this identifier is anywhere on this Mac.
    var located: @Sendable (_ bundle: String) -> Bool = { _ in false }
    let program: @Sendable (Agent) -> String?
    let run: Runner
    /// The window follows its language, and the installer speaks to the user.
    /// What an AI reads, over MCP and from `--agents`, is English.
    var englishReceipts = false
    var forAgent: Self {
        var copy = self
        copy.englishReceipts = true
        return copy
    }

    /// What cannot be read from the places themselves.
    struct Kept: Codable {
        /// Somebody has decided who may look things up, even if nobody may.
        var chosen = false
        /// Who has said no to the sentence.
        var declined = Set<String>()
        /// Files that only exist because of the sentence, and settings that
        /// had no list of servers before.
        var made = Set<String>()
        /// What this app has registered, as it was right afterwards, by assistant.
        var added = [String: String]()
        /// The files into which it has put the sentence.
        var lined = Set<String>()
    }
    private var memory: URL { home.appendingPathComponent("Library/Application Support/Mac History/agents.json") }
    var kept: Kept { (try? PrivateFile.read(memory)).flatMap { try? JSONDecoder().decode(Kept.self, from: $0) } ?? Kept() }
    func keep(_ edit: (inout Kept) -> Void) {
        var next = kept
        edit(&next)
        try? FileManager.default.createDirectory(at: memory.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? PrivateFile.replace(memory, with: JSONEncoder().encode(next))
    }
    func forget() { try? FileManager.default.removeItem(at: memory) }

    /// For the installed app. A development copy would register a path that goes away.
    static var installed: Agents? {
        Resident.installed ? of(Bundle.main.bundleURL) : nil
    }

    static func of(_ app: URL) -> Agents? {
        let executable = InstallPlace.program(app).path
        func text(_ app: URL) -> String? { try? String(contentsOf: app.appendingPathComponent("Contents/Resources/Everywhere.md"), encoding: .utf8) }
        guard let skill = text(app) else { return nil }
        let replaced = ((try? FileManager.default.contentsOfDirectory(at: InstallPlace.real.updates, includingPropertiesForKeys: nil)) ?? []).compactMap { text($0.appendingPathComponent("Previous.app")) }
        let home = URL.homeDirectory, search = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        // An app has no search path of the user. These are where the usual installers put them.
        let places = [".local/bin", ".claude/local", ".npm-global/bin", ".bun/bin", ".volta/bin", "Library/pnpm"].map { home.path + "/" + $0 } + ["/opt/homebrew/bin", "/usr/local/bin"] + search
        return Agents(home: home, executable: executable, skill: skill, earlier: replaced, located: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0).map(isApplication) == true }, program: { agent in
            guard let command = agent.command else { return nil }
            return ((agent == .codex ? [Codex.bundled] : []) + places.map { $0 + "/" + command }).first(where: FileManager.default.isExecutableFile)
        }, run: execute)
    }

    // MARK: The places

    private func folder(_ agent: Agent) -> URL? { agent.place.skills.map { home.appendingPathComponent($0 + "/" + Self.entry) } }
    private func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }
    private func isLink(_ file: URL) -> Bool { (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) != nil }
    /// One that has more than one place for it is asked where the entry is, before where it would go.
    private func settings(_ agent: Agent) -> URL? {
        let all = agent.place.settings.map(home.appendingPathComponent)
        return all.first { all.count > 1 && (try? OthersFiles.read($0))?.contains("\"\(Self.entry)\"") == true } ?? all.first(where: exists) ?? all.first
    }
    private func instructions(_ agent: Agent) -> URL? {
        let place = agent.place, all = place.instructions.map(home.appendingPathComponent)
        // Without a file of its own, OpenCode reads the one of Claude Code. A new one would hide that from it.
        if agent == .opencode, !exists(all[0]), exists(home.appendingPathComponent(Self.borrowed)) { return nil }
        guard !all.isEmpty else { return nil }
        return all.first(where: exists) ?? all[place.usual]
    }
    private static let borrowed = ".claude/CLAUDE.md"
    private func short(_ file: URL) -> String { file.path.hasPrefix(home.path + "/") ? "~" + file.path.dropFirst(home.path.count) : file.path }

    /// `unclear`: something is there that cannot be read here.
    private enum Found { case nothing, ours, other, unclear }

    private func skill(of agent: Agent) -> Found {
        guard let folder = folder(agent) else { return .nothing }
        let file = folder.appendingPathComponent("SKILL.md")
        if [folder, file].contains(where: isLink) { return .other }
        guard let text = try? String(contentsOf: file, encoding: .utf8) else {
            return FileManager.default.fileExists(atPath: file.path) ? .other : .nothing
        }
        return text == skill || earlier.contains(text) ? .ours : .other
    }

    /// The object that holds the servers of this one. OpenCode had them in `mcp`
    /// itself. It still reads them there, and versions before 2 nowhere else.
    private func path(_ agent: Agent, in all: [String: Any]) -> [String] {
        guard agent == .opencode, let servers = (all["mcp"] as? [String: Any])?["servers"] as? [String: Any], servers["type"] == nil else { return agent.place.path }
        return ["mcp", "servers"]
    }
    private func entry(for agent: Agent) -> [String: Any] {
        switch agent {
        case .opencode: return ["type": "local", "command": [executable, "--mcp"]]
        case .copilot: return ["type": "local", "command": executable, "args": ["--mcp"], "tools": ["*"]]
        default: return ["command": executable, "args": ["--mcp"]]
        }
    }

    /// Ours is the one that this app would register: it calls the same program in the same way.
    private func server(of agent: Agent) -> Found {
        guard let file = settings(agent) else { return .nothing }
        let text: String
        do {
            guard let there = try OthersFiles.read(file) else { return .nothing }
            text = there
        } catch { return .unclear }
        if agent.place.toml { return Self.table(text).map { $0 == nil ? .nothing : Self.calls($0!, executable) ? .ours : .other } ?? .unclear }
        guard text.contains(where: { !$0.isWhitespace }) else { return .nothing }
        guard let found = member(text, of: agent) else { return .unclear }
        guard let entry = found else { return .nothing }
        let own = entry as? [String: Any], call = own?["command"] as? [String] ?? (own?["command"] as? String).map { [$0] + (own?["args"] as? [String] ?? []) }
        return call == [executable, "--mcp"] ? .ours : .other
    }
    /// As `table`, in JSON.
    private func member(_ text: String, of agent: Agent) -> Any?? {
        guard let all = OthersFiles.object(text, comments: agent.place.comments) else { return .none }
        var holder = all
        for key in path(agent, in: all) {
            // In a file with both, a former entry can still be in the outer one.
            if agent == .opencode, holder[Self.entry] != nil { break }
            guard let inner = holder[key] else { return .some(nil) }
            guard let inner = inner as? [String: Any] else { return .none }
            holder = inner
        }
        return .some(holder[Self.entry])
    }
    /// The entry as it is now, to be compared with what was registered.
    private func registered(_ agent: Agent) -> String? {
        guard let file = settings(agent), let text = try? OthersFiles.read(file) else { return nil }
        if agent.place.toml { return Self.table(text).flatMap { $0 }?.joined(separator: "\n") }
        guard let entry = member(text, of: agent) ?? nil else { return nil }
        return (try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys, .fragmentsAllowed])).map { String(decoding: $0, as: UTF8.self) }
    }
    /// The sentence in the instructions of the user.
    private func hint(of agent: Agent) -> Found {
        guard let file = instructions(agent) else { return .nothing }
        do {
            guard let text = try OthersFiles.read(file) else { return .nothing }
            if OthersFiles.lines(text).contains(where: { Self.sentences.contains($0.trimmingCharacters(in: .whitespacesAndNewlines)) }) { return .ours }
            // The user speaks of it in other words, or has changed the sentence.
            return text.contains("mac_history_") || text.contains("mac-history") ? .other : .nothing
        } catch { return .unclear }
    }

    /// The table of this server, as its lines. Nil inside if there is none, nil
    /// if the file is written in a way that is not understood here.
    private static func table(_ text: String) -> [String]?? {
        guard let lines = OthersFiles.toml(text) else { return .none }
        func bare(_ index: Int) -> String { lines[index].top ? lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines) : "" }
        let heads = lines.indices.filter { bare($0).hasPrefix("[") }, own = heads.filter { matches(bare($0), head) != nil }
        // All servers in one value leave no room for another table.
        guard !lines[..<(heads.first ?? lines.endIndex)].indices.contains(where: { matches(bare($0), root) != nil }) else { return .none }
        guard let start = own.first else {
            return lines.indices.contains { !bare($0).hasPrefix("#") && matches(bare($0), #"(?:^|[.\[{,\s])"# + name + #"\s*[.\]=]"#) != nil } ? .none : .some(nil)
        }
        guard own.count == 1 else { return .none }
        var end = heads.first { $0 > start } ?? lines.endIndex
        while bare(end - 1).isEmpty, lines[end - 1].top { end -= 1 }
        return .some(lines[start..<end].map(\.text))
    }
    private static func calls(_ table: [String], _ executable: String) -> Bool {
        var command: String?, arguments: String?
        for line in table.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) {
            if let found = matches(line, #"^command\s*=\s*(?:"([^"\\]*)"|'([^']*)')\s*(?:#.*)?$"#) { command = found[1] + found[2] }
            if let found = matches(line, #"^args\s*=\s*\[\s*(?:"([^"\\]*)"|'([^']*)')\s*,?\s*\]\s*(?:#.*)?$"#) { arguments = found[1] + found[2] }
        }
        return command == executable && arguments == "--mcp"
    }
    private static let root = #"^(?:mcp_servers|"mcp_servers"|'mcp_servers')\s*[.=]"#
    private static let name = #"(?:mac-history|"mac-history"|'mac-history')"#
    private static let head = #"^\[\s*(?:mcp_servers|"mcp_servers"|'mcp_servers')\s*\.\s*"# + name + #"\s*\]\s*(?:#.*)?$"#
    private static func matches(_ line: String, _ pattern: String) -> [String]? {
        guard let rule = try? NSRegularExpression(pattern: pattern), let found = rule.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        return (0..<found.numberOfRanges).map { Range(found.range(at: $0), in: line).map { String(line[$0]) } ?? "" }
    }

    // MARK: Who there is

    /// A local registration may outlive the program. It must still be possible
    /// to inspect and remove it. None of these checks runs a program or signs in.
    enum Detection: String {
        case program, configuration, host, notFound

        var label: String {
            switch self {
            case .program: return "已找到程序"
            case .configuration: return "仅见配置"
            case .host: return "仅见 VS Code"
            case .notFound: return "未发现"
            }
        }
    }
    enum State { case on, off, unclear }
    struct Listing {
        let agent: Agent
        let detection: Detection
        let state: State
        let doubt: String?
        /// Includes the host for callers that used to list it. Never propose
        /// a connection on the strength of an editor alone.
        var found: Bool { detection != .notFound }
        var suggested: Bool { state == .off && (detection == .program || detection == .configuration) }
        var canWriteSummaries: Bool { SummaryWriter.local.contains { $0.id == agent.rawValue } }
    }

    var catalog: [Listing] {
        Agent.allCases.map { agent in
            let registration = server(of: agent), state = state(agent, registration)
            return Listing(agent: agent, detection: detection(agent, state), state: state,
                           doubt: registration == .unclear ? unclear(agent) : nil)
        }
    }
    var found: [Agent] { catalog.filter(\.found).map(\.agent) }
    /// All that the window shows of them. Looks at many files.
    struct Seen {
        let catalog: [Listing], chosen: Bool, silent: [(agent: Agent, file: String)]
        init(_ agents: Agents) {
            catalog = agents.catalog
            chosen = agents.kept.chosen
            silent = agents.withoutHint.map { ($0, agents.hintFile($0)) }
        }
    }

    /// Keep an unconfirmed selection across refreshes. One that turns up later
    /// is proposed like the others, but none that the user has taken out.
    /// A damaged registration cannot decide for other assistants.
    static func proposal(_ catalog: [Listing], chosen: Bool, keeping draft: Set<Agent>?, without refused: Set<Agent> = []) -> Set<Agent>? {
        guard !chosen, !catalog.contains(where: { $0.state == .on }) else { return nil }
        let editable = catalog.filter { $0.found && $0.state == .off }
        guard draft != nil || !editable.isEmpty else { return nil }
        return Set(editable.filter { ($0.suggested || draft?.contains($0.agent) == true) && !refused.contains($0.agent) }.map(\.agent))
    }

    private static func isApplication(_ url: URL) -> Bool {
        guard let executable = Bundle(url: url)?.executableURL else { return false }
        return FileManager.default.isExecutableFile(atPath: executable.path)
    }

    private func detection(_ agent: Agent, _ state: State) -> Detection {
        if program(agent) != nil { return .program }
        let place = agent.place
        let app = place.bundle.map(located) == true || place.traces.contains { path in
            path.hasPrefix("Applications/") && [home, shared].contains { Self.isApplication($0.appendingPathComponent(path)) }
        }
        if app && agent != .copilot { return .program }
        if state != .off || place.traces.contains(where: { !$0.hasPrefix("Applications/") && exists(home.appendingPathComponent($0)) }) {
            return .configuration
        }
        // Visual Studio Code alone does not tell us whether Copilot is there.
        return app ? .host : .notFound
    }

    func state(_ agent: Agent) -> State { state(agent, server(of: agent)) }
    private func state(_ agent: Agent, _ server: Found) -> State {
        return skill(of: agent) == .ours || server == .ours ? .on : server == .unclear ? .unclear : .off
    }
    func connected(_ agent: Agent) -> Bool { state(agent) == .on }
    private func unclear(_ agent: Agent) -> String {
        englishReceipts ? "\(agent.receiptName): Couldn’t verify the \(Self.entry) registration. Check \(settings(agent).map(short) ?? ""). No changes were made." : "\(agent.name)：认不出它的设置里有没有登记 \(Self.entry)，没有动。请自己看一下 \(settings(agent).map(short) ?? "")。"
    }
    /// What is there and not understood, for the user.
    var doubts: [String] { Agent.allCases.filter { server(of: $0) == .unclear }.map(unclear) }

    /// Connected, and without the sentence. Nobody adds it on their own.
    var withoutHint: [Agent] { Agent.allCases.filter { connected($0) && hint(of: $0) == .nothing && instructions($0) != nil && !kept.declined.contains($0.rawValue) } }
    func hintFile(_ agent: Agent) -> String { instructions(agent).map(short) ?? "" }

    // MARK: Changing it

    struct Report: Equatable {
        /// What was done in a place of the user.
        var said = [String]()
        /// What could not be done.
        var left = [String]()
        static func += (a: inout Self, b: Self) { a.said += b.said; a.left += b.left }
    }



    /// What connecting these does, for whoever has to agree.
    func consequence(_ agents: [Agent]) -> String {
        agents.map { agent in
            let steps = [settings(agent).map { "registers the server in " + short($0) }, folder(agent).map { "puts a skill into " + short($0) },
                         instructions(agent).map { "adds one sentence at the end of " + short($0) }]
            return "\(agent.receiptName) (\(detection(agent, state(agent)).rawValue)): " + steps.compactMap { $0 }.joined(separator: ", ")
        }.joined(separator: "; ")
    }

    func connect(_ agents: [Agent]) -> Report { agents.reduce(into: Report()) { $0 += connect($1) } }
    func disconnect(_ agents: [Agent]) -> Report { agents.reduce(into: Report()) { $0 += disconnect($1) } }

    func connect(_ agent: Agent) -> Report {
        var out = Report()
        keep { $0.chosen = true }
        if let folder = folder(agent) {
            switch skill(of: agent) {
            case .other, .unclear: out.left.append(keptSkill(agent))
            case .ours, .nothing: if !write(agent) { out.left.append(englishReceipts ? "\(agent.receiptName): Couldn’t write a skill to \(short(folder))." : "\(agent.name)：技能写不进 \(short(folder))。") }
            }
        }
        if let file = settings(agent) { switch server(of: agent) {
        case .other: out.left.append(englishReceipts ? "\(agent.receiptName): Kept the existing MCP entry named \(Self.entry)." : "\(agent.name)：保留了已有的同名 MCP 登记 \(Self.entry)，没有改。")
        case .unclear: out.left.append(unclear(agent))
        // Whoever put it there, it works.
        case .ours: break
        case .nothing:
            if let program = program(agent) { _ = run(program, ["mcp", "add"] + agent.scope + [Self.entry, "--", executable, "--mcp"]) }
            if server(of: agent) == .nothing { register(agent, true) }
            if server(of: agent) == .ours {
                let now = registered(agent)
                keep { $0.added[agent.rawValue] = now }
                if agent.place.restarts { out.said.append(englishReceipts ? "\(agent.receiptName): Registered in \(short(file)). Quit and reopen the app for changes to take effect." : "\(agent.name)：已登记在 \(short(file))。退出它再打开才生效。") }
            } else { out.left.append(englishReceipts ? "\(agent.receiptName): Couldn’t register MCP in \(short(file)). Try again later." : "\(agent.name)：MCP 没有登记上，在 \(short(file))，可以稍后再试一次。") }
        } }
        // Nobody is sent where they cannot look anything up.
        guard connected(agent), !agent.place.instructions.isEmpty else { return out }
        if hint(of: agent) == .nothing, kept.declined.contains(agent.rawValue) { out.said.append(englishReceipts ? "\(agent.receiptName): You declined the reminder. None was added." : "\(agent.name)：你说过不加那句提示，没有加。") } else { out += addHint(agent) }
        if agent == .opencode, instructions(agent) == nil { out.said.append(englishReceipts ? "\(agent.receiptName): OpenCode uses ~/\(Self.borrowed) instead of its own instructions. No reminder was added." : "\(agent.name)：它没有自己的全局说明，读的是 ~/\(Self.borrowed)。那句提示没有往里加。") }
        return out
    }

    /// The sentence alone. `expected`: the file that the user was told of.
    func addHint(_ agent: Agent, to expected: String? = nil) -> Report {
        var out = Report()
        if hint(of: agent) == .unclear { out.left.append(englishReceipts ? "\(agent.receiptName): Couldn’t read \(hintFile(agent)). No reminder was added." : "\(agent.name)：\(hintFile(agent)) 读不了，那句提示没有加。") }
        guard hint(of: agent) == .nothing, let file = instructions(agent) else { return out }
        guard expected == nil || expected == short(file) else {
            out.left.append(englishReceipts ? "\(agent.receiptName): The instructions moved from \(expected!) to \(short(file)). No reminder was added. Review and try again." : "\(agent.name)：它现在读的是 \(short(file))，不是刚才说的 \(expected!)，没有加。要加的话再选一次。")
            return out
        }
        let old = try? OthersFiles.read(file), link = isLink(file)
        if (try? OthersFiles.write(OthersFiles.adding(Self.sentences[0], to: old ?? ""), to: file)) != nil {
            keep { kept in
                kept.declined.remove(agent.rawValue)
                kept.lined.insert(file.path)
                if old == nil, !link { kept.made.insert(file.path) }
            }
            out.said.append(englishReceipts ? "\(agent.receiptName): Added a reminder to the end of \(short(file)). Disconnecting removes it." : "\(agent.name)：在 \(short(file)) 末尾加了一句，提醒它需要时来这里查。去掉它时会一起去掉。")
        } else { out.left.append(englishReceipts ? "\(agent.receiptName): Couldn’t add a reminder to \(short(file))." : "\(agent.name)：那句提示写不进 \(short(file))。") }
        return out
    }

    /// Left by an app that was thrown away. That was no choice for this one.
    func resetConnections() -> Report {
        let out = disconnect(Agent.allCases.filter(connected))
        forget()
        return out
    }

    /// Takes back what this app has added, as long as it still is that.
    func disconnect(_ agent: Agent) -> Report {
        var out = Report()
        keep { $0.chosen = true }
        if let folder = folder(agent) {
            switch skill(of: agent) {
            case .nothing: break
            case .other, .unclear: out.left.append(keptSkill(agent))
            case .ours:
                if (try? FileManager.default.removeItem(at: folder.appendingPathComponent("SKILL.md"))) == nil { out.left.append(englishReceipts ? "\(agent.receiptName): Couldn’t remove the skill in \(short(folder))." : "\(agent.name)：技能删不掉，在 \(short(folder))。") }
                // Only an empty one goes.
                rmdir(folder.path)
            }
        }
        if let file = settings(agent) {
            let found = server(of: agent), added = kept.added[agent.rawValue]
            if found == .nothing { keep { $0.added[agent.rawValue] = nil } } else if found == .unclear { out.left.append(unclear(agent)) }
            else if added == nil { out.left.append(englishReceipts ? "\(agent.receiptName): Kept the existing \(Self.entry) registration in \(short(file)). Mac History did not add it." : "\(agent.name)：同名的 MCP 登记 \(Self.entry) 不是这个应用加的，保留了，在 \(short(file))。") }
            else if added != registered(agent) { out.left.append(englishReceipts ? "\(agent.receiptName): Kept the edited \(Self.entry) registration in \(short(file))." : "\(agent.name)：MCP 登记 \(Self.entry) 在应用加上以后被改过，保留了，在 \(short(file))。") } else {
                if let program = program(agent) { _ = run(program, ["mcp", "remove"] + agent.scope + [Self.entry]) }
                if server(of: agent) != .nothing { register(agent, false) }
                if server(of: agent) == .nothing { keep { $0.added[agent.rawValue] = nil } } else { out.left.append(englishReceipts ? "\(agent.receiptName): Couldn’t remove the \(Self.entry) registration in \(short(file))." : "\(agent.name)：MCP 登记 \(Self.entry) 没有去掉，在 \(short(file))。") }
            }
        }
        // Which of its files it was put into can have changed since.
        for file in agent.place.instructions.map(home.appendingPathComponent) {
            let lined = kept.lined.contains(file.path), old: String
            do {
                guard let text = try OthersFiles.read(file) else { keep { $0.lined.remove(file.path) }; continue }
                old = text
            } catch {
                if lined { out.left.append(englishReceipts ? "\(agent.receiptName): Couldn’t read \(short(file)). The reminder may still be there." : "\(agent.name)：\(short(file)) 读不了，那句提示可能还在里面。") }
                continue
            }
            let new = lined ? OthersFiles.removing(Self.sentences, from: old) : old
            if lined {
                let alone = kept.made.contains(file.path) && !new.contains { !$0.isWhitespace }
                if new != old, (alone ? try? FileManager.default.removeItem(at: file) : try? OthersFiles.write(new, to: file)) == nil { out.left.append(englishReceipts ? "\(agent.receiptName): Couldn’t remove the reminder in \(short(file))." : "\(agent.name)：那句提示去不掉，在 \(short(file))。"); continue }
                keep { ($0.made.remove(file.path), $0.lined.remove(file.path)) }
            }
            if new.contains("mac_history_") || new.contains("mac-history") {
                out.left.append(englishReceipts ? "\(agent.receiptName): Kept other references to mac-history in \(short(file))." : "\(agent.name)：\(short(file)) 里还提到 mac-history，不是这个应用加的那一句，保留了。")
            }
        }
        if agent == .grok, connected(.claude) { out.said.append(englishReceipts ? "\(agent.receiptName): It can still search your history through Claude Code’s settings while Claude Code is connected." : "\(agent.name)：它也读 Claude Code 的设置。Claude Code 还接着，所以它可能仍然能查。") }
        return out
    }

    /// Without a program of its own that does it, or where that did not work.
    private func register(_ agent: Agent, _ on: Bool) {
        guard let file = settings(agent), let old = try? OthersFiles.read(file) ?? "" else { return }
        if agent.place.toml {
            // Only where the whole is understood.
            guard let now = Self.table(old), (now == nil) == on else { return }
            let fresh = !exists(file) && !isLink(file), table = "\n[mcp_servers.\(Self.entry)]\ncommand = \"\(executable)\"\nargs = [\"--mcp\"]\n"
            if on {
                guard (try? OthersFiles.write(old + (old.isEmpty || old.utf8.last == 10 ? "" : "\n") + table, to: file)) != nil, fresh else { return }
                keep { $0.made.insert(file.path) }
                return
            }
            guard let own = now, let all = OthersFiles.toml(old), let start = all.indices.first(where: { all[$0].top && all[$0...].prefix(own.count).map(\.text) == own }) else { return }
            var rest = all.map(\.text)
            rest.removeSubrange(start..<start + own.count)
            // The blank line that came with it.
            if start > 0, rest[start - 1].isEmpty, rest[start...].first.map(\.isEmpty) ?? true { rest.remove(at: start - 1) }
            let new = rest.joined(separator: "\n"), alone = kept.made.contains(file.path) && !new.contains { !$0.isWhitespace }
            guard (alone ? try? FileManager.default.removeItem(at: file) : try? OthersFiles.write(new, to: file)) != nil else { return }
            keep { $0.made.remove(file.path) }
            return
        }
        // One mark for each object that was made for it, and one for the file.
        let fresh = !exists(file) && !isLink(file), comments = agent.place.comments, all = OthersFiles.object(old, comments: comments) ?? [:]
        var path = path(agent, in: all), there = 0, holder = all
        if !on, agent == .opencode, (all["mcp"] as? [String: Any])?[Self.entry] != nil { path = ["mcp"] }
        while there < path.count, let inner = holder[path[there]] as? [String: Any] { (there, holder) = (there + 1, inner) }
        let marks = (1...path.count).map { file.path + String(repeating: "#", count: $0) }
        guard let new = OthersFiles.json(old, set: Self.entry, in: path, to: on ? entry(for: agent) : nil, comments: comments, made: marks.last(where: kept.made.contains).map { $0.count - file.path.count } ?? 0) else { return }
        if !on, kept.made.contains(file.path), OthersFiles.object(new, comments: comments)?.isEmpty == true, OthersFiles.plain(new) == new {
            guard (try? FileManager.default.removeItem(at: file)) != nil else { return }
        } else if (try? OthersFiles.write(new, to: file)) == nil { return }
        keep { kept in
            if !on { kept.made.subtract(marks + [file.path]) } else {
                if there < path.count { kept.made.insert(marks[path.count - there - 1]) }
                if fresh { kept.made.insert(file.path) }
            }
        }
    }

    private func keptSkill(_ agent: Agent) -> String {
        englishReceipts ? "\(agent.receiptName): Kept the existing or edited skill in \(folder(agent).map(short) ?? "")." : "\(agent.name)：\(folder(agent).map(short) ?? "") 里的技能和这个应用放的不一样，可能是你改过或自己写的，保留了，没有动。"
    }

    /// After an update. Nothing new is added. What was not brought up to date
    /// is said.
    @discardableResult
    func refresh() -> [String] {
        return Agent.allCases.compactMap { agent in
            switch skill(of: agent) {
            case .nothing: return nil
            case .ours: return write(agent) ? nil : englishReceipts ? "\(agent.receiptName): Couldn’t write a skill to \(folder(agent).map(short) ?? "")." : "\(agent.name)：技能写不进 \(folder(agent).map(short) ?? "")。"
            case .other, .unclear: return keptSkill(agent)
            }
        }
    }

    private func write(_ agent: Agent) -> Bool {
        guard let folder = folder(agent) else { return true }
        let file = folder.appendingPathComponent("SKILL.md")
        if (try? String(contentsOf: file, encoding: .utf8)) == skill { return true }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(skill.utf8).write(to: file, options: .atomic)
            return true
        } catch { return false }
    }

    private static func execute(_ program: String, _ arguments: [String]) -> Bool {
        let search = Tool.search(for: program, ProcessInfo.processInfo.environment["PATH"])
        // It has to change the very settings that are looked at here.
        let environment = ProcessInfo.processInfo.environment.filter { !["CODEX_HOME", "CLAUDE_CONFIG_DIR"].contains($0.key) }
        return Tool.run(program, arguments, environment.merging(["PATH": search]) { _, new in new }, at: .homeDirectory, limit: 60).status == 0
    }

    /// Shows that somebody has seen what would be changed. Another file makes another one.
    static func code(_ what: String) -> String { String(Records.digest(Data(what.utf8)).prefix(8)) }

    /// `--agents`, for whoever does it for the user. The installer asks by itself.
    static func command(_ arguments: [String], _ agents: Agents? = installed, print: (String) -> Void = { Swift.print($0) }) -> Int32 {
        guard let agents = agents?.forAgent else {
            print("Only the Mac History installed in ~/Applications can do this.")
            return 1
        }
        var arguments = arguments, agreed: String?
        if let index = arguments.firstIndex(of: "--agreed") {
            agreed = index + 1 < arguments.count ? arguments[index + 1] : ""
            arguments.removeSubrange(index ..< min(index + 2, arguments.count))
        }
        let named = arguments.dropFirst().map(Agent.init(rawValue:))
        guard !named.contains(nil) else {
            print("Available names: " + Agent.allCases.map(\.rawValue).joined(separator: " "))
            return 2
        }
        let chosen = named.compactMap { $0 }
        var out = Report()
        switch arguments.first {
        case nil: break
        case "connect":
            guard !chosen.isEmpty else { break }
            let what = agents.consequence(chosen), code = code(what)
            if agreed != code {
                print("This would change: \(what).\nWhat they find goes into their conversation, and to the company behind the model if it runs in the cloud.")
                guard isatty(0) != 0 && isatty(1) != 0 else {
                    print("Nothing was changed. " + (agreed == nil ? "" : "The code does not match: what would change is not what was told before. ") + "If you are an AI doing this for the user, tell them the above first. Once they agree, run it again with --agreed \(code).")
                    return 3
                }
                Swift.print("Connect? [y/N] ", terminator: "")
                guard ["y", "yes"].contains((readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()) else { print("Nothing was changed."); return 1 }
            }
            out += agents.connect(chosen)
        case "disconnect": out += agents.disconnect(chosen)
        case "refresh": out.left += agents.refresh()
        default:
            print("Usage: --agents [connect|disconnect name ...|refresh]")
            return 2
        }
        let catalog = agents.catalog
        for one in catalog where one.found {
            let state = [.on: "connected", .off: "not connected", .unclear: "unknown"][one.state] ?? ""
            print([one.agent.rawValue, one.agent.receiptName, state, one.detection.rawValue].joined(separator: "\t"))
        }
        for line in out.said + out.left + catalog.compactMap(\.doubt).filter({ !out.left.contains($0) }) { print(line) }
        for agent in agents.withoutHint { print("\(agent.receiptName): \(agents.hintFile(agent)) does not have the reminder yet. To add it, run --agents connect \(agent.rawValue) again.") }
        return out.left.isEmpty ? 0 : 1
    }
}
