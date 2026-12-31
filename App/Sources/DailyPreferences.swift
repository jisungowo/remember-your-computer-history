import Foundation
import RecorderCapture

/// What is recorded: two groups that are switched on their own, and which
/// applications and websites the first one covers.
struct DailyPreferences: Codable, Equatable {
    var apps: Set<String>
    /// Applications and windows, the interface, mouse, commands, typing and
    /// scrolling. They are read together and make little sense apart.
    var computer: Bool
    var clipboard: Bool
    var sites: DailySites
    /// False limits the first group to `apps`.
    var everyApp: Bool
    var excludedApps: Set<String>
    /// Records older than this many days are deleted. Nil keeps them for good.
    var keepDays: Int? = nil

    static let filename = "daily-preferences.json"
    /// No more is read back, so no more is written.
    private static let limit = 64 * 1024
    struct TooLong: Error {}

    static func load(_ root: URL) throws -> Self? {
        let path = root.appendingPathComponent(filename)
        var st = stat()
        if lstat(path.path, &st) != 0 {
            if errno == ENOENT { return nil }
            throw PrivateFile.invalid
        }
        guard st.st_size <= limit else { throw PrivateFile.invalid }
        let prefs = try JSONDecoder().decode(Self.self, from: PrivateFile.read(path))
        _ = try prefs.sites.policy()
        return prefs
    }

    /// Caller holds the live root's exclusive lock. Private file before and
    /// after the rename. A failed write must never broaden the next session.
    func save(_ root: URL) throws {
        let data = try JSONEncoder().encode(self)
        guard data.count <= Self.limit else { throw TooLong() }
        try PrivateFile.replace(root.appendingPathComponent(Self.filename), with: data)
    }
}

extension DailyPreferences {
    /// What `next` records that this does not, in words for whoever has to
    /// agree. Empty if it records no more.
    func added(by next: Self) -> [String] {
        var more = [String]()
        func covered(_ set: Self, _ app: String) -> Bool { !set.excludedApps.contains(app) && (set.everyApp || set.apps.contains(app)) }
        if next.everyApp, !everyApp { more.append("every application" + (next.excludedApps.isEmpty ? "" : " but " + next.excludedApps.sorted().joined(separator: ", "))) } else {
            more += excludedApps.union(next.apps).filter { !covered(self, $0) && covered(next, $0) }.sorted()
        }
        // The rules only change at a domain that one of them names.
        func open(_ set: DailySites, _ domain: String) -> Bool {
            func within(_ names: Set<String>) -> Bool { names.contains { domain == $0 || domain.hasSuffix("." + $0) } }
            return !within(set.omit) && (!set.onlyListed || within(set.include))
        }
        if sites.onlyListed, !next.sites.onlyListed { more.append("every website that is not excluded") } else {
            let named = sites.include.union(sites.omit).union(next.sites.include).union(next.sites.omit)
            more += named.filter { !open(sites, $0) && open(next.sites, $0) }.sorted()
        }
        if next.computer, !computer { more.append("applications, windows, mouse and keys") }
        if next.clipboard, !clipboard { more.append("the clipboard") }
        return more
    }

    init(from decoder: Decoder) throws {
        let now = try decoder.container(keyedBy: CodingKeys.self)
        // The mark for all of them is no application.
        apps = try now.decode(Set<String>.self, forKey: .apps).subtracting(DailyScope.every)
        clipboard = try now.decode(Bool.self, forKey: .clipboard)
        sites = try now.decode(DailySites.self, forKey: .sites)
        everyApp = try now.decode(Bool.self, forKey: .everyApp)
        excludedApps = try now.decode(Set<String>.self, forKey: .excludedApps)
        computer = try now.decode(Bool.self, forKey: .computer)
        keepDays = try now.decodeIfPresent(Int.self, forKey: .keepDays).flatMap { $0 > 0 ? $0 : nil }
    }

    /// The options a session ran with, for an update and for a folder without
    /// a preferences file.
    init(run: Live.Run) throws {
        let every = run.scope == DailyScope.every, listed = every ? [] : Set(run.scope ?? [])
        let rules = DailySites(onlyListed: run.allowedDomains != nil,
                               allowed: (run.allowedDomains ?? []).joined(separator: ", "),
                               excluded: (run.excludedDomains ?? []).joined(separator: ", "))
        _ = try rules.policy()
        self = Self(apps: listed, computer: run.content, clipboard: run.textClipboard == true, sites: rules,
                    everyApp: every,
                    excludedApps: Set(run.excludedApps ?? Array(DailyScope.protected.keys)))
    }
}

struct DailySites: Codable, Equatable {
    var onlyListed = false
    var allowed = ""
    var excluded = ""

    static func domains(_ raw: String) -> Set<String> {
        Set(raw.lowercased().split { $0.isWhitespace || $0 == "," || $0 == "，" }.map(String.init))
    }

    /// What was changed between two states of these rules, and nothing else.
    func taking(from old: Self, to new: Self) -> Self {
        var next = self
        if new.onlyListed != old.onlyListed { next.onlyListed = new.onlyListed }
        if new.include != old.include { next.allowed = include.taking(from: old.include, to: new.include).sorted().joined(separator: ", ") }
        if new.omit != old.omit { next.excluded = omit.taking(from: old.omit, to: new.omit).sorted().joined(separator: ", ") }
        return next
    }

    var include: Set<String> { Self.domains(allowed) }
    var omit: Set<String> { Self.domains(excluded) }
    var active: Bool { onlyListed || !omit.isEmpty }
    func policy() throws -> WebsitePolicy? {
        guard allowed.utf8.count + excluded.utf8.count <= 4096,
              !onlyListed || !include.isEmpty else { throw CaptureError.invalidWebsiteScope }
        guard active else { return nil }
        return try WebsitePolicy(defaultBehavior: onlyListed ? .deny : .allow,
                                 allowedDomains: onlyListed ? include : [], excludedDomains: omit)
    }

    /// One of these that is inside a website that is skipped. Skipping wins, so nothing of it would be recorded.
    func overruled(_ named: Set<String>) -> (site: String, by: String)? {
        for site in named.sorted() { if let by = omit.sorted().first(where: { site == $0 || site.hasSuffix("." + $0) }) { return (site, by) } }
        return nil
    }
    /// What is wrong with these rules, as they come from the ones before.
    func problem(after before: Self) -> String? {
        problem ?? (onlyListed ? overruled(include.subtracting(before.onlyListed ? before.include : [])) : nil).map { "\($0.site) 属于排除的 \($0.by)，排除优先，写了也不会记录。请去掉其中一个。" }
    }

    var problem: String? {
        if onlyListed && include.isEmpty { return "请填写至少一个允许的网站。" }
        do { _ = try policy(); return nil }
        catch { return "请使用域名，如 example.com。不要填写网址、路径或通配符，合计不超过 4096 字节。" }
    }
}
