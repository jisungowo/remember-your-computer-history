import Foundation

/// `--check-session install`. The real signing, copying and exchanging, in a
/// home with a keychain of its own. Stand-ins take the part of the recorder,
/// as processes of their own. Nothing here reaches the installed app, the
/// login keychain or the launch agents.
/// Mechanism: runs the groups below, which name their own.
@MainActor
func checkInstall(in parent: URL) throws {
    var failed = false
    for (name, check) in installs {
        let problems: [String]
        do { problems = try check(parent.appendingPathComponent(String(UUID().uuidString.prefix(8)))) } catch { problems = [(error as? InstallProblem)?.text ?? "\(error)"] }
        print(problems.isEmpty ? "PASS \(name)" : "FAIL \(name): \(problems.joined(separator: "; "))")
        failed = failed || !problems.isEmpty
    }
    if failed { throw PrivateFile.invalid }
}

@MainActor
private let installs: [(String, @MainActor (URL) throws -> [String])] = [
    ("the identity is made once and never replaced", identity),
    ("only a whole build of this Mac takes the place of an older one", candidates),
    ("an update leaves everything as it was, and a failed one the version before", updates),
    ("old versions do not pile up, and nothing of anybody else goes", leftovers),
    ("only the app itself counts as running", running),
    ("the script runs nothing that it has not looked at", script),
    ("an installation connects only who was chosen, and an update nobody", choosing),
    ("taken away, nothing stays but the records, unless they go as well", uninstalled)
]

/// A home for the checks, with an unlocked keychain that asks nobody.
/// Helper
@MainActor
private final class Home {
    let place: InstallPlace
    var signing: Signing { Signing(place: place) }
    private(set) var said = [String]()

    init(_ folder: URL) throws {
        guard let place = InstallPlace(synthetic: folder.path) else { throw InstallProblem("not a folder for checks") }
        self.place = place
        for url in [place.apps, place.updates, place.records, place.keychain.deletingLastPathComponent(), folder.appendingPathComponent("Library/Preferences")] { try place.folder(url) }
        guard Tool.run("/usr/bin/security", ["create-keychain", "-p", "check", place.keychain.path], place.environment).status == 0 else { throw InstallProblem("no keychain") }
    }

    func identity() throws -> String {
        let name = try signing.identity(create: true)
        _ = Tool.run("/usr/bin/security", ["set-key-partition-list", "-S", "apple-tool:,apple:", "-s", "-k", "check", place.keychain.path], place.environment)
        return name
    }

    /// This very program as an app, signed here.
    func app(_ build: Int, signed: Bool = true) throws -> URL {
        let app = place.home.appendingPathComponent("Build \(build) \(UUID().uuidString.prefix(4)).app"), program = InstallPlace.program(app)
        try FileManager.default.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: Bundle.main.executableURL!, to: program)
        // The source-built candidate must work after the release build tree is gone.
        let resources = app.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Agent")
        for name in ["Summarizer", "WorkItems", "SuggestionDecision", "Everywhere"] {
            let file = name + ".md"
            let from = Bundle.main.bundleURL.pathExtension == "app"
                ? Bundle.main.bundleURL.appendingPathComponent("Contents/Resources").appendingPathComponent(file)
                : source.appendingPathComponent(file)
            try FileManager.default.copyItem(at: from, to: resources.appendingPathComponent(file))
        }
        let info: [String: Any] = ["CFBundleIdentifier": Signing.bundle, "CFBundleExecutable": "MacHistory", "CFBundleShortVersionString": "1.\(build).0", "CFBundleVersion": String(build), "LSUIElement": true]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
        if signed { try signing.sign(app) }
        return app
    }

    func installer() -> Installer {
        var installer = Installer(place, open: StandIn.open(place))
        installer.say = { [unowned self] in said.append($0) }
        installer.patience = 3
        return installer
    }
    func tell(_ name: String, _ text: String) throws { try Data(text.utf8).write(to: place.home.appendingPathComponent(name)) }

    /// The stand-ins of this home.
    func open() -> Set<Int32> {
        Set(Installer.processes().filter { $0.value.program == Installer.plain(InstallPlace.program(place.app).path) }.keys)
    }
    func end() {
        for pid in open() { kill(pid, SIGTERM) }
        for _ in 0..<100 { if open().isEmpty { break }; usleep(20_000) }
    }
    var build: Int? { try? installer().version(place.app).build }
}

/// Spec: runtime.md 安装, 权限
@MainActor
private func identity(_ folder: URL) throws -> [String] {
    var problems = [String]()
    let home = try Home(folder), signing = home.signing
    if (try? signing.identity(create: false)) != nil { problems.append("there is an identity from the start") }
    let name = try home.identity()
    if try name.count != 40 || signing.identity(create: true) != name { problems.append("it is made again") }
    // The key is in the keychain alone.
    let every = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
    if every.contains(where: { (try? Data(contentsOf: $0))?.range(of: Data("PRIVATE KEY".utf8)) != nil }) { problems.append("the key is in a file") }
    if (try PrivateFile.read(signing.pin)).isEmpty { problems.append("the certificate is not kept") }
    let app = try home.app(1), rule = try signing.requirement(app)
    if !rule.contains("identifier \"local.machistory.app\"") || !rule.contains("certificate leaf = H\"\(name.lowercased())\"") { problems.append("macOS would remember \(rule)") }
    // Somebody lost the file, or has another one.
    let kept = try Data(contentsOf: signing.pin)
    try FileManager.default.removeItem(at: signing.pin)
    if (try? signing.identity(create: true)) != nil { problems.append("a second one is made beside the first") }
    let there = Tool.run("/usr/bin/security", ["find-certificate", "-a", "-c", Signing.label, "-p", home.place.keychain.path], home.place.environment).text
    if there.components(separatedBy: "BEGIN CERTIFICATE").count != 2 { problems.append("the keychain holds another one now") }
    if (try? signing.verify(app)) != nil { problems.append("without the certificate every build is taken") }
    try PrivateFile.create(Data("another".utf8), at: signing.pin)
    if (try? signing.identity(create: true)) != nil { problems.append("another certificate is taken") }
    try PrivateFile.replace(signing.pin, with: kept)
    if (try? signing.identity(create: true)) != name { problems.append("it does not come back") }
    // As a copy from a backup usually is, and as nobody should leave it.
    chmod(signing.pin.path, 0o644)
    if (try? signing.identity(create: true)) != name || (try? signing.verify(app)) == nil { problems.append("a certificate that others can read is refused") }
    chmod(signing.pin.path, 0o666)
    do { _ = try signing.identity(create: true); problems.append("one that others can write is taken") } catch { if (error as? InstallProblem)?.text.contains("权限") != true { problems.append("the reason is \(error)") } }
    // Two installations at the same time.
    let twins = try Home(folder.appendingPathComponent("Twins")), both = try (0..<2).map { _ in
        let process = Process()
        process.executableURL = Bundle.main.executableURL
        process.arguments = ["--sign", "--in", twins.place.home.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        return process
    }
    for process in both { process.waitUntilExit() }
    let made = Tool.run("/usr/bin/security", ["find-certificate", "-a", "-c", Signing.label, "-p", twins.place.keychain.path], twins.place.environment).text
    if both.contains(where: { $0.terminationStatus != 0 }) || made.components(separatedBy: "BEGIN CERTIFICATE").count != 2 || (try? twins.signing.identity(create: false)) == nil { problems.append("two at once leave \(made.components(separatedBy: "BEGIN CERTIFICATE").count - 1) certificates") }
    return problems
}

/// Spec: runtime.md 承诺和目标, 安装, 更新
@MainActor
private func candidates(_ folder: URL) throws -> [String] {
    var problems = [String]()
    let home = try Home(folder.appendingPathComponent("Own")), other = try Home(folder.appendingPathComponent("Other")), installer = home.installer()
    _ = try home.identity()
    _ = try other.identity()
    let marker = home.place.records.appendingPathComponent("records")
    try Data("not touched".utf8).write(to: marker)
    func refused(_ name: String, _ app: URL, build: Int? = 2) {
        if (try? installer.publish(app, only: true)) != nil { problems.append("\(name) is installed") }
        if home.build != build { problems.append("after \(name) there is \(home.build ?? 0)") }
        if build != nil, (try? home.signing.verify(home.place.app)) == nil { problems.append("after \(name) the app is not whole") }
        if (try? FileManager.default.contentsOfDirectory(atPath: home.place.apps.path).filter { $0.hasPrefix(".ch-swap") }) != [] { problems.append("\(name) leaves a copy") }
    }
    refused("one without a signature", try home.app(1, signed: false), build: nil)
    let broken = try home.app(1)
    try Data("more".utf8).write(to: broken.appendingPathComponent("Contents/more"))
    refused("a first one that was changed", broken, build: nil)
    let base = home.place.base
    if FirstLaunch.pending(in: base) { problems.append("a rejected build asks for setup") }
    let agents = Agents(home: home.place.home, executable: InstallPlace.program(home.place.app).path, skill: "skill", shared: home.place.home, program: { _ in nil }, run: { _, _ in false })
    var failing = installer, opened = false
    failing.assistants = { agents }
    failing.open = { _, _ in
        opened = true
        if !FirstLaunch.pending(in: base) || !agents.kept.chosen || !agents.connected(.codex) { problems.append("the first window opens before the explicit choice") }
        return false
    }
    if (try? failing.publish(home.app(2), wanted: [.codex])) != nil || !opened || FirstLaunch.pending(in: base) || agents.kept.chosen || agents.connected(.codex) { problems.append("a failed first launch leaves its choices") }
    if try !installer.publish(home.app(2), only: true) || home.build != 2 { problems.append("the first is not installed") }
    if !FirstLaunch.pending(in: base) { problems.append("install-only loses the first window") }
    refused("the same build", try home.app(2))
    refused("an older build", try home.app(1))
    refused("one of another Mac", try other.app(3))
    let changed = try home.app(3)
    try Data("more".utf8).write(to: changed.appendingPathComponent("Contents/Info.plist.more"))
    refused("one that was changed", changed)
    let link = folder.appendingPathComponent("Link.app")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: try home.app(3))
    refused("a link", link)
    if try installer.publish(home.app(3), only: true) || home.build != 3 { problems.append("a newer one is not installed") }
    if !FirstLaunch.pending(in: base) || !FirstLaunch.finish(in: base) || FirstLaunch.pending(in: base) || !FirstLaunch.finish(in: base) { problems.append("an update loses unfinished setup or finishing twice fails") }
    // Not over an app that somebody changed either.
    try Data("more".utf8).write(to: home.place.app.appendingPathComponent("Contents/more"))
    if (try? installer.publish(home.app(4), only: true)) != nil { problems.append("a changed app is replaced without a word") }
    if try Data(contentsOf: marker) != Data("not touched".utf8) || !home.open().isEmpty { problems.append("something else was touched or opened") }
    return problems
}

/// Spec: runtime.md 承诺和目标, 更新
/// Spec: product.md 承诺和目标
@MainActor
private func updates(_ folder: URL) throws -> [String] {
    var problems = [String]()
    let home = try Home(folder)
    _ = try home.identity()
    let old = try home.app(1), new = try home.app(2), place = home.place
    defer { home.end() }
    /// Which version is there afterwards, which one is open, and what it does.
    typealias Scenario = (name: String, state: String?, behaviour: String, done: Bool, build: Int, open: Bool, same: Bool)
    let cases: [Scenario] = [
        ("recording", "running", "", true, 2, true, false), ("paused", "paused", "", true, 2, true, false), ("open without recording", "idle", "", true, 2, true, false),
        ("closed", nil, "", true, 2, false, false),
        ("the new one refuses", "running", "refuses", false, 1, true, true), ("the one before does not quit", "running", "sees it stay", false, 1, true, true), ("nor without a recording", "idle", "sees it stay", false, 1, true, true), ("the new one dies", "running", "dies", false, 1, true, false),
        ("the new one dies, from a pause", "paused", "dies", false, 1, true, false), ("the new one hangs", "running", "hangs", false, 1, true, false),
        ("it hangs without a recording", "idle", "hangs", false, 1, true, false), ("somebody interrupts it", "running", "interrupted", false, 1, true, false),
        ("the new one hangs, from a pause", "paused", "hangs", false, 1, true, false), ("the new one answers oddly", "running", "says something else", false, 1, true, false),
        ("the new one answers oddly, from a pause", "paused", "says something else", false, 1, true, false), ("it forgets the pause", "paused", "forgets the pause", false, 1, true, false)
    ]
    // A move may still be pending if a writer held the folder. The two
    // versions must agree where records are, even if the new one dies.
    let pending: [Scenario] = [
        ("take over existing records", "running", "", true, 2, true, false),
        ("restore paused records after a failed handover", "paused", "dies", false, 1, true, false)
    ]
    let current = place.base.appendingPathComponent(DataFolder.name + "/Records")
    let previous = place.base.appendingPathComponent("Records")
    for (test, moving) in cases.map({ ($0, false) }) + pending.map({ ($0, true) }) {
        home.end()
        let records = moving ? previous : current
        for url in [place.app, current, previous, place.updates] { try? FileManager.default.removeItem(at: url) }
        for url in [records, place.updates] { try place.folder(url) }
        let sessionFolder = records.appendingPathComponent(UUID().uuidString)
        let events = try segment(sessionFolder, "2026-01-01T00-00-00Z").appendingPathComponent("events.jsonl")
        let saved = try Data(contentsOf: events)
        try home.tell("state", test.state ?? "running")
        try home.tell("ended", "")
        try home.tell("moved", "")
        try home.tell("behaviour", test.behaviour == "interrupted" ? "hangs" : test.behaviour)
        var installer = home.installer()
        guard let first = try? installer.publish(old, only: test.state == nil), first, test.state == nil || home.open().count == 1 else { problems.append("\(test.name): the first installation does not open it"); continue }
        if !FirstLaunch.pending(in: place.base) || !FirstLaunch.finish(in: place.base) { problems.append("\(test.name): could not finish setup") }
        for _ in 0..<50 where test.state == "running" || test.state == "paused" { if try installer.writer() != nil { break }; usleep(50_000) }
        let before = home.open(), session = try installer.writer()?.run
        if test.behaviour == "interrupted" {
            let open = installer.open
            installer.open = { arguments, quietly in
                let opened = open(arguments, quietly)
                // Once the version before has gone, which is the worst moment.
                for _ in 0..<250 { if quietly || home.open().isDisjoint(with: before) { break }; usleep(20_000) }
                if !quietly { Installer.interrupted = true }
                return opened
            }
        }
        // Somebody else's, which only mention the program, or run it for another purpose.
        let program = InstallPlace.program(place.app).path, others = [("/bin/sh", ["-c", "sleep 60; :", "x", program, "--background"]), (program, ["--query", "--in", place.home.path, "find"])].map { path, arguments in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardInput = Pipe()
            process.standardOutput = FileHandle.nullDevice
            return process
        }
        defer { for process in others where process.isRunning { process.terminate() } }
        // One is there before, and one comes while the update is under way.
        try others[1].run()
        let opening = installer.open
        installer.open = { arguments, quietly in
            if !others[0].isRunning { try? others[0].run() }
            return opening(arguments, quietly)
        }
        if test.state == nil { try others[0].run() }
        // The keeper is away for as long as the versions change, and comes back once, for the one that stays.
        var kept = [Int?]()
        installer.rest = { [unowned home] in kept.append(home.build); return { kept.append(home.build) } }
        var done = false, why = ""
        do { _ = try installer.publish(new); done = true } catch { why = (error as? InstallProblem)?.text ?? "" }
        if (test.behaviour == "sees it stay") != why.contains("原来的版本没有退出") { problems.append("\(test.name): it says \(why)") }
        if FirstLaunch.pending(in: place.base) { problems.append("an existing installation gets asked again") }
        if kept != [1, test.build] { problems.append("\(test.name): the keeper goes and comes with \(kept)") }
        Installer.interrupted = false
        if others.contains(where: { !$0.isRunning }) && !(test.same && !others[0].isRunning && others[1].isRunning) { problems.append("\(test.name): a process of somebody else ended") }
        if ["hangs", "interrupted"].contains(test.behaviour), (try? String(contentsOf: place.home.appendingPathComponent("ended"), encoding: .utf8)) != "2" { problems.append("\(test.name): its files went from under it") }
        let remains = try FileManager.default.contentsOfDirectory(atPath: place.apps.path).filter { $0 != place.app.lastPathComponent }
        if !remains.isEmpty { problems.append("\(test.name): \(remains) is left") }
        for _ in 0..<50 where test.state != nil && test.state != "idle" { if try installer.writer() != nil { break }; usleep(50_000) }
        let after = home.open(), writer = try installer.writer()
        let expected = moving && !test.done ? previous : current
        let other = expected == previous ? current : previous
        let file = expected.appendingPathComponent(sessionFolder.lastPathComponent + "/segments/2026-01-01T00-00-00Z/events.jsonl")
        let moved = try String(contentsOf: place.home.appendingPathComponent("moved"), encoding: .utf8)
        if moved != (moving ? "2" : "") || place.records.path != expected.path ||
            FileManager.default.fileExists(atPath: other.path) || (try? Data(contentsOf: file)) != saved {
            problems.append("\(test.name): an existing segment changed, went missing or ended up in the wrong folder")
        }
        if done != test.done || home.build != test.build || (try? home.signing.verify(place.app)) == nil { problems.append("\(test.name): done \(done), build \(home.build ?? 0)") }
        if after.count != (test.open ? 1 : 0) || test.same != (after == before && test.open) { problems.append("\(test.name): open before \(before), after \(after)") }
        let state = test.state == "idle" ? nil : test.state
        if writer?.state != state || (writer != nil && writer?.build != test.build) { problems.append("\(test.name): it is \(writer?.state ?? "not recording") with \(writer?.build ?? 0)") }
        if test.done, session != nil, writer?.previous != session { problems.append("\(test.name): the session before is not named") }
    }
    return problems
}

/// Spec: product.md 承诺和目标
/// Mechanism: what the installer keeps and deletes of its own.
@MainActor
private func leftovers(_ folder: URL) throws -> [String] {
    var problems = [String]()
    let home = try Home(folder), installer = home.installer(), place = home.place, files = FileManager.default
    _ = try home.identity()
    // From earlier updates, a broken one, and something of the user.
    try place.folder(place.updates.appendingPathComponent(UUID().uuidString + "/Previous.app"))
    try Data("{}".utf8).write(to: place.updates.appendingPathComponent(UUID().uuidString + ".json"))
    try place.folder(place.apps.appendingPathComponent(".ch-swap-\(UUID().uuidString).app"))
    try Data("mine".utf8).write(to: place.updates.appendingPathComponent("notes.txt"))
    try place.folder(place.apps.appendingPathComponent("Other.app"))
    let shared = UUID().uuidString, foreign = place.apps.appendingPathComponent(".ch-swap-\(UUID().uuidString).app")
    try place.folder(place.updates.appendingPathComponent(shared + "/Previous.app"))
    try Data("mine".utf8).write(to: place.updates.appendingPathComponent(shared + "/mine.txt"))
    try place.folder(foreign.appendingPathComponent("Contents"))
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "example.other"], format: .xml, options: 0).write(to: foreign.appendingPathComponent("Contents/Info.plist"))
    for build in 1...4 { _ = try installer.publish(home.app(build), only: true) }
    let left = try files.contentsOfDirectory(atPath: place.updates.path), steps = left.filter { UUID(uuidString: $0) != nil && $0 != shared }
    if Set(left) != Set(steps + ["notes.txt", shared]) || steps.count != 1 { problems.append("in the updates: \(left)") }
    if (try? files.contentsOfDirectory(atPath: place.updates.appendingPathComponent(shared).path)) != ["mine.txt"] { problems.append("a file of the user went with an old version") }
    let previous = place.updates.appendingPathComponent((steps.first ?? "") + "/Previous.app")
    if try installer.version(previous).build != 3 || (try? home.signing.verify(previous)) == nil { problems.append("the version before is not kept") }
    if try Set(files.contentsOfDirectory(atPath: place.apps.path)) != ["Mac History.app", "Other.app", foreign.lastPathComponent] { problems.append("in the applications: \(try files.contentsOfDirectory(atPath: place.apps.path))") }
    // The version before cannot be put there. The older one stays then.
    chflags(place.updates.path, UInt32(UF_IMMUTABLE))
    _ = try? installer.publish(home.app(5), only: true)
    chflags(place.updates.path, 0)
    if try home.build != 5 || (try? installer.version(previous).build) != 3 || (files.contentsOfDirectory(atPath: place.apps.path)).count != 3 { problems.append("the last version before goes although no other took its place") }
    return problems
}

/// Mechanism: how the installer reads the list of processes.
@MainActor
private func running(_ folder: URL) throws -> [String] {
    let path = "/Home/me/Applications/Mac History.app/Contents/MacOS/MacHistory", copy = "/Home/me/My Copy.app/Contents/MacOS/MacHistory"
    let programs = "  1   501 \(path)\n 22   501 \(path)\n333   501 \(path)\n  4   501 \(path)\n  5   501 \(path)\n  6   501 \(path)\n  7   501 /bin/cat\n  8   501 /bin/sh\n  9   502 \(path)\n 10   501 \(copy)\n 11   501 \(path)\n"
    let arguments = "  1 \(path)\n 22 \(path) --background\n333 \(path) --continue-update 1 2 A B\n  4 \(path) --mcp\n  5 \(path) --query find --text MacHistory\n  6 \(path) --ensure\n  7 /bin/cat \(path)\n  8 /bin/sh -c ls \(path) xx\n  9 \(path)\n 10 \(copy) --background\n"
    let found = Installer.processes(programs, arguments, user: 501)
    let wanted: [Int32: Installer.Running] = [1: .init(program: path, arguments: []), 22: .init(program: path, arguments: ["--background"]), 333: .init(program: path, arguments: ["--continue-update", "1", "2", "A", "B"]), 10: .init(program: copy, arguments: ["--background"])]
    return found == wanted ? [] : ["\(found)"]
}

/// `install.sh` itself, as far as it goes without building.
/// Spec: runtime.md 承诺和目标, 安装, 更新
@MainActor
private func script(_ folder: URL) throws -> [String] {
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    guard let build = (NSDictionary(contentsOf: source.appendingPathComponent("App/Info.plist"))?["CFBundleVersion"] as? String).flatMap(Int.init), FileManager.default.fileExists(atPath: source.path + "/install.sh") else {
        // The source is not where this was built from any more.
        return []
    }
    var problems = [String]()
    let home = try Home(folder), place = home.place, files = FileManager.default, ran = place.home.appendingPathComponent("ran")
    _ = try home.identity()
    func run(_ arguments: [String] = []) -> Tool.Result {
        Tool.run("/bin/bash", [source.path + "/install.sh"] + arguments, ProcessInfo.processInfo.environment.merging(["CH_CHECK_HOME": place.home.path]) { _, new in new }, limit: 60)
    }
    /// An app that leaves a trace if it is run.
    func trap(_ at: URL, _ number: String) throws {
        let program = InstallPlace.program(at)
        try files.createDirectory(at: program.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\ntouch '\(ran.path)'\n".utf8).write(to: program)
        chmod(program.path, 0o755)
        try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": Signing.bundle, "CFBundleExecutable": "MacHistory", "CFBundleShortVersionString": "1.0.0", "CFBundleVersion": number], format: .xml, options: 0).write(to: at.appendingPathComponent("Contents/Info.plist"))
    }
    func refused(_ name: String, _ word: String) {
        let result = run()
        if result.status == 0 || !result.errors.contains(word) || files.fileExists(atPath: ran.path) { problems.append("\(name): \(result.status) \(result.errors.suffix(200))\(files.fileExists(atPath: ran.path) ? ", and it ran" : "")") }
        try? files.removeItem(at: ran)
        try? files.removeItem(at: place.app)
    }
    try trap(place.app, String(build))
    refused("one without a signature", "签名")
    let aside = place.home.appendingPathComponent("Aside.app")
    try trap(aside, String(build))
    try files.createSymbolicLink(at: place.app, withDestinationURL: aside)
    refused("a link", "签名")
    let other = try Home(folder.appendingPathComponent("Other"))
    _ = try other.identity()
    try files.copyItem(at: other.app(build), to: place.app)
    refused("one of another Mac", "签名")
    let changed = try home.app(build)
    try Data("more".utf8).write(to: changed.appendingPathComponent("Contents/more"))
    try files.copyItem(at: changed, to: place.app)
    refused("one that was changed", "签名")
    try trap(place.app, "1.2")
    try home.signing.sign(place.app)
    refused("a build that is no number", "构建号")
    try files.copyItem(at: home.app(build + 1), to: place.app)
    refused("a newer one", "更新的版本")
    // The same one, whole and from here, is run and changes nothing.
    try files.copyItem(at: home.app(build), to: place.app)
    let same = run()
    if same.status != 0 || !same.text.contains("没有改动") { problems.append("the same version: \(same.status) \(same.text)\(same.errors)") }
    for wrong in [["--agents"], ["--agents", "claude-code,none"], ["--agents", ""], ["--agents", "claude-code,"], ["--agents", "x"]] where run(wrong).status == 0 { problems.append("\(wrong) is taken") }
    if run(["--agents", "none"]).status != 0 { problems.append("nobody cannot be chosen") }
    return problems
}

/// Spec: access.md 来查记录的 AI
/// Spec: runtime.md 安装, 更新, 卸载
@MainActor
private func choosing(_ folder: URL) throws -> [String] {
    var problems = [String]()
    let files = FileManager.default
    func home(_ name: String) throws -> (Agents, URL) {
        let home = folder.appendingPathComponent(name)
        for app in ["Claude", "Cursor", "Visual Studio Code"] { try exampleAssistant(home.appendingPathComponent("Applications/\(app).app")) }
        try files.createDirectory(at: home.appendingPathComponent(".codex"), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: home.appendingPathComponent(".claude.json"))
        return (Agents(home: home, executable: "/Example/MacHistory", skill: "skill", shared: home, program: { _ in nil }, run: { _, _ in false }), home)
    }
    // Claude Code, Codex, the Claude app and Cursor, in this order.
    let all: [Agent] = [.claude, .codex, .desktop, .cursor]
    let cases: [(name: String, first: Bool, wanted: [Agent]?, connected: [Agent])] = [
        ("choose in window", true, nil, []), ("given", true, [.codex], [.codex]), ("none given", true, [], []),
        ("given all", true, all, all), ("an update", false, nil, []), ("one more with an update", false, [.cursor], [.cursor])
    ]
    for test in cases {
        let (agents, home) = try home(test.name)
        var said = [String]()
        if test.first { Installer.prepare(agents, wanted: test.wanted, say: { said.append($0) }) }
        else { Installer.update(agents, wanted: test.wanted, asks: true, say: { said.append($0) }, answer: { _ in problems.append("asked again"); return nil }) }
        let connected = Agent.allCases.filter(agents.connected)
        if connected != test.connected || agents.kept.chosen != (test.wanted != nil) { problems.append("\(test.name): \(connected)") }
        if test.first, test.wanted == nil {
            if said.count != 1 || !said[0].contains("应用里") || said[0].contains("--agents") { problems.append("another choice outside the window") }
            if Agents.proposal(agents.catalog, chosen: agents.kept.chosen, keeping: nil) != Set(all) { problems.append("the window cannot suggest the available assistants") }
            if files.fileExists(atPath: home.appendingPathComponent(".copilot").path) || files.fileExists(atPath: home.appendingPathComponent(".claude/CLAUDE.md").path) { problems.append("a registration without a choice") }
        }
        if test.name == "none given", Agents.proposal(agents.catalog, chosen: agents.kept.chosen, keeping: nil) != nil { problems.append("an explicit refusal is asked again") }
        if test.name == "given all", said.filter({ $0.contains("加了一句") }).count != 1 || !said.joined().contains(".claude/CLAUDE.md") || said.joined().contains(".codex/AGENTS") {
            problems.append("only Claude Code should get a sentence")
        }
    }
    // Connected before there was a sentence for the instructions of the user.
    for (typed, added) in [("y", true), ("", false), ("n", false)] {
        let (agents, place) = try home("Hint \(typed)"), file = place.appendingPathComponent(".claude/CLAUDE.md")
        _ = agents.connect(.claude)
        try Data("mine\n".utf8).write(to: file)
        var questions = 0
        func update(_ asks: Bool) { Installer.update(agents, wanted: nil, asks: asks, say: { _ in }, answer: { _ in questions += 1; return typed }) }
        update(false)
        if try String(contentsOf: file, encoding: .utf8) != "mine\n" { problems.append("an update writes into the instructions unasked") }
        update(true)
        update(true)
        if try String(contentsOf: file, encoding: .utf8).contains("mac-history") != added || questions != 1 { problems.append("\"\(typed)\" to the question, asked \(questions) times") }
    }
    // Thrown away and installed again: everybody is chosen anew.
    let (again, _) = try home("Again")
    for agent in all { _ = again.connect(agent) }
    let old = again.home.appendingPathComponent(".codex/AGENTS.md")
    Installer.update(again, wanted: nil, asks: true, say: { _ in }, answer: { _ in problems.append("an update asks something for Codex"); return "y" })
    if files.fileExists(atPath: old.path) { problems.append("an update writes into the instructions of Codex") }
    Installer.prepare(again, wanted: nil, say: { _ in })
    if Agent.allCases.contains(where: again.connected) || again.kept.chosen { problems.append("what was connected before counts as a choice") }
    return problems
}

/// Spec: runtime.md 卸载, 承诺和目标
/// Spec: storage.md 删除
@MainActor
private func uninstalled(_ folder: URL) throws -> [String] {
    var problems = [String]()
    let home = try Home(folder), place = home.place, files = FileManager.default
    _ = try home.identity()
    func prepare() throws -> Agents {
        try? files.removeItem(at: place.app)
        _ = try home.installer().publish(home.app(1), only: true)
        _ = try home.installer().publish(home.app(2), only: true)
        try files.createDirectory(at: place.home.appendingPathComponent("Applications/Claude.app"), withIntermediateDirectories: true)
        try files.createDirectory(at: place.home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        try Data("mine\n".utf8).write(to: place.home.appendingPathComponent(".claude/CLAUDE.md"))
        try Data("{}".utf8).write(to: place.home.appendingPathComponent(".claude.json"))
        let agents = Agents(home: place.home, executable: InstallPlace.program(place.app).path, skill: "skill", shared: place.home, program: { _ in nil }, run: { _, _ in false })
        for agent in [Agent.claude, .desktop] { _ = agents.connect(agent) }
        try files.createDirectory(at: place.launchAgent.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: Resident.plist(InstallPlace.program(place.app).path), format: .xml, options: 0).write(to: place.launchAgent)
        try socket(place.base.appendingPathComponent("control.sock"))
        try Data("{}".utf8).write(to: place.updates.appendingPathComponent(UUID().uuidString + ".json"))
        // A session, a summary and settings that leave an application out and expire.
        let run = place.records.appendingPathComponent(UUID().uuidString), summaries = place.data.appendingPathComponent("Memory/resources")
        try place.folder(run.appendingPathComponent("segments"))
        try PrivateFile.create(JSONEncoder().encode(Live.Run(id: UUID(uuidString: run.lastPathComponent)!, started: at("00:00:00"), label: "", bundle: DailyScope.bundle, content: true, actions: true, mvp: true)), at: run.appendingPathComponent("run.json"))
        try PrivateFile.create(Data(#"{"kind":"clipboard.text","text":"kept","timestamp":"2026-01-01T00:00:01Z"}"#.utf8 + [10]), at: run.appendingPathComponent("clipboard.jsonl"))
        try DailyPreferences(apps: [], computer: false, clipboard: false, sites: DailySites(), everyApp: true, excludedApps: ["example.X"], keepDays: 30).save(place.records)
        try place.folder(summaries)
        // Statistics that are kept, and their rule.
        try StatisticsStore(folder: place.data.appendingPathComponent("Statistics")).put([.init(start: Limits.micros(at("00:00:00")), minutes: 3, state: .deleted)])
        try Statistics.set(AwayRule(minutes: 5), place.data.appendingPathComponent("Statistics"))
        // A request that was broken off.
        let request = place.data.appendingPathComponent("Memory/request/" + UUID().uuidString)
        try place.folder(request.appendingPathComponent("segments/2026-01-01T00-00-00Z"))
        for name in ["clipboard.jsonl", "segments/2026-01-01T00-00-00Z/events.jsonl"] { try PrivateFile.create(Data("{}\n".utf8), at: request.appendingPathComponent(name)) }
        try PrivateFile.replace(summaries.appendingPathComponent("2026-01-01T00-00-00-abcd-15min-memory-summary.md"), with: Data(note.utf8))
        return agents
    }
    func text(_ path: String) -> String { (try? String(contentsOf: place.home.appendingPathComponent(path), encoding: .utf8)) ?? "" }
    func socket(_ file: URL) throws {
        try? files.removeItem(at: file)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(file.path.utf8).prefix(103)) }
        guard withUnsafePointer(to: &address, { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }) == 0 else { throw PrivateFile.invalid }
    }
    let query = Query(root: place.records, summaries: place.data.appendingPathComponent("Memory/resources"))

    // It does not quit. Then nothing goes.
    // In a file of this home, not among the preferences of the user.
    let choices = UserDefaults(suiteName: place.home.appendingPathComponent("choices").path)!
    let writes = Summaries.stored(in: choices)
    writes.save(true)
    choices.set(try JSONEncoder().encode(SummaryWriter.claude), forKey: Summaries.writerKey)
    choices.set(["claude-code": "opus"], forKey: Summaries.modelsKey)
    choices.set("en", forKey: Summaries.languageKey)
    choices.set(try JSONEncoder().encode(SummaryWriter.codex), forKey: Summaries.backupKey)
    var agents = try prepare(), dropped = 0
    let prompts = [SavedPrompt(id: UUID(), text: "Private test prompt")]
    try SavedPrompt.save(prompts, in: place.data)
    choices.set(["ask", "summary"], forKey: "navigation.v1")
    choices.set("chinese", forKey: "ui.language")
    for key in DesktopOptions.keys.values where key.hasPrefix("clips.") || key == "desktop.hideMenuIcon" { choices.set(true, forKey: key) }
    if try Uninstaller(place: place, agents: agents, quit: { false }).run(withRecords: true) != nil || !files.fileExists(atPath: place.app.path) || text("Library/LaunchAgents/\(Resident.label).plist") == "" || !agents.connected(.claude) || query.answer("recent", [:])["matches"] as? Int != 1 { problems.append("something goes although the app is still open") }

    let uninstaller = Uninstaller(place: place, agents: agents, quit: { true }, forget: { Resident.forgetChoices(choices, all: $0) }, dropKeys: { dropped += 1; return true }), stock = uninstaller.records(), plan = uninstaller.plan(stock)
    if stock.prompts != 1 || !plan.contains("我的提示词") || !uninstaller.loss(stock).contains("界面偏好") || plan.contains(prompts[0].text) { problems.append("the uninstall plan misses or exposes personal prompts") }
    try SavedPrompt.save(prompts, in: place.data)
    if Uninstaller.code(stock) == Uninstaller.code(uninstaller.records()) { problems.append("an old approval deletes changed prompts") }
    if !["1 条", "1 份", "密钥", place.base.path, "Claude Code", "Claude 桌面 App"].allSatisfy(plan.contains) { problems.append("the user is told: \(plan)") }
    guard let kept = uninstaller.run(withRecords: false) else { return problems + ["it does not go"] }
    if FirstLaunch.pending(in: place.base) { problems.append("setup remains after uninstall") }
    if try SavedPrompt.load(in: place.data) != prompts || DesktopOptions.navigation(in: choices) != ["ask", "summary"] || !choices.bool(forKey: "clips.separate") { problems.append("keeping history loses personal prompts or preferences") }
    if !kept.left.isEmpty || !kept.said.joined().contains(place.base.path) || !kept.said.joined().contains(Signing.label) || !kept.gone || Uninstaller.told(kept).hasPrefix("已经卸载。") != true { problems.append("left: \(kept)") }
    if try files.contentsOfDirectory(atPath: place.apps.path).sorted() != ["Claude.app"] || files.fileExists(atPath: place.launchAgent.path) || files.fileExists(atPath: place.updates.path) || files.fileExists(atPath: place.base.path + "/control.sock") { problems.append("the app is not gone") }
    if Statistics.rule(query.statistics).minutes != 5 || StatisticsStore(folder: query.statistics).files.count != 1 { problems.append("the statistics went as well") }
    if writes.saved() || [Summaries.writerKey, Summaries.backupKey, Summaries.modelsKey].contains(where: { choices.object(forKey: $0) != nil }) || choices.string(forKey: Summaries.languageKey) != "en" || dropped != 1 { problems.append("who writes summaries, or a key, is still there") }
    if Agent.allCases.contains(where: { agents.state($0) != .off }) || text(".claude/CLAUDE.md") != "mine\n" || files.fileExists(atPath: place.home.path + "/.claude/skills/mac-history") || text(".claude.json").contains("mac-history") { problems.append("an AI still has something of it") }
    if try query.answer("recent", [:])["matches"] as? Int != 1 || query.answer("summaries", [:])["matches"] as? Int != 1 || !files.fileExists(atPath: Signing(place: place).pin.path) { problems.append("the records went as well") }

    // Installed again: the settings are as before, and what they would delete is asked about.
    _ = try home.installer().publish(home.app(3), only: true)
    if !FirstLaunch.pending(in: place.base) { problems.append("reinstalling with records skips setup") }
    if try SavedPrompt.load(in: place.data) != prompts { problems.append("reinstalling loses personal prompts") }
    let live = Live(parent: place.support)
    live.selectDaily()
    live.countsAtOnce = true
    live.expire()
    if try live.keepDays != 30 || !live.excludedApps.contains("example.X") || live.heldBack != 1 || query.answer("recent", [:])["matches"] as? Int != 1 { problems.append("after it is installed again: \(live.keepDays ?? 0) days, \(live.heldBack ?? 0) held back") }
    if (live.report["problems"] as? [String])?.contains(where: { $0.contains("30 days") }) != true { problems.append("an AI is not told what waits") }
    func ask(_ sent: String) -> String? {
        let reply = live.answer("update_settings", Data(sent.utf8)).whole
        if case .failed(let text) = reply { return text } else { return nil }
    }
    if ask(#"{"keepDays":30}"#)?.contains("1 are older") != true || live.heldBack != 1 { problems.append("they go without a word") }
    if ask(#"{"keepDays":30,"confirmed":true}"#) != nil { problems.append("the answer is not taken") }
    live.expire()
    if try live.heldBack != nil || query.answer("recent", [:])["matches"] as? Int != 0 { problems.append("they stay after the user agreed") }

    // With everything. A file of the user is no record.
    choices.set(false, forKey: "launchAtLogin")
    agents = try prepare()
    let mine = place.records.appendingPathComponent("mine.txt")
    try Data("mine".utf8).write(to: mine)
    guard let gone = Uninstaller(place: place, agents: agents, quit: { true }, forget: { Resident.forgetChoices(choices, all: $0) }, dropKeys: { false }).run(withRecords: true) else { return problems + ["it does not go the second time"] }
    if choices.string(forKey: Summaries.languageKey) != nil { problems.append("a setting outlives the records") }
    if files.fileExists(atPath: place.data.appendingPathComponent(SavedPrompt.filename).path) || DesktopOptions.keys.values.contains(where: { choices.object(forKey: $0) != nil }) { problems.append("removing history leaves personal prompts or desktop settings") }
    if try files.contentsOfDirectory(atPath: place.records.path) != ["mine.txt"] || files.fileExists(atPath: place.data.path + "/Memory") || files.fileExists(atPath: place.data.path + "/Statistics") || gone.left != ["钥匙串里的“\(Keys.label)”", mine.path] || !gone.gone || !Uninstaller.told(gone).hasPrefix("应用已经卸载，") { problems.append("with the records: \(gone), \((try? files.contentsOfDirectory(atPath: place.records.path)) ?? [])") }

    if choices.object(forKey: "launchAtLogin") != nil { problems.append("whether it opens at login outlives the settings") }

    // The data are not where they should be: then nothing goes, neither here nor behind a link.
    try? files.removeItem(at: mine)
    func contents(_ folder: URL) -> Set<String> { Set(files.enumerator(atPath: folder.path)?.compactMap { $0 as? String } ?? []) }
    let data = place.base.appendingPathComponent(DataFolder.name), elsewhere = place.home.appendingPathComponent("Elsewhere")
    for name in ["a link", "one of each", "somebody writes"] {
        agents = try prepare()
        var held: Int32 = -1
        switch name {
        case "a link":
            try files.moveItem(at: data, to: elsewhere)
            try files.createSymbolicLink(at: data, withDestinationURL: elsewhere)
        case "one of each":
            try files.createDirectory(at: place.base.appendingPathComponent("Records"), withIntermediateDirectories: false)
            try files.copyItem(at: data.appendingPathComponent("Memory"), to: place.base.appendingPathComponent("Memory"))
        default:
            for part in DataFolder.parts where files.fileExists(atPath: data.appendingPathComponent(part).path) { try files.moveItem(at: data.appendingPathComponent(part), to: place.base.appendingPathComponent(part)) }
            held = try PrivateFile.lock(place.base.appendingPathComponent("Records"))
        }
        let before = contents(place.base), behind = contents(elsewhere), stock = Uninstaller.stock(place)
        let one = Uninstaller(place: place, agents: agents, quit: { true }).run(withRecords: true)
        if one?.gone != false || one?.left.isEmpty != false || contents(place.base) != before || contents(elsewhere) != behind || !files.fileExists(atPath: place.app.path) || !files.fileExists(atPath: place.launchAgent.path) || !agents.connected(.claude) {
            problems.append("\(name): \(one.map { "\($0)" } ?? "nothing")")
        }
        if name != "somebody writes", stock.unread == 0 { problems.append("\(name): what cannot be told is not said") }
        if held >= 0 { close(held) }
        // As it was, for the next.
        if name == "a link" { try files.removeItem(at: data); try files.removeItem(at: elsewhere) } else {
            for part in DataFolder.parts { try? files.removeItem(at: place.base.appendingPathComponent(part)) }
        }
        try? files.removeItem(at: data)
    }

    // What has the name of something of ours and is something else stays, and nothing behind a link is touched.
    try? files.removeItem(at: mine)
    agents = try prepare()
    let outside = place.home.appendingPathComponent("Outside"), memory = place.data.appendingPathComponent("Memory")
    try? files.removeItem(at: outside)
    try files.moveItem(at: memory, to: outside)
    try Data("2026".utf8).write(to: outside.appendingPathComponent("since"))
    try files.createSymbolicLink(at: memory, withDestinationURL: outside)
    let sock = place.base.appendingPathComponent("control.sock"), old = place.updates.appendingPathComponent(UUID().uuidString + "/Previous.app")
    try files.removeItem(at: sock)
    try Data("mine".utf8).write(to: sock)
    try files.createDirectory(at: old, withIntermediateDirectories: true)
    try Data("mine".utf8).write(to: old.appendingPathComponent("mine.txt"))
    try PropertyListSerialization.data(fromPropertyList: ["Label": Resident.label, "ProgramArguments": ["/bin/echo"]], format: .xml, options: 0).write(to: place.launchAgent)
    // An assistant of which only the sentence is left.
    try files.removeItem(at: place.home.appendingPathComponent(".claude/skills/mac-history"))
    try Data("{}".utf8).write(to: place.home.appendingPathComponent(".claude.json"))
    guard let odd = Uninstaller(place: place, agents: agents, quit: { true }, registered: { true }).run(withRecords: true) else { return problems + ["it does not go the third time"] }
    let stays = [memory.path, sock.path, old.path, place.launchAgent.path]
    if try !stays.allSatisfy({ path in odd.left.filter { $0 == path }.count == 1 && files.fileExists(atPath: path) }) || odd.left.count != 5 || files.contentsOfDirectory(atPath: outside.path).sorted() != ["request", "resources", "since"] || files.contentsOfDirectory(atPath: outside.path + "/resources").count != 1 || !odd.gone { problems.append("something of somebody else goes, or is not named: \(odd.left)") }
    if text(".claude/CLAUDE.md") != "mine\n" { problems.append("the sentence outlives what it speaks of") }
    for path in stays { try files.removeItem(atPath: path) }

    // An app that cannot be taken away is not said to be gone.
    agents = try prepare()
    chmod(place.apps.path, 0o500)
    let stuck = Uninstaller(place: place, agents: agents, quit: { true }).run(withRecords: false)
    chmod(place.apps.path, 0o700)
    if stuck?.gone != false || stuck?.left.contains(place.app.path) != true || !Uninstaller.told(stuck).hasPrefix("没有卸载完") { problems.append("the app is said to be gone: \(stuck.map { $0.left } ?? [])") }
    // Something else that has its place stays.
    let info = place.app.appendingPathComponent("Contents/Info.plist"), genuine = try Data(contentsOf: info)
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "example.X"], format: .xml, options: 0).write(to: info)
    let other = Uninstaller(place: place, agents: agents, quit: { true }).run(withRecords: false)
    if other?.gone != false || other?.left != [place.app.path] || !files.fileExists(atPath: info.path) { problems.append("an app that is not ours goes: \(other.map { $0.left } ?? [])") }
    try genuine.write(to: info)
    let torn = Uninstaller.Stock(sessions: [], rows: 3, summaries: 2, unread: 4), both = uninstaller.plan(torn, deleting: true).components(separatedBy: "会留下")
    if both.count != 2 || !["3 条", "2 份", "4 处", "新记下的"].allSatisfy(both[0].contains) || both[1].contains("条") || !uninstaller.plan(torn).components(separatedBy: "会留下")[1].contains("4 处") { problems.append("what goes is said to stay") }

    // The command changes nothing before somebody has seen what goes.
    _ = try prepare()
    func run(_ arguments: [String]) -> Tool.Result { Tool.run(Bundle.main.executablePath!, ["--uninstall", "--in", place.home.path] + arguments) }
    let first = run([]), wrong = run(["--yes", "--delete-records", "00000000"]), code = first.text.components(separatedBy: "--delete-records ").last?.prefix(8) ?? ""
    if first.status != 3 || wrong.status != 1 || !files.fileExists(atPath: place.app.path) || code.count != 8 { problems.append("the command goes ahead: \(first.status) \(wrong.status)") }
    let shown = run(["--delete-records", String(code)])
    if shown.status != 3 || !shown.text.components(separatedBy: "会留下")[0].contains("删了就找不回来") || !files.fileExists(atPath: place.app.path) { problems.append("the command does not say what goes: \(shown.text)") }
    let last = run(["--yes", "--delete-records", String(code)])
    if files.fileExists(atPath: place.app.path) || files.fileExists(atPath: place.data.path + "/Memory/resources") || !last.text.contains("已经卸载") && !last.text.contains("应用已经卸载") { problems.append("the command does not finish: \(last.text)") }
    return problems
}

/// `--check-session package`, run by the published app itself, unpacked into
/// the folder of the check. Nothing of the command line tools can be reached.
/// Spec: runtime.md 安装, 权限, 更新
@MainActor
func checkPackage(in parent: URL) throws {
    var problems = [String]()
    let package = parent.appendingPathComponent("Mac History.app"), home = try Home(parent.appendingPathComponent("Home")), place = home.place, files = FileManager.default
    defer { home.end() }
    let stubs = parent.appendingPathComponent("Stubs"), used = parent.appendingPathComponent("used")
    try files.createDirectory(at: stubs, withIntermediateDirectories: false)
    for name in ["swift", "swiftc", "clang", "cc", "git", "make", "python3", "xcrun", "xcode-select", "xcodebuild"] {
        try Data("#!/bin/sh\necho \(name) >> '\(used.path)'\nexit 1\n".utf8).write(to: stubs.appendingPathComponent(name))
        chmod(stubs.appendingPathComponent(name).path, 0o755)
    }
    // Those of the system are only signposts to the tools, and lead nowhere now.
    let bare = ProcessInfo.processInfo.environment.merging(["PATH": stubs.path + ":/usr/bin:/bin:/usr/sbin:/sbin", "DEVELOPER_DIR": "/nonexistent"]) { _, new in new }
    func run(_ app: URL, _ arguments: [String]) -> Tool.Result { Tool.run(InstallPlace.program(app).path, arguments, bare) }
    /// Another build of the same package.
    func built(_ build: Int) throws -> URL {
        let app = place.home.appendingPathComponent("Package \(build).app"), info = app.appendingPathComponent("Contents/Info.plist")
        try files.copyItem(at: package, to: app)
        let values = NSMutableDictionary(contentsOf: info) ?? [:]
        values["CFBundleVersion"] = String(build)
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: info)
        guard Tool.run("/usr/bin/codesign", ["--force", "--sign", "-", app.path]).status == 0 else { throw InstallProblem("not signed") }
        return app
    }
    guard Signing.isPublished(package), Tool.run("/usr/bin/codesign", ["--verify", "--deep", "--strict", package.path]).status == 0, let build = try? home.installer().version(package).build else { throw InstallProblem("the package is not whole") }

    // The first time the package makes the identity. Then the keychain of the check asks nobody.
    let made = run(package, ["--sign", "--in", place.home.path]), name = made.text.trimmingCharacters(in: .whitespacesAndNewlines)
    if try made.status != 0 || name.count != 40 || home.identity() != name { problems.append("no identity: \(made.errors)") }
    let first = run(package, ["--install", "--in", place.home.path])
    if first.status != 0 || home.build != build || !FirstLaunch.pending(in: place.base) { problems.append("not installed: \(first.text) \(first.errors)") }
    if (try? home.signing.verify(place.app)) == nil || Signing.isPublished(place.app) { problems.append("not signed by this Mac") }
    if home.open().count != 1 { problems.append("it does not run") }
    // Whoever installs it for the user gets the very words to pass on, at the end, and only now.
    let texts = ["zh", "en"].compactMap { try? String(contentsOf: place.app.appendingPathComponent("Contents/Resources/installed-\($0).md"), encoding: .utf8) }
    func told(_ text: String) -> Bool { text.contains(Installer.toPassOn) }
    if texts.count != 2 || !told(first.text) || !texts.allSatisfy(first.text.contains) || !first.text.hasSuffix(texts[1] + "\n") { problems.append("the words for the user are not at the end") }
    guard let rule = try? home.signing.requirement(place.app) else { throw InstallProblem((problems + ["macOS would forget the permissions"]).joined(separator: "; ")) }
    if !rule.contains(name.lowercased()) || !rule.contains(Signing.bundle) { problems.append("macOS would remember \(rule)") }
    func same(_ name: String, _ number: Int) {
        if home.build != number || (try? home.signing.requirement(place.app)) != rule || (try? home.signing.verify(place.app)) == nil { problems.append("\(name): build \(home.build ?? 0), or macOS would ask again") }
        for _ in 0..<50 where home.open().count != 1 { usleep(50_000) }
        if home.open().count != 1 { problems.append("\(name): \(home.open().count) of it run") }
    }
    let again = run(package, ["--install", "--in", place.home.path])
    if again.status != 0 || !again.text.contains("没有改动") || told(again.text) { problems.append("the same one again: \(again.text) \(again.errors)") }
    same("the same one again", build)
    // From source, of the same version and of the next, and a package after that.
    let installer = home.installer(), session = try installer.writer()?.run
    try installer.install(home.app(build), only: false, wanted: nil, asks: false) { _ in nil }
    if try installer.writer()?.run != session { problems.append("the same version from source interrupts it") }
    same("the same version from source", build)
    try installer.install(home.app(build + 1), only: false, wanted: nil, asks: false) { _ in nil }
    same("the next from source", build + 1)
    let next = run(try built(build + 2), ["--install", "--in", place.home.path])
    if next.status != 0 || told(next.text) { problems.append("a package over one from source: \(next.errors)") }
    same("a package over one from source", build + 2)

    // The window of a download says how it went, also when nothing was done.
    let older = Download.install(installer, package), equal = Download.install(installer, try built(build + 3)), rest = Download.install(installer, place.home.appendingPathComponent("Package \(build + 3).app"))
    if older?.text.contains("不比这一版旧") != true || equal == nil || rest == nil || equal?.title == rest?.title { problems.append("the window says \([older, equal, rest])") }
    same("from the window", build + 3)

    // As a browser leaves it, with the mark of a download. The mark stays behind.
    let marked = try built(build + 4), mark = Data("0083;00000000;Safari;".utf8), file = InstallPlace.program(marked).path
    func isMarked(_ path: String) -> Bool { getxattr(path, "com.apple.quarantine", nil, 0, 0, 0) >= 0 }
    for path in [marked.path, file] { _ = mark.withUnsafeBytes { setxattr(path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0) } }
    let folder = parent.appendingPathComponent("Adopted")
    try files.createDirectory(at: folder, withIntermediateDirectories: false)
    let adopted = try home.signing.adopt(marked, in: folder)
    if !isMarked(file) || isMarked(adopted.path) || isMarked(InstallPlace.program(adopted).path) || (try? home.signing.requirement(adopted)) != rule { problems.append("the mark of the download stays, or the copy is another app") }
    // One that was changed on the way, and one that another Mac has signed.
    let torn = try built(build + 5)
    try Data("more".utf8).write(to: torn.appendingPathComponent("Contents/Resources/more"))
    let other = try Home(parent.appendingPathComponent("Other"))
    _ = try other.identity()
    for app in [torn, try other.app(build + 6)] where (try? installer.install(app, only: false, wanted: nil, asks: false, answer: { _ in nil })) != nil { problems.append("\(app.lastPathComponent) is installed") }
    same("after two that are refused", build + 3)

    // Put into its place by hand, before it was ever opened.
    let hand = try Home(parent.appendingPathComponent("Hand"))
    defer { hand.end() }
    _ = try hand.identity()
    try files.copyItem(at: package, to: hand.place.app)
    if Download.install(hand.installer(), hand.place.app) != nil || (try? hand.signing.verify(hand.place.app)) == nil || hand.open().count != 1 { problems.append("one that was put there by hand is not signed: \(hand.said)") }
    if try files.contentsOfDirectory(atPath: hand.place.apps.path) != ["Mac History.app"] { problems.append("it leaves a copy") }

    // Not opened, so nothing says that it is.
    let quiet = try Home(parent.appendingPathComponent("Quiet"))
    defer { quiet.end() }
    _ = try quiet.identity()
    let only = run(package, ["--install", "--install-only", "--in", quiet.place.home.path])
    if only.status != 0 || quiet.build != build || !quiet.open().isEmpty || told(only.text) { problems.append("installed without opening: \(only.text) \(only.errors)") }

    if let tools = try? String(contentsOf: used, encoding: .utf8) { problems.append("it needs \(Set(tools.split(separator: "\n")).sorted())") }
    guard problems.isEmpty else { print("FAIL package: \(problems.joined(separator: "; "))"); throw PrivateFile.invalid }
    print("PASS the published app installs without the command line tools, signed by this Mac, and takes turns with one from source")
}
