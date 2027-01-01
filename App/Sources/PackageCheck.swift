import Foundation

/// A home for the checks, with an unlocked keychain that asks nobody.
/// Helper
@MainActor
final class InstallationFixture {
    static let sourceRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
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
        let source = Self.sourceRoot.appendingPathComponent("App/Agent")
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

/// `--check-session package`, run by the published app itself, unpacked into
/// the folder of the check. Nothing of the command line tools can be reached.
/// Spec: runtime.md 安装, 权限, 更新
@MainActor
func checkPackage(in parent: URL) throws {
    var problems = [String]()
    let package = parent.appendingPathComponent("Mac History.app"), home = try InstallationFixture(parent.appendingPathComponent("Home")), place = home.place, files = FileManager.default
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
    let other = try InstallationFixture(parent.appendingPathComponent("Other"))
    _ = try other.identity()
    for app in [torn, try other.app(build + 6)] where (try? installer.install(app, only: false, wanted: nil, asks: false, answer: { _ in nil })) != nil { problems.append("\(app.lastPathComponent) is installed") }
    same("after two that are refused", build + 3)

    // Put into its place by hand, before it was ever opened.
    let hand = try InstallationFixture(parent.appendingPathComponent("Hand"))
    defer { hand.end() }
    _ = try hand.identity()
    try files.copyItem(at: package, to: hand.place.app)
    if Download.install(hand.installer(), hand.place.app) != nil || (try? hand.signing.verify(hand.place.app)) == nil || hand.open().count != 1 { problems.append("one that was put there by hand is not signed: \(hand.said)") }
    if try files.contentsOfDirectory(atPath: hand.place.apps.path) != ["Mac History.app"] { problems.append("it leaves a copy") }

    // Not opened, so nothing says that it is.
    let quiet = try InstallationFixture(parent.appendingPathComponent("Quiet"))
    defer { quiet.end() }
    _ = try quiet.identity()
    let only = run(package, ["--install", "--install-only", "--in", quiet.place.home.path])
    if only.status != 0 || quiet.build != build || !quiet.open().isEmpty || told(only.text) { problems.append("installed without opening: \(only.text) \(only.errors)") }

    if let tools = try? String(contentsOf: used, encoding: .utf8) { problems.append("it needs \(Set(tools.split(separator: "\n")).sorted())") }
    guard problems.isEmpty else { print("FAIL package: \(problems.joined(separator: "; "))"); throw PrivateFile.invalid }
    print("PASS the published app installs without the command line tools, signed by this Mac, and takes turns with one from source")
}
