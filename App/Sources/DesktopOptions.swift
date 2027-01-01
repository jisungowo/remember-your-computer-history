import Foundation

import Combine

/// The names on the wire stay independent of the preference keys. These
/// affect only the window, never what is recorded or sent to a writer.
enum DesktopOptions {
    @MainActor static let changed = PassthroughSubject<Void, Never>()
    static let pages = ["summary", "stats", "clipboard", "ask", "records"]
    static let languages = ["system", "chinese", "english"]
    static let keys = [
        "navigation": "navigation.v1", "uiLanguage": "ui.language", "hideMenuIcon": "desktop.hideMenuIcon",
        "separateClipboardItems": "clips.separate", "showTemporaryClipboardItems": "clips.automatic",
        "showUnavailableClipboardItems": "clips.unavailable"
    ]

    /// A Live in a temporary home never reads or writes the user's defaults.
    static func defaults(for root: URL) -> UserDefaults {
        if root.standardizedFileURL.path == InstallPlace.real.records.standardizedFileURL.path { return .standard }
        return UserDefaults(suiteName: root.deletingLastPathComponent().appendingPathComponent("desktop-options").path)!
    }

    static func navigation(in defaults: UserDefaults = .standard) -> [String] {
        var visible = [String]()
        for key in defaults.stringArray(forKey: "navigation.v1") ?? [] where pages.contains(key) && !visible.contains(key) {
            visible.append(key)
        }
        return visible.isEmpty ? Array(pages.prefix(4)) : visible
    }

    static func read(_ defaults: UserDefaults) -> [String: Any] {
        var result = [String: Any]()
        for (name, key) in keys {
            switch name {
            case "navigation": result[name] = navigation(in: defaults)
            case "uiLanguage":
                let value = defaults.string(forKey: key) ?? ""
                result[name] = languages.contains(value) ? value : "system"
            default: result[name] = defaults.bool(forKey: key)
            }
        }
        return result
    }

    /// The tool has validated every supplied field before it reaches here.
    @MainActor static func apply(_ changes: [String: Any], to defaults: UserDefaults) {
        for (name, key) in keys {
            if let value = changes[name] { defaults.set(value, forKey: key) }
        }
        changed.send()
    }
}

/// Personal prompt text is kept apart from settings, records and summaries.
/// A fresh revision invalidates an outstanding preview even after an undo.
struct SavedPrompt: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var text: String

    static let filename = "saved-prompts.json"
    enum Selection: Sendable {
        case position(Int), id(UUID), keyword(String)

        init?(_ fields: [String: Any]) {
            guard ["position", "id", "keyword"].filter({ fields[$0] != nil }).count == 1 else { return nil }
            if let n = fields["position"] as? Int, n > 0 { self = .position(n) }
            else if let value = fields["id"] as? String, let id = UUID(uuidString: value) { self = .id(id) }
            else if let text = fields["keyword"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { self = .keyword(text) }
            else { return nil }
        }

        var scope: String {
            switch self {
            case .position(let n): return "the prompt at position \(n)"
            case .id(let id): return "the prompt with id \(id)"
            case .keyword: return "all prompts containing the exact requested keyword, ignoring case"
            }
        }

        func matches(_ prompt: SavedPrompt, at position: Int) -> Bool {
            switch self {
            case .position(let n): return n == position
            case .id(let id): return prompt.id == id
            case .keyword(let text): return prompt.text.range(of: text, options: .caseInsensitive) != nil
            }
        }
    }

    private struct Archive: Codable {
        let revision: UUID
        let prompts: [SavedPrompt]
    }

    private static func validate(_ prompts: [SavedPrompt]) throws {
        guard Set(prompts.map(\.id)).count == prompts.count,
              prompts.allSatisfy({ !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { throw PrivateFile.invalid }
    }

    static func snapshot(in base: URL) throws -> (prompts: [SavedPrompt], mark: String) {
        let url = base.appendingPathComponent(filename)
        var info = stat()
        guard lstat(base.path, &info) == 0 else {
            if errno == ENOENT { return ([], "empty") }
            throw PrivateFile.invalid
        }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else { throw PrivateFile.invalid }
        if lstat(url.path, &info) != 0, errno == ENOENT { return ([], "empty") }
        let data = try PrivateFile.read(url)
        let prompts = try JSONDecoder().decode(Archive.self, from: data).prompts
        try validate(prompts)
        return (prompts, Records.digest(data))
    }

    static func load(in base: URL = InstallPlace.real.data) throws -> [SavedPrompt] {
        try snapshot(in: base).prompts
    }

    static func save(_ prompts: [SavedPrompt], in base: URL = InstallPlace.real.data) throws {
        try validate(prompts)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Refuse to overwrite an unreadable file or a link.
        _ = try snapshot(in: base)
        let data = try JSONEncoder().encode(Archive(revision: UUID(), prompts: prompts))
        try PrivateFile.replace(base.appendingPathComponent(filename), with: data)
    }
}
