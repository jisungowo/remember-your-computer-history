import SwiftUI

struct FirstWriter: View {
    @ObservedObject var live: Live
    let done: () -> Void
    @State private var reopen = [Agent]()
    var body: some View {
        VStack(alignment: .leading, spacing: Look.section) {
            StepHeading(title: L("由哪个 AI 写摘要？", "Which AI should write summaries?"),
                        detail: L("每 15 分钟写一份短摘要，每 6 小时汇总一次。", "You get a short summary every 15 minutes and a recap every 6 hours."))
            if let summaries = live.summaries {
                WriterSettings(live: live, summaries: summaries, done: done)
            } else {
                Text(L("安装后才能写摘要。", "Install Mac History to get summaries.")).foregroundStyle(.secondary)
                Button(Words.common.continue, action: done)
            }
            if !reopen.isEmpty { ReopenNote(agents: reopen) }
        }.disabled(live.transferring)
        .onAppear { reopen = ReopenNote.connected(live) }
    }
}

private enum WriterLanguage {
    static let common = ["zh-Hans", "zh-Hant", "en", "ja", "ko", "es", "fr", "de"]
    static let others = Set(Locale.availableIdentifiers.compactMap { Locale(identifier: $0).language.languageCode?.identifier })
        .subtracting(["zh"] + common).sorted { title($0).localizedStandardCompare(title($1)) == .orderedAscending }
    static func title(_ code: String?) -> String {
        guard let code else { return Words.aiPrefs.systemDefault }
        return Locale(identifier: code).localizedString(forIdentifier: code) ?? code
    }
}

private struct WriterReview: Identifiable {
    let id = UUID()
    let draft: WriterDraft
    let destinations: [String]
    let notices: [String]
    init(_ draft: WriterDraft) {
        self.draft = draft
        destinations = draft.destinations
        notices = draft.notices
    }
    var title: String {
        guard let first = draft.primary else { return Words.aiPrefs.summaries }
        if draft.recipients.isEmpty, let service = draft.dropped.first { return L("不再使用 \(service.name)？", "Stop using \(service.name)?") }
        if !draft.was.enabled { return Words.aiPrefs.startAI(name: first.writer.name) }
        if draft.was.writer != first.writer { return Words.aiPrefs.switchAI(name: first.writer.name) }
        if let backup = draft.backup, draft.was.backup != backup.writer { return Words.aiPrefs.useBackup(name: backup.writer.name) }
        return L("更新摘要设置？", "Update summary settings?")
    }
}

struct WriterSettings: View {
    @ObservedObject var live: Live
    @ObservedObject var summaries: Summaries
    let done: (() -> Void)?
    @State private var draft: WriterDraft
    @State private var candidates: [Summaries.Candidate] = []
    @State private var problem = ""
    @State private var review: WriterReview?
    @State private var info = false
    @State private var fill = false
    private struct Editor: Identifiable {
        let id = UUID()
        let spare: Bool
        let service: Bool
    }
    @State private var editor: Editor?
    @State private var afterEdit: WriterReview?

    init(live: Live, summaries: Summaries, done: (() -> Void)? = nil) {
        self.live = live
        self.summaries = summaries
        self.done = done
        _draft = State(initialValue: WriterDraft(summaries))
    }
    private var first: Bool { done != nil }
    private func refresh() {
        draft = WriterDraft(summaries)
        candidates = summaries.candidates
    }
    private func reconcile() {
        if !draft.isCurrent(summaries) {
            if editor != nil || review != nil || first { problem = WriterDraft.changed }
            editor = nil
            afterEdit = nil
            review = nil
            refresh()
        } else { candidates = summaries.candidates }
    }
    private func edit(_ spare: Bool, service: Bool) {
        problem = ""
        editor = Editor(spare: spare, service: service)
    }
    private func stage(_ option: WriterDraft.Option?, spare: Bool) {
        problem = ""
        var next = draft
        next.set(option, spare: spare)
        if first { draft = next } else {
            let ask = WriterReview(next)
            if ask.notices.isEmpty { apply(ask) } else if editor != nil { afterEdit = ask } else { review = ask }
        }
        editor = nil
    }
    private func start() {
        guard draft.primary != nil else { return }
        var next = draft
        next.enable = true
        review = WriterReview(next)
    }
    private func apply(_ ask: WriterReview) {
        guard !live.transferring else { return }
        review = nil
        if let issue = ask.draft.apply(to: summaries, confirmed: ask.destinations) {
            if !draft.isCurrent(summaries) { refresh() }
            problem = issue
        } else {
            problem = ""
            refresh()
            if summaries.enabled { summaries.tick() }
            done?()
        }
    }
    private func setLanguage(_ value: String?) {
        summaries.language = value
        refresh()
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            Text(title).fixedSize()
            Spacer(minLength: 4)
            content()
        }.padding(.horizontal, Look.inset).frame(minHeight: 35)
    }
    private var language: some View {
        Menu(WriterLanguage.title(draft.language)) {
            Button(Words.aiPrefs.systemDefault) { setLanguage(nil) }
            ForEach(WriterLanguage.common, id: \.self) { code in
                Button(WriterLanguage.title(code)) { setLanguage(code) }
            }
            Menu(Words.aiPrefs.otherLanguages) {
                ForEach(WriterLanguage.others, id: \.self) { code in
                    Button(WriterLanguage.title(code)) { setLanguage(code) }
                }
            }
        }.lineLimit(1).fixedSize()
    }

    /// Those that can be used here, and one that was chosen and cannot any more.
    private var usable: [Summaries.Candidate] {
        candidates.filter { $0.status == .detected || $0.status == .configured || $0.writer == draft.primary?.writer || $0.writer == draft.backup?.writer }
    }
    private func choose(_ spare: Bool) -> some View {
        let current = draft.option(spare)
        let title = current?.writer.name ?? (spare ? Words.common.none : Words.common.chooseAI)
        return Menu {
            if spare {
                Button(Words.common.none) {
                    if current != nil || summaries.backupUnread { stage(nil, spare: true) }
                }
                Divider()
            }
            ForEach(usable.filter { !spare || $0.writer != draft.primary?.writer }, id: \.writer) { candidate in
                Button {
                    let selection = draft.option(!spare)?.writer == candidate.writer ? draft.option(!spare) : WriterDraft.Option(candidate.writer, from: summaries)
                    if current?.writer != candidate.writer { stage(selection, spare: spare) }
                } label: {
                    if current?.writer == candidate.writer { Label(candidate.writer.name, systemImage: "checkmark") }
                    else { Text(candidate.writer.name) }
                }.disabled(candidate.status == .notFound || candidate.status == .missingKey)
            }
            Divider()
            Button(Words.common.useKey) { edit(spare, service: true) }
        } label: {
            Text(title).lineLimit(1).truncationMode(.middle)
        }.fixedSize().frame(maxWidth: 208, alignment: .trailing).help(title)
    }

    private func detail(_ item: WriterDraft.Option, spare: Bool) -> some View {
        let old = candidates.first { $0.writer == item.writer }
        return Group {
            if let old, old.status == .notFound || (old.status == .missingKey && item.key == nil) {
                Text(old.status == .notFound ? L("这台 Mac 上没找到 \(item.writer.name)", "\(item.writer.name) wasn’t found on this Mac") : Words.aiPrefs.missingApiKey)
                    .foregroundStyle(.orange).font(Look.meta).padding(.horizontal, Look.inset).padding(.bottom, Look.compact)
            }
            Line()
            row(spare ? Words.aiPrefs.backupModel : Words.common.model) {
                Button { edit(spare, service: item.service != nil) } label: {
                    HStack(spacing: Look.compact) {
                        Text(item.model.isEmpty ? Words.aiPrefs.defaultLabel : item.model).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium))
                    }.foregroundStyle(.secondary).contentShape(Rectangle())
                }.buttonStyle(.plain).help(Words.aiPrefs.changeModel)
            }
        }
    }

    private func radio(_ text: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: Look.compact) {
                Image(systemName: selected ? "record.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                Text(text).lineLimit(2)
                Spacer(minLength: 0)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
    private var firstChoices: some View {
        Box {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                ForEach(usable.filter { $0.status == .detected || $0.status == .configured }, id: \.writer) { item in
                    radio(item.writer.name, selected: draft.primary?.writer == item.writer) {
                        stage(WriterDraft.Option(item.writer, from: summaries), spare: false)
                    }
                }
                radio(draft.primary?.service?.name ?? Words.common.useKey, selected: draft.primary?.service != nil) {
                    edit(false, service: true)
                }
            }.padding(Look.inset)
        }
    }

    private var header: some View {
        HStack(spacing: Look.compact) {
            Text(Words.aiPrefs.summaries).font(.callout.weight(.semibold))
            Button { info.toggle() } label: { Image(systemName: "info.circle") }
                .accessibilityLabel(Words.aiPrefs.whatIsSent).buttonStyle(.plain)
                .popover(isPresented: $info) {
                    VStack(alignment: .leading, spacing: Look.inset) {
                        Text(Words.aiPrefs.sharedData)
                        Text(Words.aiPrefs.extraUse)
                    }.fixedSize(horizontal: false, vertical: true).frame(width: 270, alignment: .leading).padding(14)
                }
            Spacer(minLength: 0)
        }.foregroundStyle(.secondary).padding(.horizontal, Look.inset)
    }
    private var form: some View {
        VStack(alignment: .leading, spacing: Look.compact) {
            header
            Box {
                if summaries.chose != nil || summaries.enabled {
                    row(Words.aiPrefs.automaticSummaries) {
                        Toggle(Words.aiPrefs.automaticSummaries, isOn: Binding(get: { summaries.enabled }, set: { on in
                            if on { start() }
                            else { summaries.enabled = false; refresh() }
                        })).toggleStyle(.switch).labelsHidden().controlSize(.small)
                    }
                    Line()
                }
                row(Words.aiPrefs.primary) { choose(false) }
                if let primary = draft.primary {
                    detail(primary, spare: false)
                    Line()
                    row(Words.aiPrefs.backup) { choose(true) }
                    if let backup = draft.backup { detail(backup, spare: true) }
                    Line()
                    row(Words.common.language) { language }
                }
            }
            if summaries.enabled && summaries.chose != nil {
                Box { SettingRow(title: Words.catchup.pastActivity) { fill = true } }.padding(.top, Look.inset)
            }
        }
    }

    private var firstActions: some View {
        HStack {
            if !summaries.enabled && summaries.chose == nil {
                Button(Words.common.skip) {
                    guard draft.isCurrent(summaries) else { reconcile(); return }
                    summaries.skip()
                    refresh()
                    done?()
                }
            }
            Spacer()
            Button(Words.common.continue) { if summaries.enabled { done?() } else { start() } }
                .disabled(draft.primary == nil).buttonStyle(.borderedProminent)
        }.controlSize(.large)
    }

    private func confirmation(_ ask: WriterReview) -> some View {
        WriterConfirmation(title: ask.title, notices: ask.notices, starts: ask.draft.enable && !ask.draft.was.enabled, busy: live.transferring,
                           cancel: { review = nil }, agree: { apply(ask) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset) {
            WriterStatus(summaries: summaries)
            if first { firstChoices } else { form }
            if !problem.isEmpty { Text(problem).foregroundStyle(.orange).font(Look.meta) }
            if first { firstActions.padding(.top, Look.compact) }
        }
        .onAppear(perform: reconcile)
        .onChange(of: summaries.agreed) { reconcile() }
        .onChange(of: summaries.language) { reconcile() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reconcile() }
        .sheet(item: $editor, onDismiss: {
            if let next = afterEdit { afterEdit = nil; review = next }
        }) { item in
            if item.service {
                WriterServiceEditor(keys: summaries.keys, draft: draft, spare: item.spare) { next in
                    stage(next, spare: item.spare)
                }
            } else if let old = draft.option(item.spare) {
                WriterModelEditor(option: old) { stage($0, spare: item.spare) }
            }
        }
        .sheet(item: $review) { confirmation($0) }
        .sheet(isPresented: $fill) { DesktopBackfill(live: live) }
    }
}

/// A question, who gets it, and two buttons.
struct WriterConfirmation: View {
    let title: String, notices: [String], starts: Bool, busy: Bool
    let cancel, agree: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: Look.inset) {
            Text(title).font(.headline).fixedSize(horizontal: false, vertical: true)
            ForEach(notices, id: \.self) { Text($0).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button(Words.common.cancel, action: cancel).keyboardShortcut(.cancelAction)
                Button(starts ? L("开始", "Start") : L("好", "OK"), action: agree).keyboardShortcut(.defaultAction).disabled(busy)
            }.padding(.top, Look.compact)
        }.padding(20).frame(width: 380)
    }
}
