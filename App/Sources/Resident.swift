import AppKit
import Darwin
import Security
import ServiceManagement

/// Starting at login and coming back after an unexpected end are two things.
/// The first one can be switched off. The second one always holds, and only
/// for an app that was open in this login and that the user has not quit.
struct Stay {
    /// Marks which login it was. Another one begins with every login.
    let session: String
    let defaults: UserDefaults
    private static let choice = "launchAtLogin", running = "openedInSession", quit = "quitInSession"
    static let keys = [choice, running, quit]

    var atLogin: Bool {
        get { defaults.object(forKey: Self.choice) as? Bool ?? true }
        nonmutating set { defaults.set(newValue, forKey: Self.choice) }
    }
    func opened() {
        defaults.set(session, forKey: Self.running)
        defaults.removeObject(forKey: Self.quit)
    }
    func quitByUser() {
        defaults.set(session, forKey: Self.quit)
        defaults.removeObject(forKey: Self.running)
    }
    /// Asked while it is not running.
    var shouldOpen: Bool {
        if defaults.string(forKey: Self.quit) == session { return false }
        return defaults.string(forKey: Self.running) == session || atLogin
    }

    /// Another one with every start of the Mac.
    static let boot: String = {
        var size = 0
        sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0)
        var boot = [CChar](repeating: 0, count: size + 1)
        sysctlbyname("kern.bootsessionuuid", &boot, &size, nil, 0)
        return String(cString: boot)
    }()
    static var now: Stay {
        var id = SecuritySessionId(), bits = SessionAttributeBits()
        SessionGetInfo(callerSecuritySession, &id, &bits)
        return Stay(session: boot + " \(id)", defaults: .standard)
    }
}

/// launchd runs this executable with `--ensure` at login and every minute. It
/// opens the app when it is not running and should be, so an unexpected end
/// costs at most a minute.
enum Resident {
    static let label = "local.machistory.app.keeper"
    static var agent: URL {
        URL.libraryDirectory.appendingPathComponent("LaunchAgents/\(label).plist")
    }
    /// Development and test copies never register themselves.
    static var installed: Bool {
        Bundle.main.bundleURL.standardizedFileURL.path ==
            URL.homeDirectory.appendingPathComponent("Applications/Mac History.app").path
    }
    static var enabled: Bool { Stay.now.atLogin }
    /// The user has switched it off in System Settings, which holds until they
    /// switch it on there. Then it neither starts nor comes back by itself.
    static var forbidden: Bool { installed && SMAppService.statusForLegacyPlist(at: agent) == .requiresApproval }
    /// `forbidden` as above. `failed`: launchd does not have it, for whatever reason.
    enum Keeper { case works, forbidden, failed }
    static var keeper: Keeper {
        !installed ? .works : forbidden ? .forbidden : registered ? .works : .failed
    }
    static var registered: Bool { launchctl(["print", "gui/\(getuid())/\(label)"]) == 0 }

    static func plist(_ executable: String) -> [String: Any] {
        ["Label": label, "ProgramArguments": [executable, "--ensure"], "RunAtLoad": true, "StartInterval": 60,
         "ProcessType": "Background", "LimitLoadToSessionType": "Aqua",
         "AssociatedBundleIdentifiers": ["local.machistory.app"]]
    }

    /// Called on every launch. Writes the agent only when it differs, so that
    /// one that was switched off in System Settings stays so. One that launchd
    /// does not have although the file is there is handed over again.
    static func sync() {
        guard installed, let executable = Bundle.main.executablePath else { return }
        Stay.now.opened()
        let old = try? Data(contentsOf: agent)
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist(executable), format: .xml, options: 0) else { return }
        guard data != old else {
            if keeper == .failed { launchctl(["bootstrap", "gui/\(getuid())", agent.path]) }
            return
        }
        try? FileManager.default.createDirectory(at: agent.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard (try? data.write(to: agent, options: .atomic)) != nil else { return }
        if old != nil { launchctl(["bootout", "gui/\(getuid())/\(label)"]) }
        launchctl(["bootstrap", "gui/\(getuid())", agent.path])
    }

    static func set(_ on: Bool) { Stay.now.atLogin = on }
    static func quitByUser() { Stay.now.quitByUser() }

    /// Nobody writes summaries until somebody is chosen again. The language is
    /// no such choice, and stays with the other settings.
    static func forgetChoices(_ defaults: UserDefaults = .standard, all: Bool = false) {
        for key in [Summaries.key, Summaries.writerKey, Summaries.backupKey, Summaries.modelsKey, Summaries.restsKey, Summaries.sinceKey] + (all ? [Summaries.languageKey] : []) { defaults.removeObject(forKey: key) }
        if all { for key in Array(DesktopOptions.keys.values) + Stay.keys { defaults.removeObject(forKey: key) } }
    }

    /// Takes the keeper away. The answer puts it back, for when the app stays.
    /// A file that starts something else stays.
    static func withdraw(_ place: InstallPlace) -> (() -> Void)? {
        var info = stat()
        guard lstat(place.launchAgent.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, let old = try? Data(contentsOf: place.launchAgent),
              let said = try? PropertyListSerialization.propertyList(from: old, format: nil) as? [String: Any], said["Label"] as? String == label,
              let program = (said["ProgramArguments"] as? [String])?.first, Installer.plain(program) == Installer.plain(InstallPlace.program(place.app).path) else { return nil }
        if !place.synthetic { launchctl(["bootout", "gui/\(getuid())/\(label)"]) }
        try? FileManager.default.removeItem(at: place.launchAgent)
        return {
            try? old.write(to: place.launchAgent, options: .atomic)
            if !place.synthetic { launchctl(["bootstrap", "gui/\(getuid())", place.launchAgent.path]) }
        }
    }

    /// Out of the way while the app is exchanged. macOS lets it start only the
    /// version that was there when it was registered, and would end it with a
    /// crash report. The answer registers it anew. Nil where it was not
    /// registered, as when the user has switched it off.
    static func rest() -> (() -> Void)? {
        guard registered else { return nil }
        launchctl(["bootout", "gui/\(getuid())/\(label)"])
        return {
            // The new version may have done so already, before an update was taken back.
            launchctl(["bootout", "gui/\(getuid())/\(label)"])
            for _ in 0..<10 {
                if launchctl(["bootstrap", "gui/\(getuid())", agent.path]) == 0 || registered { return }
                usleep(300_000)
            }
        }
    }

    enum Claim { case mine(Int32), taken, unknown }
    /// Only one copy runs at a time, and holds this until it ends. Whoever
    /// does not get it leaves everything of the other one alone.
    static func claim(_ folder: URL, waiting: Double) -> Claim {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC), end = Date().addingTimeInterval(waiting)
        guard fd >= 0 else { return .unknown }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { close(fd); return .unknown }
            guard Date() < end else { close(fd); return .taken }
            usleep(50_000)
        }
        return .mine(fd)
    }
    /// The app itself was asked for, with what macOS may add. Else what to
    /// say instead: a word that nobody knows opens nothing.
    static func refusal(_ word: String) -> (text: String, status: Int32)? {
        if ["", "--background", "--start-mvp", "--continue-update", "--update-idle"].contains(word) || ["-psn_", "-NS", "-Apple"].contains(where: word.hasPrefix) { return nil }
        let help = "Run MacHistory without arguments to open Mac History. Use --query to search history, --agents to connect or disconnect assistants, or --uninstall to remove the app."
        return ["--help", "-h", "help"].contains(word) ? (help, 0) : ("Unknown argument \(word). Mac History did not open. " + help, 2)
    }

    @discardableResult
    private static func launchctl(_ arguments: [String]) -> Int32 {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return -1 }
        task.waitUntilExit()
        return task.terminationStatus
    }

    /// An installation in progress holds this lock and starts the app itself.
    private static var installing: Bool {
        let path = URL.applicationSupportDirectory.appendingPathComponent("Mac History/Updates/install.lock").path
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        return flock(fd, LOCK_SH | LOCK_NB) != 0
    }

    @MainActor
    static func ensure() {
        guard installed, !installing, Stay.now.shouldOpen, let id = Bundle.main.bundleIdentifier,
              !NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .contains(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) else { exit(0) }
        let options = NSWorkspace.OpenConfiguration()
        options.activates = false
        options.addsToRecentItems = false
        options.arguments = ["--background"]
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: options) { _, error in
            exit(error == nil ? 0 : 1)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { exit(1) }
        dispatchMain()
    }
}
