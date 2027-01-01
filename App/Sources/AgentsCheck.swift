import Foundation

/// `--check-session agents`. A home folder of its own, and a script in the
/// place of the programs. Never touches a real assistant.
/// Spec: access.md 来查记录的 AI, 承诺和目标
/// Spec: runtime.md 安装, 更新
@MainActor
func checkAgents(in parent: URL) throws {
    let files = FileManager.default
    func require(_ ok: Bool, _ name: String) throws {
        print(ok ? "PASS \(name)" : "FAIL \(name)")
        if !ok { throw PrivateFile.invalid }
    }
    final class Calls: @unchecked Sendable { var list = [[String]]() }
    let calls = Calls(), home = parent.appendingPathComponent("Home")
    let claude = home.appendingPathComponent(".claude.json"), codex = home.appendingPathComponent(".codex/config.toml")
    try files.createDirectory(at: codex.deletingLastPathComponent(), withIntermediateDirectories: true)
    let mine = "model = \"m\"\n\n[mcp_servers.other]\ncommand = \"/x\"\n"
    try Data(#"{"mcpServers":{"other":{"command":"/x"}},"theme":"dark"}"#.utf8).write(to: claude)
    try Data(mine.utf8).write(to: codex)
    let program = "/Example/Mac History.app/Contents/MacOS/MacHistory"
    /// What `claude mcp` and `codex mcp` do to their own files.
    @Sendable func run(_ name: String, _ arguments: [String]) -> Bool {
        calls.list.append([name] + arguments)
        let add = arguments[1] == "add"
        if name == "claude" {
            guard var all = (try? JSONSerialization.jsonObject(with: Data(contentsOf: claude))) as? [String: Any], var servers = all["mcpServers"] as? [String: Any] else { return false }
            servers[Agents.entry] = add ? ["command": arguments[arguments.count - 2], "args": ["--mcp"]] : nil
            all["mcpServers"] = servers
            return (try? JSONSerialization.data(withJSONObject: all).write(to: claude)) != nil
        }
        return (try? Data((mine + (add ? "\n[mcp_servers.\(Agents.entry)]\ncommand = \"\(program)\"\nargs = [\"--mcp\"]\n" : "")).utf8).write(to: codex)) != nil
    }
    func skill(_ text: String) -> String { "---\nname: mac-history\n---\nmac_history_search, Mac History \(text)\n" }
    func agents(_ text: String, after earlier: String? = nil, only: [Agent] = Agent.allCases) -> Agents {
        Agents(home: home, executable: program, skill: skill(text), earlier: earlier.map { [skill($0)] } ?? [], shared: home,
               program: { only.contains($0) ? [.claude: "claude", .codex: "codex"][$0] : nil }, run: run)
    }
    let skills = [Agent.claude: home.appendingPathComponent(".claude/skills/mac-history/SKILL.md"), .codex: home.appendingPathComponent(".agents/skills/mac-history/SKILL.md")]
    func text(_ agent: Agent) -> String? { try? String(contentsOf: skills[agent]!, encoding: .utf8) }
    let first = agents("one")
    try require(first.found == [.claude, .codex] && agents("one", only: [.codex]).found == [.claude, .codex] && !first.connected(.claude) && !first.connected(.codex) && calls.list.isEmpty,
                "what is on this Mac is found, and none is connected by itself")
    let local = agents("one", only: [.codex]).catalog
    try require(local.filter { $0.detection == .program }.map(\.agent) == [.codex] &&
                local.filter { $0.detection == .configuration }.map(\.agent) == [.claude] && calls.list.isEmpty,
                "a configuration is not evidence of a program, and detection runs nothing")
    first.refresh()
    try require(skills.values.allSatisfy { !files.fileExists(atPath: $0.path) }, "an update adds none")
    try require(first.connect(.claude).left.isEmpty && first.connected(.claude) && !first.connected(.codex) && text(.claude) != nil && text(.codex) == nil,
                "only the one that was chosen is connected")
    try require(calls.list == [["claude", "mcp", "add", "--scope", "user", "mac-history", "--", program, "--mcp"]], "its own program adds the server")
    try require(first.connect(.claude).left.isEmpty && calls.list.count == 1 && first.connect(.codex).left.isEmpty && first.connected(.codex), "twice changes nothing")
    // Through the command, whoever does it for the user first gets to know what would change.
    _ = first.disconnect(.codex)
    var said = [String]()
    func command(_ more: [String]) -> Int32 { said = []; return Agents.command(["connect", "codex"] + more, first) { said.append($0) } }
    try require(command([]) == 3 && !first.connected(.codex) && text(.codex) == nil && said.joined().contains(".codex/config.toml") && said.joined().contains("--agreed "), "the command tells which files it changes, and changes none")
    try require(said.joined().contains(".agents/skills/mac-history") && !said.joined().contains("AGENTS") && !said.joined().contains("sentence"), "the Codex preview offers just the server and the skill")
    let code = Agents.code(first.connection(.codex).notice)
    try require(command(["--agreed", "x"]) == 3 && command(["--agreed"]) == 3 && !first.connected(.codex) && Agents.command(["connect", "claude-code", "--agreed", code], first, print: { _ in }) == 3, "another word than the one that came with it does not count")
    try require(command(["--agreed", code]) == 0 && first.connected(.codex) && !said.joined().contains("reminder"), "the command connects Codex without offering a hint")
    let next = agents("two", after: "one")
    try require(next.disconnect(.claude).left.isEmpty && !next.connected(.claude) && !files.fileExists(atPath: skills[.claude]!.deletingLastPathComponent().path) && next.connected(.codex),
                "one that is taken away leaves nothing of ours")
    let rest = try JSONSerialization.jsonObject(with: Data(contentsOf: claude)) as? [String: Any]
    try require(rest?["theme"] as? String == "dark" && (rest?["mcpServers"] as? [String: Any])?.keys.sorted() == ["other"], "and everything else stays")
    next.refresh()
    try require(!next.connected(.claude) && text(.claude) == nil && text(.codex)?.contains("two") == true, "an update brings the text up to date, not the one that was taken away")

    // Something of the user under the same name.
    try files.createDirectory(at: skills[.claude]!.deletingLastPathComponent(), withIntermediateDirectories: true)
    let changed = skill("one") + "My own notes: mac_history_search finds receipts.\n"
    try Data(changed.utf8).write(to: skills[.claude]!)
    try Data(#"{"mcpServers":{"mac-history":{"command":"/mine"}}}"#.utf8).write(to: claude)
    let count = calls.list.count
    try require(!next.connected(.claude) && next.connect(.claude).left.count == 2 && next.disconnect(.claude).left.count == 2 && text(.claude) == changed && calls.list.count == count,
                "what the user has under the same name is kept and named")
    try require(next.refresh().count == 1 && text(.claude) == changed, "an update keeps a text that the user changed, and says so")
    for (command, arguments) in [(program, ["--mcp", "--mine"]), (program, []), ("/Other/MacHistory", ["--mcp"])] {
        try JSONSerialization.data(withJSONObject: ["mcpServers": ["mac-history": ["command": command, "args": arguments]]]).write(to: claude)
        let before = try Data(contentsOf: claude)
        try require(!next.connected(.claude) && next.disconnect(.claude).left.count == 2 && Data(contentsOf: claude) == before && calls.list.count == count, "a server that is called in another way is not ours")
    }
    // The same entry of Codex, as it can be written, and what nobody here
    // understands. What is not as it was added stays.
    let codexSkill = try Data(contentsOf: skills[.codex]!)
    let inside = "[a]\nb = \"\"\"\n[mcp_servers.mac-history]\ncommand = \"\(program)\"\nargs = [\"--mcp\"]\n\"\"\"\n"
    for (head, body, state) in [("[mcp_servers.'mac-history'] # mine", "", Agents.State.on), ("[ mcp_servers . \"mac-history\" ]", "", .on),
                                ("[mcp_servers.mac-history]", "env = { A = \"b\" }\n", .on), ("[mcp_servers]\nmac-history = { command = \"x\" }\n[y]", "", .unclear), ("[mcp_servers.mac-history.env]", "", .unclear),
                                ("[projects.\"/x/mac-history\"]", "", .off), ("# [mcp_servers.mac-history]\n[z]", "", .off), (inside + "[z]", "", .off), ("[z]\nc = [\n[1],\n\"[mcp_servers.mac-history]\"]", "", .off),
                                ("[z]\nc = \"open", "", .unclear), ("[z]\nc = [", "", .unclear)] as [(String, String, Agents.State)] {
        try? files.removeItem(at: skills[.codex]!)
        try Data((mine + "\n" + head + "\ncommand = \"\(program)\"\nargs = ['--mcp',] # x\n" + body).utf8).write(to: codex)
        let before = try Data(contentsOf: codex), was = next.state(.codex), left = next.disconnect(.codex).left, now = try Data(contentsOf: codex)
        try require(was == state && now == before && next.state(.codex) == state && left.isEmpty == (state == .off) && next.doubts.isEmpty == (state != .unclear), "\(head.suffix(40).replacingOccurrences(of: "\n", with: " ")) is \(state), and stays")
    }
    // Example text inside a real table cannot supply its command. A
    // duplicate table or an unclosed value is never safe to edit.
    let header = "[mcp_servers.mac-history]\n"
    let example = "example = \"\"\"\ncommand = \"\(program)\"\nargs = [\"--mcp\"]\n\"\"\"\n"
    let samples = (0..<600).map { "[projects.\"\($0)\"]\nactive = true\n" }.joined()
    let invocation = "command = '\(program)'\nargs = ['--mcp', ]\n"
    let beforeTable = samples + "[demo]\n" + example
    guard let parsed = AgentTable(beforeTable + header + invocation + "[next]\nother = 1\n") else { throw PrivateFile.invalid }
    try require(parsed.calls(program) && parsed.removingRegistration() == beforeTable + "[next]\nother = 1\n",
                "only the matching table is removed from a large file")
    try require(AgentTable(header + example)?.calls(program) == false &&
                AgentTable(header + invocation + header) == nil && AgentTable(samples + "bad = [") == nil,
                "example commands do not connect and ambiguous tables stay untouched")
    // All servers in one value leave no room for a table.
    for text in ["mcp_servers = { other = { command = \"/x\" } }\n", "mcp_servers.other.command = \"/x\"\n"] {
        try Data(text.utf8).write(to: codex)
        let plain = agents("two", only: [])
        try require(plain.connect(.codex).left.contains { $0.contains("认不出") } && String(contentsOf: codex, encoding: .utf8) == text, "settings that would no longer be valid are left as they are")
        _ = plain.disconnect(.codex)
    }
    // One that looks like it inside a text stays, and the real one goes.
    try Data((mine + inside).utf8).write(to: codex)
    let real = agents("two", only: [])
    _ = real.connect(.codex)
    try require(real.connected(.codex) && real.disconnect(.codex).left.isEmpty && String(contentsOf: codex, encoding: .utf8) == mine + inside, "only the table itself is taken out")
    let noNewline = "model = \"m\""
    try Data(noNewline.utf8).write(to: codex)
    _ = real.connect(.codex)
    try require(real.connected(.codex) && real.disconnect(.codex).left.isEmpty && String(contentsOf: codex, encoding: .utf8) == noNewline,
                "the final newline is left as it was")

    // Another program edits the entry after the initial ownership check.
    for (agent, file, original, changed) in [
        (Agent.codex, codex, mine, mine + header + invocation + "enabled = false\n"),
        (.claude, claude, "{}", #"{"mcpServers":{"mac-history":{"command":"/elsewhere","args":["--mcp"]}}}"#)
    ] {
        let old = try Data(contentsOf: file)
        try Data(original.utf8).write(to: file)
        _ = real.connect(agent)
        let other = Agents(home: home, executable: program, skill: skill("two"), shared: home, program: { _ in "example" }, run: { _, _ in
            try? Data(changed.utf8).write(to: file)
            return false
        })
        try require(real.connected(agent) && !other.disconnect(agent).left.isEmpty && String(contentsOf: file, encoding: .utf8) == changed,
                    "a fallback never removes the changed registration for \(agent.rawValue)")
        try old.write(to: file)
    }
    // In one batch a previous command can change the next destination.
    let isolated = parent.appendingPathComponent("Relocation")
    let pi = isolated.appendingPathComponent(".pi/agent")
    try files.createDirectory(at: pi, withIntermediateDirectories: true)
    let override = pi.appendingPathComponent("AGENTS.override.md")
    let batch = Agents(home: isolated, executable: program, skill: skill("two"), shared: isolated, program: { $0 == .claude ? "claude" : nil }, run: { _, _ in
        try? Data("Example".utf8).write(to: override)
        return false
    })
    let plans = [Agent.claude, .pi].map(batch.connection)
    let result = batch.connect(reviewed: plans)
    try require(batch.connected(.claude) && !batch.connected(.pi) && !result.left.isEmpty &&
                String(contentsOf: override, encoding: .utf8) == "Example", "a command cannot redirect the next assistant to other instructions")

    // Its own program does not take it away.
    try Data(mine.utf8).write(to: codex)
    _ = agents("two", only: []).connect(.codex)
    chmod(codex.deletingLastPathComponent().path, 0o500)
    let stubborn = agents("two", only: []), kept = stubborn.disconnect(.codex).left
    chmod(codex.deletingLastPathComponent().path, 0o700)
    try require(!kept.isEmpty && stubborn.connected(.codex), "one that stays is not said to be gone")
    try Data("{\"mcpServers\":".utf8).write(to: claude)
    try require(next.state(.claude) == .unclear && next.disconnect(.claude).left.contains { $0.contains("认不出") }, "settings that cannot be read are not an empty list")
    try files.createDirectory(at: skills[.codex]!.deletingLastPathComponent(), withIntermediateDirectories: true)
    try codexSkill.write(to: skills[.codex]!)
    let own = home.appendingPathComponent("mine.md")
    try files.removeItem(at: skills[.codex]!)
    try Data("---\nname: mac-history\n---\nMac History\n".utf8).write(to: own)
    try files.createSymbolicLink(at: skills[.codex]!, withDestinationURL: own)
    next.refresh()
    try require(next.connect(.codex).left.count == 1 && !((try String(contentsOf: own, encoding: .utf8)).contains("two")), "a link is not written through")
    // The program that would register it fails or is gone.
    try Data("{}".utf8).write(to: claude)
    try files.removeItem(at: skills[.claude]!)
    let gone = agents("three", only: [])
    try require(gone.connect(.claude).left.isEmpty && gone.connected(.claude) && gone.found.contains(.claude), "without its program the server is added all the same")
    try checkPlaces(parent.appendingPathComponent("Places"), require)
    try checkHints(parent.appendingPathComponent("Hints"), require)
    try checkOthers(parent.appendingPathComponent("Others"), require)
}

/// Each with the places and the form that its own documents name.
/// Spec: access.md 来查记录的 AI, 承诺和目标
@MainActor
private func checkOthers(_ parent: URL, _ require: (Bool, String) throws -> Void) throws {
    let files = FileManager.default, program = "/Example/Mac History.app/Contents/MacOS/MacHistory", sentence = Agents.sentences[0]
    var home = parent.appendingPathComponent("0")
    func fresh() -> Agents {
        home = parent.appendingPathComponent(UUID().uuidString)
        try? files.createDirectory(at: home, withIntermediateDirectories: true)
        return Agents(home: home, executable: program, skill: "skill", shared: home.appendingPathComponent("Shared"), program: { _ in nil }, run: { _, _ in false })
    }
    func file(_ path: String) -> URL { home.appendingPathComponent(path) }
    func put(_ path: String, _ text: String) throws {
        try files.createDirectory(at: file(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file(path))
    }
    func text(_ path: String) -> String? { try? String(contentsOf: file(path), encoding: .utf8) }
    /// Every file below the home folder but the memory of the app itself.
    func everything() -> [String] {
        ((files.enumerator(atPath: home.path)?.allObjects as? [String]) ?? []).filter { path in
            var folder: ObjCBool = false
            return files.fileExists(atPath: file(path).path, isDirectory: &folder) && !folder.boolValue && !path.hasSuffix("agents.json")
        }.sorted()
    }
    let plain: [String: Any] = ["command": program, "args": ["--mcp"]]
    let copilot: [String: Any] = ["type": "local", "command": program, "args": ["--mcp"], "tools": ["*"]], open: [String: Any] = ["type": "local", "command": [program, "--mcp"]]
    let cases: [(Agent, String?, [String], [String: Any], String)] = [
        (.copilot, ".copilot/mcp-config.json", ["mcpServers"], copilot, ".copilot/copilot-instructions.md"), (.kimi, ".kimi-code/mcp.json", ["mcpServers"], plain, ".kimi-code/AGENTS.md"),
        (.pi, ".pi/agent/mcp.json", ["mcpServers"], plain, ".pi/agent/AGENTS.md"), (.qwen, ".qwen/settings.json", ["mcpServers"], plain, ".qwen/QWEN.md"),
        (.zcode, ".zcode/cli/config.json", ["mcp", "servers"], plain, ".zcode/AGENTS.md"), (.opencode, ".config/opencode/opencode.jsonc", ["mcp"], open, ".config/opencode/AGENTS.md"),
        (.grok, ".grok/config.toml", [], [:], ".grok/AGENTS.md"), (.minimax, ".minimax/mcp.json", ["mcpServers"], plain, ".minimax/AGENTS.md"), (.dsh, nil, [], [:], ".dsh/AGENTS.md")
    ]
    for (agent, settings, path, entry, instructions) in cases {
        let toml = agent == .grok, table = "\n[mcp_servers.mac-history]\ncommand = \"\(program)\"\nargs = [\"--mcp\"]\n"
        for own in [nil, toml ? "# mine\n[mcp_servers.other]\ncommand = \"/x\"\n" : "{\n  \"theme\": \"dark\",\n  \"mcp\": { \"timeout\": 5 },\n  \"mcpServers\": {\n    \"other\": { \"command\": \"/x\" }\n  }\n}\n"] where own == nil || settings != nil {
            let agents = fresh()
            if let own, let settings {
                try put(settings, own)
                try put(instructions, "Mine.\n")
            }
            let was = everything(), told = agents.connect(agent)
            var place = settings.flatMap(text).flatMap { Records.row(Data($0.utf8)) }
            for key in path { place = place?[key] as? [String: Any] }
            let there = place?[Agents.entry] as? [String: Any]
            try require(told.left.isEmpty && agents.state(agent) == .on && (toml ? text(settings!) == (own ?? "") + table : NSDictionary(dictionary: there ?? [:]).isEqual(to: entry)) && text(instructions) == (own == nil ? "" : "Mine.\n") + sentence + "\n" &&
                        told.said.contains { $0.contains("~/" + instructions) } && Agent.allCases.filter(agents.connected) == [agent], "\(agent.name) is connected where it looks\(own == nil ? "" : ", beside what is there")")
            try require((text(".dsh/skills/mac-history/SKILL.md") == "skill") == (agent == .dsh) && everything().count == (own == nil ? 2 : was.count), "and nowhere else")
            let once = settings.flatMap(text)
            _ = agents.connect(agent)
            try require(settings.flatMap(text) == once && Agents.Seen(agents).silent.isEmpty, "twice changes nothing")
            try require(agents.disconnect(agent).left.isEmpty && agents.state(agent) == .off && everything() == was && (own == nil || (settings.flatMap(text) == own && text(instructions) == "Mine.\n")), "and taken away to the byte")
        }
    }

    // Two forms and two files of OpenCode, with comments.
    let comments = "// mine\n{\n  \"model\": \"a//b\", /* why, \"mcp\": { */\n  \"mcp\": {\n    // the servers\n    \"servers\": {\n      \"other\": { \"type\": \"local\", \"command\": [\"x\",], }, // mine too\n    },\n  },\n}\n"
    for (name, old, path) in [("opencode.jsonc", comments, ["mcp", "servers"]), ("opencode.json", "{\"mcp\":{\"other\":{\"type\":\"remote\",\"url\":\"https://x.invalid\"}}}", ["mcp"]),
                              ("opencode.json", "{\"mcp\":{\"servers\":{\"type\":\"local\",\"command\":[\"x\"]}}}", ["mcp"]), ("opencode.json", "{\"mcp\":{\"servers\":{}}}", ["mcp", "servers"])] {
        let agents = fresh(), where_ = ".config/opencode/" + name
        try put(where_, old)
        let told = agents.connect(.opencode)
        var place = text(where_).flatMap { OthersFiles.object($0, comments: true) }
        for key in path { place = place?[key] as? [String: Any] }
        try require(told.left.isEmpty && NSDictionary(dictionary: place?[Agents.entry] as? [String: Any] ?? [:]).isEqual(to: open) && !files.fileExists(atPath: file(".config/opencode/opencode.json" + (name.hasSuffix("c") ? "" : "c")).path),
                    "OpenCode: the form that is there is kept, in \(name) under \(path.joined(separator: "."))")
        try require(name == "opencode.json" || ["// mine", "/* why, \"mcp\": { */", "// the servers", "// mine too"].allSatisfy { text(where_)!.contains($0) }, "and every comment")
        try require(agents.disconnect(.opencode).left.isEmpty && agents.state(.opencode) == .off && (text(where_) == old || old.contains("\"servers\":{}")), "and it is taken away again")
    }
    // One that is last in its object, with a comment after it, and one that was moved to the new form by hand.
    var agents = fresh()
    try put(".config/opencode/opencode.jsonc", "{\n  \"mcp\": {\n    \"a\": { \"type\": \"local\", \"command\": [\"x\"] }, // of a\n    \"mac-history\": { \"type\": \"local\", \"command\": [\"\(program)\", \"--mcp\"], \"enabled\": true } // of ours\n  } // end\n}\n")
    agents.keep { $0.added = ["opencode": "{\"command\":[\"\(program.replacingOccurrences(of: "/", with: "\\/"))\",\"--mcp\"],\"enabled\":true,\"type\":\"local\"}"]; $0.lined = [] }
    try require(agents.connected(.opencode) && agents.disconnect(.opencode).left.isEmpty && text(".config/opencode/opencode.jsonc")!.contains("// of a\n") && text(".config/opencode/opencode.jsonc")!.contains("// of ours\n  } // end") &&
                OthersFiles.object(text(".config/opencode/opencode.jsonc")!, comments: false) == nil && agents.state(.opencode) == .off, "the last of several goes without the comments of others")
    try put(".config/opencode/opencode.json", "{\"mcp\":{\"servers\":{\"mac-history\":{\"type\":\"local\",\"command\":[\"/mine\"]}}}}")
    try require(agents.state(.opencode) == .off && agents.connect(.opencode).left.contains { $0.contains("保留了") }, "an entry of the user is found in either file")

    // A former entry beside the new list.
    agents = fresh()
    try put(".config/opencode/opencode.json", "{\"mcp\":{\"mac-history\":{\"type\":\"local\",\"command\":[\"\(program)\",\"--mcp\"]},\"servers\":{\"x\":{\"type\":\"local\",\"command\":[\"x\"]}}}}")
    agents.keep { $0.added = ["opencode": "{\"command\":[\"\(program.replacingOccurrences(of: "/", with: "\\/"))\",\"--mcp\"],\"type\":\"local\"}"] }
    try require(agents.connected(.opencode) && agents.disconnect(.opencode).left.isEmpty && text(".config/opencode/opencode.json") == "{\"mcp\":{\"servers\":{\"x\":{\"type\":\"local\",\"command\":[\"x\"]}}}}", "an entry in the former place is found and taken away too")

    // OpenCode reads the instructions of Claude Code as long as it has none.
    agents = fresh()
    try put(".claude/CLAUDE.md", "Mine.\n")
    let borrowed = agents.connect(.opencode)
    try require(!files.fileExists(atPath: file(".config/opencode/AGENTS.md").path) && text(".claude/CLAUDE.md") == "Mine.\n" && borrowed.said.contains { $0.contains("CLAUDE.md") } && Agents.Seen(agents).silent.isEmpty,
                "no file is made that would hide the instructions of the user from it")
    // Pi reads the first of three.
    for (name, first) in [("CLAUDE.md", ".pi/agent/CLAUDE.md"), ("AGENTS.override.md", ".pi/agent/AGENTS.override.md")] {
        agents = fresh()
        try put(".pi/agent/" + name, "")
        try put(".pi/agent/CLAUDE.md", "")
        _ = agents.connect(.pi)
        try require(text(first) == sentence + "\n" && !files.fileExists(atPath: file(".pi/agent/AGENTS.md").path), "Pi: it goes into \(name), which Pi reads")
    }

    // Grok Build has settings of its own and reads those of Claude Code too.
    agents = fresh()
    try files.createDirectory(at: file(".claude"), withIntermediateDirectories: true)
    let both = agents.connect([.claude, .grok])
    try require(both.left.isEmpty && agents.connected(.grok) && agents.connected(.claude), "Grok Build and Claude Code are connected each on its own")
    try require(agents.disconnect(.grok).said.contains { $0.contains("Claude Code 还接着") } && !agents.connected(.grok) && agents.connected(.claude), "it goes alone, and what it still reads is said")

    // Only what this app has added is taken away again.
    agents = fresh()
    let theirs = "{\"mcpServers\":{\"mac-history\":{\"command\":\"\(program)\",\"args\":[\"--mcp\"]}}}"
    try put(".cursor/mcp.json", theirs)
    try put(".qwen/QWEN.md", sentence + "\n")
    try require(agents.connected(.cursor) && agents.disconnect(.cursor).left.contains { $0.contains("不是这个应用加的") } && text(".cursor/mcp.json") == theirs, "an entry that the user made stays, and that is said")
    try require(agents.connect(.qwen).left.isEmpty && agents.disconnect(.qwen).left.contains { $0.contains("QWEN.md") } && text(".qwen/QWEN.md") == sentence + "\n", "a sentence that the user put there stays, and that is said")
    _ = agents.connect(.kimi)
    let entry = text(".kimi-code/mcp.json")!
    let edited = entry.replacingOccurrences(of: "\"--mcp\"]", with: "\"--mcp\"], \"env\": {\"A\": \"b\"}")
    try put(".kimi-code/mcp.json", edited)
    try require(edited != entry && agents.disconnect(.kimi).left.contains { $0.contains("被改过") } && text(".kimi-code/mcp.json") == edited, "an entry that was changed since stays, and that is said")
    _ = agents.connect(.pi)
    try put(".pi/agent/AGENTS.md", text(".pi/agent/AGENTS.md")! + sentence + "\n")
    try require(agents.disconnect(.pi).left.count == 1 && text(".pi/agent/AGENTS.md") == sentence + "\n", "one sentence was added, one goes")

    // An entry that could not be made leads to no sentence.
    agents = fresh()
    try put(".qwen/settings.json", "{\"mcpServers\": []}")
    try require(agents.connect(.qwen).left.count == 1 && text(".qwen/QWEN.md") == nil, "nobody is sent where they cannot look anything up")
    // The sentence alone, only where the user was told that it goes.
    agents = fresh()
    try put(".pi/agent/AGENTS.md", "usual\n")
    _ = agents.connect(.pi)
    try put(".pi/agent/AGENTS.md", "usual\n")
    let was = agents.hintFile(.pi)
    try put(".pi/agent/AGENTS.override.md", "special\n")
    try require(agents.addHint(.pi, to: was).left.count == 1 && text(".pi/agent/AGENTS.md") == "usual\n" && text(".pi/agent/AGENTS.override.md") == "special\n", "it goes nowhere else than the user was told")
    chmod(file(".pi/agent/AGENTS.override.md").path, 0)
    try require(agents.connect(.pi).left.contains { $0.contains("读不了") } && text(".pi/agent/AGENTS.md") == "usual\n", "instructions that cannot be read are no empty ones, and that is said")
    chmod(file(".pi/agent/AGENTS.override.md").path, 0o600)
    agents.keep { $0.declined = ["pi"] }
    try require(agents.connect(.pi).said.contains { $0.contains("没有加") } && text(".pi/agent/AGENTS.override.md") == "special\n" && agents.addHint(.pi).left.isEmpty && text(".pi/agent/AGENTS.override.md") == "special\n" + sentence + "\n", "who said no to it is not overruled, and can still choose it")
    let queued = agents.hintFile(.pi)
    _ = agents.disconnect(.pi)
    try require(!agents.connected(.pi) && !agents.addHint(.pi, to: queued).left.isEmpty &&
                text(".pi/agent/AGENTS.override.md") == "special\n", "a queued reminder cannot recreate instructions after disconnection")
    // A link to a file that is not there yet.
    agents = fresh()
    try files.createDirectory(at: file(".cursor"), withIntermediateDirectories: true)
    try files.createDirectory(at: file("dots"), withIntermediateDirectories: true)
    try files.createSymbolicLink(atPath: file(".cursor/mcp.json").path, withDestinationPath: "../dots/mcp.json")
    try require(agents.connect(.cursor).left.isEmpty && text("dots/mcp.json")?.contains(program) == true && agents.disconnect(.cursor).left.isEmpty && (try? files.destinationOfSymbolicLink(atPath: file(".cursor/mcp.json").path)) == "../dots/mcp.json", "a link stays one, also where nothing was behind it")
}

/// Whether something that an AI is told is in Chinese.
/// Helper
func hasHan(_ value: Any) -> Bool {
    let text = value as? String ?? (try? JSONSerialization.data(withJSONObject: value)).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
    return text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
}

/// A bundle with a program that must never be run.
/// Helper
func exampleAssistant(_ app: URL) throws {
    let binary = app.appendingPathComponent("Contents/MacOS/Example")
    try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\nexit 1\n".utf8).write(to: binary)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleExecutable": "Example", "CFBundlePackageType": "APPL"], format: .xml, options: 0)
        .write(to: app.appendingPathComponent("Contents/Info.plist"))
}

/// AIs with nothing but a file of settings, and ones that were installed in
/// another way.
/// Spec: access.md 来查记录的 AI, 承诺和目标
@MainActor
private func checkPlaces(_ home: URL, _ require: (Bool, String) throws -> Void) throws {
    let files = FileManager.default, program = "/Example/Mac History.app/Contents/MacOS/MacHistory"
    let agents = Agents(home: home, executable: program, skill: "skill", shared: home.appendingPathComponent("Shared"), program: { _ in nil }, run: { _, _ in false })
    func file(_ path: String) -> URL { home.appendingPathComponent(path) }
    func put(_ path: String, _ text: String) throws {
        try files.createDirectory(at: file(path).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file(path))
    }
    func text(_ path: String) -> String? { try? String(contentsOf: file(path), encoding: .utf8) }
    try require(agents.found.isEmpty && agents.catalog.map(\.agent) == Agent.allCases &&
                agents.catalog.allSatisfy { $0.detection == .notFound && $0.state == .off },
                "an empty home has none but all the choices are known")
    try files.createDirectory(at: file("Applications/Cursor.app"), withIntermediateDirectories: true)
    try require(agents.found.isEmpty, "an empty application folder is not a program")
    for app in ["Claude", "Cursor", "Antigravity", "Visual Studio Code", "ZCode", "MiniMax Code"] { try exampleAssistant(file("Shared/Applications/\(app).app")) }
    try put(".claude.json", "{}")
    try put(".codex/config.toml", "model = \"m\"\n")
    for folder in [".config/opencode", ".dsh", ".kimi-code", ".pi/agent", ".qwen", ".grok"] { try files.createDirectory(at: file(folder), withIntermediateDirectories: true) }
    try require(agents.found == Agent.allCases, "one is found by what it leaves, wherever its program is")
    let catalog = agents.catalog
    try require(catalog.filter { $0.detection == .host }.map(\.agent) == [.copilot] &&
                catalog.filter { $0.detection == .program }.map(\.agent) == [.desktop, .cursor, .antigravity, .zcode, .minimax] &&
                catalog.filter(\.canWriteSummaries).map(\.agent) == [.claude, .codex, .cursor, .antigravity, .copilot, .grok],
                "an editor is only a host and support for writing is independent of what was found")
    var lines = [String]()
    try require(Agents.command([], agents, print: { lines.append($0) }) == 0 &&
                lines.contains("github-copilot\tGitHub Copilot\tnot connected\thost") &&
                lines.contains("codex\tCodex\tnot connected\tconfiguration") &&
                lines.contains("claude-desktop\tClaude Desktop\tnot connected\tprogram") && !lines.contains { hasHan($0) }, "the command distinguishes a host and a configuration from programs")
    try put(".cursor/mcp.json", "{broken")
    let damaged = agents.catalog
    let initial = Agents.proposal(damaged, chosen: false, keeping: nil)
    try require(initial?.contains(.desktop) == true && initial?.contains(.copilot) == false && initial?.contains(.cursor) == false &&
                Agents.proposal(damaged, chosen: true, keeping: nil) == nil,
                "an unknown registration does not bypass confirmation, and a host is never preselected")
    let rest = Set(damaged.filter(\.suggested).map(\.agent)).subtracting([.codex])
    try require(Agents.proposal(damaged, chosen: false, keeping: [.cursor, .codex], without: rest) == [.codex] &&
                Agents.proposal(catalog, chosen: false, keeping: [], without: Set(Agent.allCases)) == [] && Agents.proposal(catalog, chosen: false, keeping: [.copilot])?.contains(.copilot) == true,
                "coming back preserves an unconfirmed choice and drops newly unavailable entries")
    // First there is only an editor. Then another one turns up.
    func only(_ bundles: [String]) -> [Agents.Listing] { Agents(home: file("None"), executable: program, skill: "skill", shared: file("None"), located: { bundles.contains($0) }, program: { _ in nil }, run: { _, _ in false }).catalog }
    let editor = only(["com.microsoft.VSCode"]), both = only(["com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92"]), before = Agents.proposal(editor, chosen: false, keeping: nil)
    try require(editor.filter(\.found).map(\.agent) == [.copilot] && before == [] && Agents.proposal(both, chosen: false, keeping: before) == [.cursor] &&
                Agents.proposal(both, chosen: false, keeping: [], without: [.cursor]) == [] && Agents.proposal(both, chosen: true, keeping: before) == nil,
                "one that is installed later is proposed, unless the user has taken it out or has confirmed")
    try files.removeItem(at: file(".cursor/mcp.json"))
    let elsewhere = Agents(home: file("None"), executable: program, skill: "skill", shared: file("None"), located: { $0 == "com.todesktop.230313mzl4w4u92" }, program: { _ in nil }, run: { _, _ in false })
    try require(elsewhere.found == [.cursor], "an application is found wherever it was put")

    let desktop = "Library/Application Support/Claude/claude_desktop_config.json"
    // As its owner has it: an odd order, numbers, and a name inside a text.
    let cases = [(nil, nil), ("", nil), ("{}", nil), ("{\n  \"zebra\": 1.50,\n  \"mcpServers\": {\n    \"other\": { \"command\": \"/x\", \"args\": [\"\\\"mcpServers\\\": {\"] }\n  },\n  \"a\": [1, {\"mcpServers\": {}}]\n}\n", nil),
                 ("{\"mcpServers\":{},\"z\":true}", nil), ("{\"preferences\": {\"x\": \"}\"}}", nil),
                 ("{ // mine\n \"mcpServers\": {} }", "认不出"), ("{\"mcpServers\": []}", "认不出"), ("{\"mcpServers\": {\"mac-history\": {\"command\": \"/mine\"}}}", "保留了")] as [(String?, String?)]
    for (old, problem) in cases {
        try? files.removeItem(at: file(desktop))
        if let old { try put(desktop, old) }
        let before = old.flatMap { Records.row(Data($0.utf8)) } ?? [:]
        let added = agents.connect(.desktop), now = text(desktop), after = now.flatMap { Records.row(Data($0.utf8)) } ?? [:]
        if let problem {
            try require(added.left.count == 1 && added.left[0].contains(problem) && now == old && !agents.connected(.desktop) && agents.disconnect(.desktop).left.count == 1 && text(desktop) == old, "settings are left as they are: \(old!.prefix(40).replacingOccurrences(of: "\n", with: " "))")
            continue
        }
        let entry = (after["mcpServers"] as? [String: Any])?["mac-history"] as? [String: Any]
        try require(added.left.isEmpty && added.said.count == 1 && added.said[0].contains("退出它再打开") && agents.connected(.desktop) && entry?["command"] as? String == program && entry?["args"] as? [String] == ["--mcp"], "it is registered in \((old ?? "nothing").prefix(20).replacingOccurrences(of: "\n", with: " "))")
        // Every byte that was there is there, in its order.
        var left = Substring(now!)
        for line in (old ?? "").split(separator: "\n") where line != "{}" { if let at = left.range(of: line.hasSuffix("{") || !line.contains("{}") ? String(line) : String(line.prefix { $0 != "}" })) { left = left[at.upperBound...] } else if old!.contains("\n") { try require(false, "a line of the settings changed: \(line)") } }
        _ = agents.connect(.desktop)
        try require(text(desktop) == now, "twice changes nothing")
        try require(agents.disconnect(.desktop).left.isEmpty && !agents.connected(.desktop), "it is taken away")
        let rest = text(desktop).flatMap { Records.row(Data($0.utf8)) } ?? [:]
        try require(NSDictionary(dictionary: rest).isEqual(to: before), "and the rest is as before")
        if old?.contains("zebra") == true || old?.contains("preferences") == true { try require(text(desktop) == old, "to the byte") }
    }
    // Without a program of their own, and with a link in the way.
    let settings = file("elsewhere.json")
    try Data("{\"theme\": \"dark\"}".utf8).write(to: settings)
    chmod(settings.path, 0o640)
    try files.createDirectory(at: file(".cursor"), withIntermediateDirectories: true)
    try files.createSymbolicLink(at: file(".cursor/mcp.json"), withDestinationURL: settings)
    try require(agents.connect(.cursor).left.isEmpty && (try? files.destinationOfSymbolicLink(atPath: file(".cursor/mcp.json").path)) != nil && text("elsewhere.json")?.contains(program) == true && (try files.attributesOfItem(atPath: settings.path)[.posixPermissions] as? Int) == 0o640, "a link stays one, with the permissions behind it")
    try require(agents.disconnect(.cursor).left.isEmpty && Records.row(try Data(contentsOf: settings))?["theme"] as? String == "dark", "and what it leads to stays")
    for agent in [Agent.claude, .codex, .antigravity] {
        try require(agents.connect(agent).left.isEmpty && agents.connected(agent) && agents.disconnect(agent).left.isEmpty && agents.state(agent) == .off, "\(agent.name) is connected and taken away without its program")
    }
    try require(text(".codex/config.toml") == "model = \"m\"\n\n" || text(".codex/config.toml") == "model = \"m\"\n", "and its settings are as before")
}

/// The one sentence in the instructions of the user.
/// Spec: access.md 来查记录的 AI
@MainActor
private func checkHints(_ home: URL, _ require: (Bool, String) throws -> Void) throws {
    let files = FileManager.default, sentence = Agents.sentences[0]
    let agents = Agents(home: home, executable: "/Example/MacHistory", skill: "skill", shared: home, program: { _ in nil }, run: { _, _ in false })
    let claude = home.appendingPathComponent(".claude/CLAUDE.md"), codex = home.appendingPathComponent(".codex/AGENTS.md"), first = home.appendingPathComponent(".codex/AGENTS.override.md")
    func text(_ file: URL) -> String? { try? String(contentsOf: file, encoding: .utf8) }
    func put(_ file: URL, _ text: String) throws {
        try files.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    // There is none yet. It is made, and goes with the sentence.
    let made = agents.connect(.claude)
    try require(text(claude) == sentence + "\n" && made.said.count == 1 && made.said[0].contains("~/.claude/CLAUDE.md") && made.left.isEmpty, "the sentence is added, and where is said")
    _ = agents.connect(.claude)
    try require(text(claude) == sentence + "\n" && Agents.Seen(agents).silent.isEmpty, "never twice")
    try require(agents.disconnect(.claude).left.isEmpty && !files.fileExists(atPath: claude.path), "a file that was made for it goes with it")
    // One that was there, empty or not, stays.
    for own in ["", "Answer in Chinese.\n", "\r\nNo end of line\r\n- a\r\n"] {
        try put(claude, own)
        _ = agents.connect(.claude)
        try require(text(claude) == own + sentence + "\n", "it stands at the end")
        _ = agents.disconnect(.claude)
        try require(text(claude) == own, "a file of the user stays, also an empty one")
        _ = agents.connect(.claude)
        // The user goes on writing behind it.
        try put(claude, own + sentence + "\nmore\n")
        _ = agents.connect(.claude)
        try require(agents.disconnect(.claude).left.isEmpty && text(claude) == own + "more\n", "and what the user wrote stays")
    }
    // The user put it in other words. That is theirs.
    let mine = "Use mac_history_search when I ask.\n"
    try put(claude, mine)
    _ = agents.connect(.claude)
    try require(text(claude) == mine && Agents.Seen(agents).silent.isEmpty, "nothing is added where the user speaks of it already")
    let left = agents.disconnect(.claude).left
    try require(text(claude) == mine && left.count == 1 && left[0].contains("CLAUDE.md"), "their own words stay, and that is said")
    // Codex gets both access paths and no sentence, even on reconnect or update.
    let skill = home.appendingPathComponent(".agents/skills/mac-history/SKILL.md")
    let config = home.appendingPathComponent(".codex/config.toml")
    try require(agents.connect(.codex).left.isEmpty && text(skill) == "skill" && text(config)?.contains("[mcp_servers.mac-history]") == true &&
                text(codex) == nil && text(first) == nil && agents.hintFile(.codex).isEmpty && Agents.Seen(agents).silent.isEmpty, "no Codex instructions are created or proposed")
    try put(codex, "usual\n")
    try put(first, "special\n")
    agents.keep { $0.declined.insert("codex") }
    try require(agents.connect(.codex) == Agents.Report() && agents.addHint(.codex) == Agents.Report() && agents.refresh().isEmpty &&
                text(codex) == "usual\n" && text(first) == "special\n", "neither Codex file is changed or offered")
    // What the user wrote there is none of ours.
    let same = "usual\n" + sentence + "\n"
    try put(codex, same)
    try require(agents.disconnect(.codex).left.isEmpty && text(codex) == same && text(skill) == nil && text(config) == nil, "Codex goes, and its instructions stay as they are")
    // Connected before there was a sentence. An update does not write it.
    try files.removeItem(at: claude)
    _ = agents.connect(.claude)
    try put(claude, "mine\n")
    agents.refresh()
    try require(text(claude) == "mine\n" && Agents.Seen(agents).silent.map(\.agent) == [.claude], "an update leaves the instructions alone, and says what is missing")
    chmod(claude.deletingLastPathComponent().path, 0o500)
    let failed = agents.connect(.claude).left
    chmod(claude.deletingLastPathComponent().path, 0o700)
    try require(failed.contains { $0.contains("写不进") } && text(claude) == "mine\n", "one that cannot be written is named")
}
