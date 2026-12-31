import Foundation
import Security

/// A model behind an address that speaks the interface of OpenAI, or that of
/// Anthropic. It gets everything as text, and can open nothing on this Mac.
/// The key is not part of it, so that nothing that is stored or told has it.
struct ModelService: Codable, Hashable, Sendable {
    var name, url, model: String

    struct Preset: Identifiable { let id, name, url: String }
    /// Only the checks put another one here.
    nonisolated(unsafe) static var openCode = "https://opencode.ai/inference"
    private static func isOpenCode(_ url: String) -> Bool { url == openCode + "/openai/v1" }
    /// Each address can be changed, e.g. for a different region.
    static let presets = [
        Preset(id: "deepseek", name: "DeepSeek", url: "https://api.deepseek.com/v1"), Preset(id: "kimi", name: "Kimi", url: "https://api.moonshot.cn/v1"),
        Preset(id: "zhipu", name: "智谱 GLM", url: "https://open.bigmodel.cn/api/paas/v4"), Preset(id: "qwen", name: "通义千问", url: "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        Preset(id: "openrouter", name: "OpenRouter", url: "https://openrouter.ai/api/v1"), Preset(id: "openai", name: "OpenAI", url: "https://api.openai.com/v1"),
        Preset(id: "anthropic", name: "Anthropic", url: "https://api.anthropic.com/v1"), Preset(id: "minimax", name: "MiniMax", url: "https://api.minimaxi.com/v1"),
        Preset(id: "doubao", name: "豆包（火山方舟）", url: "https://ark.cn-beijing.volces.com/api/v3"),
        Preset(id: "opencode", name: "OpenCode", url: "https://opencode.ai/inference/openai/v1")
    ]

    /// As it is used, or nil: with encryption unless it is this Mac, and
    /// without a name, a password or a question in it.
    static func address(_ text: String) -> String? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        for end in ["/chat/completions", "/messages", "/models"] where text.hasSuffix(end) { text.removeLast(end.count) }
        guard let parts = URLComponents(string: text), let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil else { return nil }
        guard parts.scheme == "https" || (parts.scheme == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)) else { return nil }
        return text
    }
    /// Only the checks put another one here.
    nonisolated(unsafe) static var anthropic = "api.anthropic.com"
    private static func isAnthropic(_ url: String) -> Bool { URL(string: url)?.host == anthropic }
    /// Without what is behind it in the address.
    var host: String { URL(string: url).flatMap { at in at.host.map { $0 + (at.port.map { ":\($0)" } ?? "") } } ?? "" }

    /// What the user entered, or why it cannot be used. All but the key is
    /// shown and stored, so the key is in none of it.
    static func entered(name: String, url: String, model: String, key: String?, beside others: [ModelService]) -> Result<ModelService, Refusal> {
        guard let place = address(url) else { return .failure(Refusal(why: "地址要以 https:// 开头，不能带用户名、密码或问号后面的内容。本机的可以用 http://localhost。")) }
        let model = model.trimmingCharacters(in: .whitespacesAndNewlines), typed = name.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard Writing.isModel(model) else { return .failure(Refusal(why: "模型名不对。")) }
        let next = ModelService(name: typed.isEmpty ? URL(string: place)?.host ?? place : String(typed.prefix(60)), url: place, model: model)
        if let key, [next.name, next.url, next.model].contains(where: { Secret(key).isIn($0) }) { return .failure(Refusal(why: "名称、地址和模型里不能有密钥。请填不带密钥的地址。")) }
        // Its name is what tells it apart, wherever somebody has to agree.
        guard !others.contains(where: { $0.name.caseInsensitiveCompare(next.name) == .orderedSame }), !SummaryWriter.local.contains(where: { $0.name.caseInsensitiveCompare(next.name) == .orderedSame }) else { return .failure(Refusal(why: "另一个也叫“\(next.name)”，请换个名称。")) }
        // Keys belong to addresses. A second name must not replace the first one's key.
        guard !others.contains(where: { $0.url == place }) else { return .failure(Refusal(why: "主写和备用不能用同一个服务地址。")) }
        return .success(next)
    }
    struct Refusal: Error, Equatable { let why: String }

    // MARK: Asking

    /// Nothing goes on to another address than the one that was chosen.
    private final class Stay: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> URLRequest? { nil }
    }
    private static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.httpCookieStorage = nil
        settings.urlCache = nil
        settings.timeoutIntervalForRequest = Codex.timeout
        settings.timeoutIntervalForResource = Codex.timeout
        return URLSession(configuration: settings, delegate: Stay(), delegateQueue: nil)
    }()

    /// How a model is spoken to.
    enum Interface: String { case chat = "chat-completions", messages, responses }

    private static func ask(_ url: String, _ path: String, key: String?, body: [String: Any]? = nil, _ interface: Interface = .chat) async throws -> [String: Any] {
        guard address(url) == url, let place = URL(string: url + path) else { throw Writing.Failure.missing }
        var request = URLRequest(url: place)
        if isAnthropic(url) {
            request.setValue(key, forHTTPHeaderField: "x-api-key")
        } else if let key { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        if isAnthropic(url) || interface == .messages { request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version") }
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        } else { request.timeoutInterval = 30 }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch let error as URLError {
            if error.code == .cancelled { throw CancellationError() }
            throw error.code == .timedOut ? Writing.Failure.timedOut : .missing
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status == 200, let answer = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], answer["error"] == nil || answer["error"] is NSNull { return answer }
        // What it says can repeat what it was sent, the key included.
        let said = Secret(key ?? "").taken(from: String(decoding: data.prefix(4000), as: UTF8.self))
        switch status {
        case 401, 403: throw Writing.Failure.signedOut
        case 413: throw Writing.Failure.tooLong
        case 400 where ["context", "too long", "maximum", "max_tokens", "token limit", "长度", "超过", "超出"].contains(where: { said.localizedCaseInsensitiveContains($0) }): throw Writing.Failure.tooLong
        default:
            let wait = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After").flatMap(seconds)
            throw Writing.Failure.failed("HTTP \(status) " + (wait.map { "retry-after: \($0) " } ?? "") + String(said.prefix(250)))
        }
    }

    /// A number of seconds, or a date as mails have it.
    static func seconds(_ text: String) -> Int? { seconds(text, now: Date()) }
    static func seconds(_ text: String, now: Date) -> Int? {
        if let number = Int(text) { return number >= 0 ? number : nil }
        let style = DateFormatter()
        style.locale = Locale(identifier: "en_US_POSIX")
        style.timeZone = .gmt
        style.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return style.date(from: text).map { max(0, Int($0.timeIntervalSince(now).rounded(.up))) }
    }

    /// OpenCode Console shares one catalog across its inference protocols.
    /// Custom connections on the same host keep their own address.
    static func modelListBase(_ url: String) -> String {
        isOpenCode(url) ? openCode + "/v1" : url
    }
    static func modelIDs(_ rows: [[String: Any]], for url: String) -> [String] {
        rows.compactMap { row in
            // OpenCode sometimes returns just the basic OpenAI fields.
            if isOpenCode(url) {
                if let type = row["type"] as? String, type != "chat" { return nil }
                if row["api"] != nil, route(row) == nil { return nil }
                if isFree(row) { return nil }
            }
            return row["id"] as? String
        }
    }
    /// The free models answer nobody but OpenCode itself. Only a price that
    /// is there and is nothing says so.
    private static func isFree(_ row: [String: Any]) -> Bool {
        guard let text = (row["cost"] as? [String: Any])?["text"] as? [String: Any] else { return false }
        return ["input", "output"].allSatisfy { ((text[$0] as? [String: Any])?["price"] as? NSNumber)?.doubleValue == 0 }
    }

    /// Where a model of that list is asked, and how. Nil if it speaks none of
    /// the interfaces that are known here.
    private struct Route { var interface = Interface.chat, url: String }
    private static func route(_ row: [String: Any]) -> Route? {
        let all = row["api"] as? [String: [String: Any]] ?? [:]
        // The key goes nowhere but to the service it belongs to.
        return [Interface.chat, .messages, .responses].lazy.compactMap { one in
            (all[one.rawValue]?["base_url"] as? String).flatMap(address).flatMap { $0.hasPrefix(openCode + "/") ? Route(interface: one, url: $0) : nil }
        }.first
    }
    private final class Catalog: @unchecked Sendable { let lock = NSLock(); var rows = [String: [String: Any]](), read = Date.distantPast }
    private static let catalog = Catalog()
    /// The list is public. It is asked for without the key, which need not be
    /// allowed to read it, and again after an hour.
    private func route() async throws -> Route {
        guard Self.isOpenCode(url) else { return Route(interface: Self.isAnthropic(url) ? .messages : .chat, url: url) }
        let known = Self.catalog.lock.withLock { Self.catalog.read.timeIntervalSinceNow > -3600 ? Self.catalog.rows[model] : nil }
        var row = known
        if row == nil {
            let list = try await Self.ask(Self.modelListBase(url), "/models", key: nil)["data"] as? [[String: Any]] ?? []
            let rows = Dictionary(list.compactMap { row in (row["id"] as? String).map { ($0, row) } }, uniquingKeysWith: { a, _ in a })
            Self.catalog.lock.withLock { (Self.catalog.rows, Self.catalog.read) = (rows, Date()) }
            row = rows[model]
        }
        // One that the list does not know, or says nothing of, is asked as before. The service then says what is wrong.
        guard let row, row["api"] != nil else { return Route(url: url) }
        guard let route = Self.route(row) else { throw Writing.Failure.failed("This model speaks an interface that is not supported here.") }
        return route
    }

    /// The models that this key can use. No records are sent.
    static func models(_ url: String, key: String) async throws -> [String] {
        let answer = try await ask(modelListBase(url), isAnthropic(url) ? "/models?limit=1000" : "/models", key: key)
        return modelIDs(answer["data"] as? [[String: Any]] ?? [], for: url).map(Secret(key).taken).sorted()
    }

    func summarize(_ request: Writing.Request, keys: Keys = .own, allowed: @escaping @Sendable () -> Bool) async throws -> Writing.Answer {
        guard let key = keys.read(url) else { throw Writing.Failure.signedOut }
        var input = request.input
        while true {
            try Task.checkCancellation()
            guard allowed() else { throw CancellationError() }
            do { return try await write(request.instructions, input, key, allowed: allowed) } catch Writing.Failure.tooLong {
                // One that turned out as long as the last is no other try.
                var less = request.shorter()
                while let next = less, next.utf8.count >= input.utf8.count { less = request.shorter() }
                guard let less else { throw Writing.Failure.tooLong }
                input = less
            }
        }
    }

    private func write(_ instructions: String, _ input: String, _ key: String, allowed: @Sendable () -> Bool) async throws -> Writing.Answer {
        let route = try await route(), user = ["role": "user", "content": input], path: String, body: [String: Any]
        // The model is the one that the user has chosen, and no other stands in for it.
        switch route.interface {
        case .chat: (path, body) = ("/chat/completions", ["model": model, "messages": [["role": "system", "content": instructions], user], "stream": false])
        case .messages: (path, body) = ("/messages", ["model": model, "max_tokens": 16000, "system": instructions, "messages": [user]])
        // Nothing of it is to be kept there for a later request.
        case .responses: (path, body) = ("/responses", ["model": model, "instructions": instructions, "input": input, "store": false, "stream": false])
        }
        // Resolving the provider route can itself involve a network round trip.
        guard allowed(), !Task.isCancelled else { throw CancellationError() }
        let answer = try await Self.ask(route.url, path, key: key, body: body, route.interface)
        let text: String?, ended: String?
        switch route.interface {
        case .chat:
            let choice = (answer["choices"] as? [[String: Any]])?.first
            text = (choice?["message"] as? [String: Any])?["content"] as? String
            ended = choice?["finish_reason"] as? String
        case .messages:
            text = (answer["content"] as? [[String: Any]])?.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
            ended = answer["stop_reason"] as? String
        case .responses:
            let parts = (answer["output"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "message" }.flatMap { $0["content"] as? [[String: Any]] ?? [] }
            // A part of it, or a refusal, is no note.
            text = parts.contains { $0["type"] as? String == "refusal" } ? nil : parts.filter { $0["type"] as? String == "output_text" }.compactMap { $0["text"] as? String }.joined()
            ended = answer["status"] as? String
        }
        guard let text, !text.isEmpty, !["length", "max_tokens", "refusal", "content_filter", "sensitive", "incomplete", "failed", "cancelled"].contains(ended ?? "") else { throw Writing.Failure.noAnswer }
        // It can hold what was sent, and all of this is kept or handed on.
        let secret = Secret(key)
        return Writing.Answer(text: secret.taken(from: text), model: secret.taken(from: answer["model"] as? String ?? model),
                              usage: Dictionary((answer["usage"] as? [String: Any] ?? [:]).compactMap { name, value in (value as? Int).map { (secret.taken(from: name), $0) } }, uniquingKeysWith: { a, _ in a }))
    }
}

/// A key, to be taken out of what comes back, however it is written there.
struct Secret {
    private let pattern: NSRegularExpression?
    /// One of a few letters is no secret, such as what a server on this Mac takes for one.
    init(_ key: String) {
        let units = key.utf16.map { unit -> String in
            let own = NSRegularExpression.escapedPattern(for: String(utf16CodeUnits: [unit], count: 1)), code = String(format: "%04x", unit)
            return "(?:\\\\?" + own + "|\\\\u(?i:" + code + ")" + (unit < 128 ? "|%(?i:" + code.suffix(2) + ")" : "") + ")"
        }
        pattern = key.utf16.count < 8 ? nil : try? NSRegularExpression(pattern: units.joined())
    }
    func isIn(_ text: String) -> Bool { pattern?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil }
    func taken(from text: String) -> String {
        pattern?.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "[REDACTED_SECRET]") ?? text
    }
}

/// The keys of the user, in their keychain and nowhere else. Each belongs to
/// an address, so that it never goes to another one.
struct Keys: Sendable {
    private let service: String
    /// Only the checks have one of their own, or none at all.
    nonisolated(unsafe) private var chain: SecKeychain?
    private var loose: Loose?
    private final class Loose: @unchecked Sendable {
        let lock = NSLock()
        let refused: String?
        var all = [String: String]()
        init(_ refused: String?) { self.refused = refused }
    }

    static let own = Keys(service: "local.machistory.app.summaries")
    static let label = "电脑历史：写摘要的模型服务"

    private init(service: String) { self.service = service }
    /// In a keychain that a check has made.
    init(check service: String, in chain: SecKeychain) { (self.service, self.chain) = (service, chain) }
    /// In no keychain at all.
    init(refusing url: String? = nil) { (service, loose) = ("", Loose(url)) }

    private func query(_ url: String?) -> [CFString: Any] {
        var out: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
        if let url { out[kSecAttrAccount] = url }
        if let chain { out[kSecMatchSearchList] = [chain] }
        return out
    }
    func read(_ url: String) -> String? {
        if let loose { return loose.lock.withLock { loose.all[url] } }
        var found: CFTypeRef?
        guard SecItemCopyMatching(query(url).merging([kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    /// Without reading it, which can ask the user.
    func has(_ url: String) -> Bool {
        if let loose { return loose.lock.withLock { loose.all[url] != nil } }
        return SecItemCopyMatching(query(url).merging([kSecMatchLimit: kSecMatchLimitOne]) { $1 } as CFDictionary, nil) == errSecSuccess
    }
    /// The one before is there until the new one is.
    func save(_ key: String, for url: String) -> Bool {
        if let loose {
            guard url != loose.refused else { return false }
            return loose.lock.withLock { loose.all[url] = key; return true }
        }
        let changed = SecItemUpdate(query(url) as CFDictionary, [kSecValueData: Data(key.utf8)] as CFDictionary)
        guard changed == errSecItemNotFound else { return changed == errSecSuccess }
        var item = query(url)
        item[kSecMatchSearchList] = nil
        item[kSecValueData] = Data(key.utf8)
        item[kSecAttrLabel] = Self.label
        if let chain { item[kSecUseKeychain] = chain }
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
    private func remove(_ url: String) -> Bool {
        if let loose { return loose.lock.withLock { loose.all[url] = nil; return true } }
        return [errSecSuccess, errSecItemNotFound].contains(SecItemDelete(query(url) as CFDictionary))
    }

    enum Update { case saved, failed, undoFailed }
    /// A setup can replace both keys. The first one is restored if the second
    /// cannot be saved. A key we cannot read must never be overwritten first.
    func replace(_ edits: [(url: String, key: String)]) -> Update {
        guard let first = edits.first else { return .saved }
        if edits.count == 1 { return save(first.key, for: first.url) ? .saved : .failed }
        guard edits.count == 2, first.url != edits[1].url else { return .failed }
        let old = read(first.url)
        guard old != nil || !has(first.url), save(first.key, for: first.url) else { return .failed }
        guard !save(edits[1].key, for: edits[1].url) else { return .saved }
        let restored = old.map { save($0, for: first.url) } ?? remove(first.url)
        return restored ? .failed : .undoFailed
    }

    /// False if one is still there that nobody uses.
    func keep(only used: Set<String>) -> Bool {
        if let loose { return loose.lock.withLock { loose.all = loose.all.filter { used.contains($0.key) }; return true } }
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query(nil).merging([kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll]) { $1 } as CFDictionary, &found)
        guard status == errSecSuccess else { return status == errSecItemNotFound }
        return (found as? [[CFString: Any]] ?? []).reduce(true) { all, item in
            guard let url = item[kSecAttrAccount] as? String, !used.contains(url) else { return all }
            return [errSecSuccess, errSecItemNotFound].contains(SecItemDelete(query(url) as CFDictionary)) && all
        }
    }
    /// All of them. False if one is still there.
    @discardableResult
    func removeAll() -> Bool { keep(only: []) }
}
