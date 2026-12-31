import Foundation

/// One screenful of choices. Credentials stay in this draft only, never in
/// defaults, identifiers, validation messages, or a provider's display name.
struct WriterDraft {
    struct Option: Equatable {
        let writer: SummaryWriter
        var customModel: String?
        var key: String?
        var model: String { customModel ?? writer.usual }
        var service: ModelService? {
            if case .service(let value) = writer { return value }
            return nil
        }
        @MainActor init(_ writer: SummaryWriter, from summaries: Summaries) {
            self.writer = writer
            if service == nil { customModel = summaries.models[writer.id] }
        }
        init(service: ModelService, key: String?) {
            writer = .service(service)
            self.key = key
        }
        /// Who gets it, and what it costs. The rest is behind the button next to the settings.
        var disclosure: String {
            let name = writer.name, destination = writer.company
            switch writer {
            case .service: return Words.aiPrefs.apiDisclosure(wDestination: destination, wModellabel: model, wName: name)
            case .assistant: return Words.aiPrefs.providerDisclosure(wDestination: destination, wModellabel: model, wName: name)
            case .codex, .claude: return Words.aiPrefs.accountDisclosure(wDestination: destination, wModellabel: model, wName: name)
            }
        }
    }

    let was: Summaries.Agreed
    let oldLanguage: String?
    var primary, backup: Option?
    var language: String?
    var enable: Bool
    @MainActor init(_ summaries: Summaries) {
        was = summaries.agreed
        oldLanguage = summaries.language
        primary = summaries.chose.map { Option($0, from: summaries) }
        backup = summaries.backup.map { Option($0, from: summaries) }
        language = oldLanguage
        enable = was.enabled
    }

    func option(_ spare: Bool) -> Option? { spare ? backup : primary }
    mutating func set(_ option: Option?, spare: Bool) {
        if spare { backup = option }
        else {
            // Confirming the first writer starts summaries. Replacing a writer
            // after a deliberate stop never turns them back on.
            if option != nil && !was.hasWriter && !was.unread { enable = true }
            primary = option
            if backup?.writer == primary?.writer { backup = nil }
        }
    }

    var all: [Option] { [primary, backup].compactMap { $0 } }
    var destinations: [String] { all.map { $0.writer.company } }
    /// Who gets records from now on and did not before.
    var recipients: [Option] {
        guard enable else { return [] }
        return was.enabled && !was.unread ? all.filter { $0.writer != was.writer && $0.writer != was.backup } : all
    }
    /// Services that nobody uses then. Their keys go.
    var dropped: [ModelService] {
        let urls = Set(all.compactMap(\.service).map(\.url))
        return [was.writer, was.backup].compactMap { item -> ModelService? in
            if case .service(let service)? = item, !urls.contains(service.url) { return service }
            return nil
        }
    }
    /// What has to be agreed to. Without any of it a change is made at once.
    var notices: [String] {
        recipients.map { option in
            (option.writer == backup?.writer && option.writer != primary?.writer ? L("首选 AI 用不了时，", "When your primary AI is unavailable, ") : "") + option.disclosure
        } + dropped.map { L("\($0.name) 的密钥会从钥匙串删除，再用时要重新填。", "The API key for \($0.name) will be deleted from Keychain. You’ll need to enter it again to use it.") }
    }

    static var changed: String { L("设置已在别处更改，请重新选择。", "Settings changed elsewhere. Review your choices again.") }
    @MainActor func isCurrent(_ summaries: Summaries) -> Bool {
        summaries.agreed == was && summaries.language == oldLanguage
    }

    /// Re-evaluate both recipients, including the configured account destination
    /// of a local CLI, immediately before writing either key or enabling a sender.
    @MainActor func apply(to summaries: Summaries, confirmed: [String]) -> String? {
        guard let primary, isCurrent(summaries), confirmed == destinations else { return Self.changed }
        let services = all.compactMap(\.service)
        var edits = [(url: String, key: String)]()
        guard primary.writer != backup?.writer else { return Words.flow.distinct }
        for option in all {
            guard let service = option.service else {
                if let model = option.customModel, !Writing.isModel(model) { return Words.flow.invalidModel }
                continue
            }
            // Leave an untouched key alone. A missing key in the other slot
            // must not prevent the user repairing this one, or removing a backup.
            if option.key == nil && (was.writer == option.writer || was.backup == option.writer) { continue }
            guard let secret = option.key ?? summaries.keys.read(service.url), !secret.isEmpty else { return Words.aiPrefs.missingApiKey }
            let others = services.filter { $0 != service }
            guard case .success(let valid) = ModelService.entered(name: service.name, url: service.url, model: service.model, key: secret, beside: others),
                  valid == service, !all.contains(where: { other in
                      [other.writer.name, other.model, other.service?.url ?? ""].contains { Secret(secret).isIn($0) }
                  }) else { return L("请检查服务名称、地址和模型，确保没有包含密钥。", "Check the names, URLs and models. They must not contain API keys.") }
            if option.key != nil { edits.append((service.url, secret)) }
        }
        guard isCurrent(summaries), confirmed == destinations else { return Self.changed }
        switch summaries.choosePair(primary.writer, backup?.writer, edits: edits) {
        case .failed: return L("密钥未能存入钥匙串，设置没有改变。", "Couldn’t save the API keys to Keychain. Your choices haven’t changed.")
        case .undoFailed: return L("钥匙串未能还原，已停止自动摘要。请核对两项密钥。", "Couldn’t restore Keychain. Automatic summaries are off. Check both keys.")
        case .saved: break
        }
        for option in all where option.service == nil { summaries.setModel(option.customModel, for: option.writer) }
        summaries.language = language
        summaries.enabled = enable
        return nil
    }
}
