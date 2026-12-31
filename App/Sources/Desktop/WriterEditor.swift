import SwiftUI

/// Entering or looking up a model changes the draft only. The only network
/// request on this sheet is the explicit model lookup, with no history.
struct WriterServiceEditor: View {
    let keys: Keys
    let spare: Bool
    let other: ModelService?
    let submit: (WriterDraft.Option) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var url: String
    @State private var model: String
    @State private var secret: String
    @State private var models: [String] = []
    @State private var lookup: Task<Void, Never>?
    @State private var message = ""
    @State private var saved = false
    /// A service that is not in the list.
    @State private var custom: Bool

    init(keys: Keys, draft: WriterDraft, spare: Bool, submit: @escaping (WriterDraft.Option) -> Void) {
        self.keys = keys
        self.spare = spare
        self.submit = submit
        other = draft.option(!spare)?.service
        let option = draft.option(spare)
        let entry = option?.service
        _name = State(initialValue: entry?.name ?? "")
        _url = State(initialValue: entry?.url ?? "")
        _model = State(initialValue: entry?.model ?? "")
        _secret = State(initialValue: option?.key ?? "")
        let known = ModelService.presets.contains { $0.url == entry?.url }
        _custom = State(initialValue: entry != nil && !known)
        if entry == nil, let usual = ModelService.presets.first(where: { $0.url != other?.url }) {
            _name = State(initialValue: usual.name)
            _url = State(initialValue: usual.url)
        }
    }

    private var place: String? { ModelService.address(url) }
    private var typed: String? {
        let value = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
    private var valid: Bool { place != nil && (typed != nil || saved) && other?.url != place }
    private var serviceName: String {
        custom ? Words.provider.otherCompatibleProvider : ModelService.presets.first { $0.url == place }.map(label) ?? Words.provider.otherCompatibleProvider
    }
    private func label(_ entry: ModelService.Preset) -> String {
        switch entry.id {
        case "zhipu": return L(entry.name, "Zhipu GLM")
        case "qwen": return L(entry.name, "Qwen")
        case "doubao": return L(entry.name, "Doubao (Volcengine)")
        default: return entry.name
        }
    }
    private func stopLookup() {
        lookup?.cancel()
        lookup = nil
        models = []
        message = ""
    }
    private func setAddress(_ text: String) {
        let previous = place
        url = text
        guard place != previous else { return }
        stopLookup()
        if !secret.isEmpty {
            secret = ""
            message = L("地址已更改，请重新填写密钥。", "The URL changed. Re-enter your API key.")
        }
        saved = place.map(keys.has) == true
    }
    private func select(_ preset: ModelService.Preset?) {
        custom = preset == nil
        if let preset, place == preset.url { return }
        name = preset.map(label) ?? ""
        model = ""
        setAddress(preset?.url ?? "")
    }
    private func getModels() {
        guard valid, let address = place, let key = typed ?? keys.read(address) else { message = Words.aiPrefs.missingApiKey; return }
        stopLookup()
        lookup = Task {
            do {
                let choices = try await ModelService.models(address, key: key)
                guard !Task.isCancelled, address == place else { return }
                models = Array(Set(choices.filter(Writing.isModel))).sorted()
                if models.isEmpty { message = Words.provider.noModels }
            } catch {
                guard !Task.isCancelled, address == place else { return }
                switch error as? Writing.Failure {
                case .signedOut: message = Words.provider.keyDenied
                case .missing: message = Words.provider.offline
                default: message = Words.provider.modelError
                }
            }
            lookup = nil
        }
    }
    private func save() {
        guard valid, let place, let key = typed ?? keys.read(place) else { message = Words.aiPrefs.missingApiKey; return }
        guard name.count <= 60 else { message = Words.provider.nameTooLong; return }
        guard Writing.isModel(model.trimmingCharacters(in: .whitespacesAndNewlines)) else { message = Words.provider.invalidModel; return }
        switch ModelService.entered(name: name, url: url, model: model, key: key, beside: [other].compactMap { $0 }) {
        case .failure(let error):
            message = L(error.why, "Check for duplicate names, or an API key in the name, URL or model.")
        case .success(let service):
            let next = WriterDraft.Option(service: service, key: typed)
            secret = ""
            submit(next)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Look.section) {
            Text(spare ? Words.provider.backupAi : Words.provider.primaryAi).font(Look.readingTitle)
            Text(L("密钥只存在这台 Mac 的钥匙串里，只发给这个服务。",
                   "Your key stays in this Mac’s Keychain and is sent only to this service."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 12) {
                GridRow {
                    Text(Words.provider.service)
                    Menu(serviceName) {
                        ForEach(ModelService.presets) { item in Button(label(item)) { select(item) } }
                        Divider()
                        Button(Words.provider.otherCompatibleProvider) { select(nil) }
                    }.fixedSize()
                }
                if custom {
                    GridRow {
                        Text(Words.provider.url)
                        TextField("https://…/v1", text: Binding(get: { url }, set: setAddress))
                            .autocorrectionDisabled().accessibilityLabel(Words.provider.serviceUrl)
                    }
                    GridRow { Text(Words.provider.name); TextField(Words.provider.optional, text: $name) }
                }
                GridRow {
                    Text(Words.provider.apiKey)
                    SecureField(saved ? L("已保存，不改就留空", "Saved. Leave blank to keep it") : "",
                                text: Binding(get: { secret }, set: { stopLookup(); secret = $0 }))
                        .disabled(place == nil || place == other?.url).accessibilityLabel(Words.provider.apiKey)
                }
                GridRow {
                    Text(Words.provider.modelName)
                    HStack {
                        TextField("", text: $model).accessibilityLabel(Words.provider.modelName).autocorrectionDisabled()
                        if lookup != nil { ProgressView().controlSize(.small) }
                        else if !models.isEmpty {
                            Menu(Words.provider.chooseModel) {
                                ForEach(models, id: \.self) { item in Button(item) { model = item } }
                            }.fixedSize()
                        }
                        Button(Words.provider.getModels, action: getModels).disabled(!valid || lookup != nil)
                    }
                }
            }
            Group {
                if !url.isEmpty && place == nil { Text(Words.provider.invalidURL) }
                else if place != nil && other?.url == place { Text(Words.provider.duplicateURL) }
                else if !message.isEmpty { Text(message) }
            }.font(Look.meta).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(Words.common.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(Words.aiPrefs.ok, action: save).keyboardShortcut(.defaultAction).disabled(!valid || model.isEmpty)
            }
        }.padding(20).frame(width: 488)
        .onAppear { saved = place.map(keys.has) == true }
        .onDisappear { lookup?.cancel(); secret = "" }
    }
}

struct WriterModelEditor: View {
    let option: WriterDraft.Option
    let submit: (WriterDraft.Option) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var value = ""
    @State private var choices = [String]()
    @State private var loading = false

    private func save(_ model: String?) {
        var next = option
        next.customModel = model
        submit(next)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset) {
            Text(Words.aiPrefs.modelFor(writerName: option.writer.name)).font(Look.rowTitle)
            HStack {
                TextField(Words.provider.modelName, text: $value).autocorrectionDisabled()
                if loading { ProgressView().controlSize(.small) }
                if !choices.isEmpty {
                    Menu(L("选择…","Choose…")) {
                        ForEach(choices, id: \.self) { name in Button(name) { value = name } }
                    }.fixedSize()
                }
            }
            if !value.isEmpty && !Writing.isModel(value) {
                Text(Words.provider.invalidModel).font(Look.meta).foregroundStyle(.secondary)
            }
            HStack {
                Button(Words.aiPrefs.useDefault) { save(nil) }.help(option.writer.usual)
                Spacer()
                Button(Words.common.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(Words.aiPrefs.ok) { save(value == option.writer.usual ? nil : value) }.keyboardShortcut(.defaultAction).disabled(!Writing.isModel(value))
            }
        }.padding(18).frame(width: 400).task(id: option.writer) {
            value = option.model
            loading = true
            let models: [String]
            switch option.writer {
            case .codex: models = await Codex.models()
            case .claude: models = ClaudeCode.models
            case .assistant(let provider): models = await provider.models()
            case .service: models = []
            }
            guard !Task.isCancelled else { return }
            var seen = Set<String>()
            choices = models.filter { Writing.isModel($0) && seen.insert($0).inserted }
            loading = false
        }
    }
}
