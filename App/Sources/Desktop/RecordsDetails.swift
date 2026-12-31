import SwiftUI

// show 的偏移和长度都是 Unicode scalar 数，不能用 String.count 或 UTF-16 长度翻页。
struct RecordInspector: View {
    @ObservedObject var store: DesktopStore
    let hit: Hit, term: String, clips: Bool
    @State private var data: RecordDetail?
    @State private var field = ""
    @State private var start = 0
    @State private var value = ""
    @State private var error = ""
    @State private var busy = true
    @State private var trial = 0
    @State private var sourceOpen = false
    @State private var compact = true
    private var shown: Hit { data?.hit ?? hit }
    private var total: Int { shown.fields[field] ?? 0 }
    private var end: Int { start + value.unicodeScalars.count }
    private var hidden:Bool { hit.hidden || shown.hidden }
    private var keys: [String] { hidden ? [] : shown.fieldOrder }
    private static let step = 1200
    private var pageKey: String { "\(field)/\(start)/\(trial)" }
    private var match: Hit? { store.records.match?.id == hit.id ? store.records.match : nil }

    var body: some View {
        VStack(alignment:.leading,spacing:8) {
            if data != nil {
                if !keys.isEmpty {
                    if !clips || keys.count > 1 { fieldBar }
                    if !busy && error.isEmpty { reading }
                } else if hit.isClipboard {
                    Text(hidden ? Words.history.hiddenContent : hit.placeholder).foregroundStyle(.secondary)
                } else {
                    Text(Words.details.onlyTheActionAndTimeWere).foregroundStyle(.secondary)
                }
            }
            if busy {
                HStack(spacing:7) { ProgressView().controlSize(.small); Text(Words.history.loading).foregroundStyle(.secondary) }.font(.callout)
            }
            if !error.isEmpty {
                HStack {
                    Text(error).foregroundStyle(.secondary)
                    Button(Words.provider.retry) { trial += 1 }.buttonStyle(.link)
                }.font(.callout)
            }
            if !hidden { source }
        }.padding(Look.inset)
        .task(id:pageKey) { await load() }
        .onDisappear { if store.source.activeField?.ref == hit.id { store.source.activeField = nil } }
    }
    private var fieldBar: some View {
        HStack(spacing:7) {
            let primary = keys.filter { ["screen","on_screen","full_screen","edit","editor","input","committed","clipboard"].contains($0) }
            if primary.count > 1 && primary.contains(field) && (!isEnglish || primary.count <= 2) {
                Picker("",selection:fieldBinding) {
                    ForEach(primary,id:\.self) { key in Text(Hit.names[key] ?? key).tag(key) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize().controlSize(.small)
                if keys.count > primary.count { fieldsMenu(icon:true) }
            } else if keys.count > 1 {
                fieldsMenu(icon:false)
            } else {
                Text(Hit.names[field] ?? field).fontWeight(.medium)
            }
            Spacer(minLength:0)
            if !clips {
                Text(Words.details.countChars(count: total)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
            if total > 0 && !RecordDetail.redacted(value) && (!clips || field != "clipboard") {
                Button { store.source.copyField(shown, field, store:store) } label: {
                    Image(systemName:"doc.on.doc").frame(width:18,height:18)
                }.buttonStyle(.plain).help(Words.details.copyEntireFieldC).accessibilityLabel(Words.details.copyAll)
            }
        }.font(.callout)
    }
    private var fieldBinding: Binding<String> {
        Binding(get:{ field },set:{ new in
            guard field != new else { return }
            start = 0; field = new; value = ""; busy = true
        })
    }
    private func fieldsMenu(icon:Bool) -> some View {
        Menu {
            Picker(Words.details.field,selection:fieldBinding) {
                ForEach(keys,id:\.self) { key in
                    Text(Words.details.hitnameskeyShownfieldskey(hitNamesKey: "\(Hit.names[key] ?? key)", shownFieldsKey: "\(shown.fields[key] ?? 0)")).tag(key)
                }
            }.pickerStyle(.inline).labelsHidden()
        } label: {
            if icon { Image(systemName:"ellipsis.circle") }
            else { Text(Hit.names[field] ?? field) }
        }.fixedSize().controlSize(.small).help(Words.details.showAllFields)
    }
    private var tree:Bool { ["screen","on_screen","full_screen"].contains(field) && value.contains("\t") }
    private var displayed:String {
        if value == "\n" || value == "\r" { return "↵" }
        guard compact && tree else { return value }
        return value.components(separatedBy:"\n").map { String($0.drop(while: { $0 == "\t" })) }.joined(separator:"\n")
    }
    @ViewBuilder private var reading: some View {
        if tree {
            Toggle(Words.details.hideIndentation,isOn:$compact).font(.caption).controlSize(.mini)
                .help(Words.details.copiesKeepTheOriginalIndentation)
        }
        if !value.isEmpty {
            marked(displayed,term).lineSpacing(2.5).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                .frame(maxWidth:.infinity,alignment:.leading)
                .padding(9).background(Color(nsColor:.textBackgroundColor).opacity(0.87),in:RoundedRectangle(cornerRadius:6))
        } else if total == 0 {
            Text(field == "editor" ? Words.details.textFieldCleared : Words.details.emptyField).font(.callout).foregroundStyle(.secondary)
        }
        if start > 0 || end < total {
            HStack(spacing:12) {
                Button(Words.details.previous) { go(max(0,start-Self.step)) }.disabled(start == 0)
                Text(Words.details.startEndTotal(end: "\(end.formatted())", start: "\((start+1).formatted())", total: "\(total.formatted())"))
                    .monospacedDigit().foregroundStyle(.secondary)
                Button(Words.details.next) { go(end) }.disabled(end >= total || value.isEmpty)
                Spacer()
                if start > 0 { Button(Words.details.start) { go(0) }.buttonStyle(.link) }
            }.controlSize(.small).font(.caption)
        }
    }
    private func go(_ position:Int) {
        start = position; busy = true; value = ""
        store.scrollTo(hit.id)
    }
    private var note: String? {
        switch field {
        case "on_screen": return Words.details.textVisibleOnTheScreenAt
        case "full_screen": return Words.details.reconstructedFromSnapshotsAndMayInclude
        case "screen" where shown.mode == "rowEdits": return Words.details.onlyNewAndChangedLinesWere
        case "edit","editor": return Words.details.theTextFieldDoesNotShow
        case "input","committed": return Words.details.submittedTextMayDifferFromThe
        case "command": return Words.details.theKeystrokeWasRecordedTheApp
        case "clipboard" where hit.truncated: return Words.details.onlyPartOfTheOriginalContent
        default: return nil
        }
    }
    private var source: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Button { sourceOpen.toggle() } label: {
                    HStack(spacing:5) {
                        Image(systemName:sourceOpen ? "chevron.down" : "chevron.right").font(.system(size:9,weight:.medium))
                        Text(Words.details.source)
                    }
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                if clips { Text(Words.details.countChars(count: total)).foregroundStyle(.secondary) }
                Spacer()
                Button(Words.details.copyReference) { store.copy(hit.ref,Words.history.referenceCopied) }.buttonStyle(.link)
            }
            if sourceOpen {
                VStack(alignment:.leading,spacing:4) {
                    if let note { Text(note).fixedSize(horizontal:false,vertical:true) }
                    Text(HistoryDay.full(hit.day) + "　" + HistoryDay.clocks(hit.sec) + "　" + App.name(hit.app))
                    if hit.isClipboard {
                        let writer = data?.writer ?? ""
                        Text(writer.isEmpty ? Words.details.clipboardSourceUnknownOnlyTheActive : Words.details.clipboardSource + writer)
                    }
                    if !shown.title.isEmpty && field != "title" { Text(shown.title).lineLimit(3) }
                    if !shown.url.isEmpty && field != "url" { Text(shown.url).lineLimit(3) }
                    Text([hit.kind,hit.route,hit.app].filter { !$0.isEmpty }.joined(separator:" · "))
                    if hit.missed > 0 { Text(Words.details.missedClipboardChangesHitmissed(hitMissed: "\(hit.missed)")) }
                    if !hit.marks.isEmpty { Text(hit.marks.joined(separator:" · ")) }
                    if let data {
                        if data.lostFrame { Text(L("无法还原完整界面", "Full screen could not be reconstructed")) }
                        if shown.truncated && field != "clipboard" { Text(Words.details.onlyPartOfTheOriginalContent) }
                        if !data.missing.isEmpty {
                            Text(L("未记录　", "Not recorded · ") + data.missing.joined(separator: ", "))
                        }
                        if let session = data.session { sessionInfo(session) }
                    }
                    Text(String(shown.ref.split(separator: "/", maxSplits: 1).last ?? "")).font(.system(size:10,design:.monospaced))
                }.textSelection(.enabled).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }.font(.caption)
    }

    private func sessionInfo(_ session: RecordDetail.Session) -> some View {
        let start = session.started.formatted(date: .numeric, time: .standard)
        let version = [session.version, session.build.map { "(\($0))" }].compactMap { $0 }.joined(separator: " ")
        return VStack(alignment: .leading, spacing: 4) {
            Text(L("会话　", "Session · ") + session.id)
            Text(L("开始时间　", "Started · ") + start)
            if !version.isEmpty { Text(L("记录器版本　", "Recorder version · ") + version) }
            if let previous = session.previous {
                Text(L("上一会话　", "Previous session · ") + previous)
                if let gap = session.breakSeconds, gap >= 0 {
                    let seconds = gap.formatted(.number.precision(.fractionLength(0...2)))
                    Text(L("更新间隔约 \(seconds) 秒", "Update gap about \(seconds) s"))
                }
            }
        }
    }

    @MainActor private func load() async {
        error = ""; busy = true
        do {
            guard let data else {
                let result = try await store.source.detail(hit.id)
                try Task.checkCancellation()
                self.data = result
                let all = result.hit.fieldOrder
                guard !hit.hidden, !result.hit.hidden, let key = all.first else { busy = false; return }
                if let match, all.contains(match.field) {
                    // find 的偏移指向预览开头。能放下一页时从头看，长文保留命中前后的上下文。
                    field = match.field
                    let n = result.hit.fields[field] ?? 0
                    start = n <= Self.step ? 0 : max(0, match.offset - 64)
                } else {
                    field = key
                }
                return
            }
            let text: String
            if start == 0, let cached = data.values[field], cached.unicodeScalars.count >= min(Self.step,total) {
                text = cached
            } else {
                let detail = try await RecordDetail.read(hit.ref, field:field, offset:start)
                try Task.checkCancellation()
                guard let part = detail.values[field] else { throw DesktopQuery.Failure.invalid }
                text = part
            }
            value = String(text.unicodeScalars.prefix(Self.step))
            store.source.activeField = (hit.id, field)
            busy = false
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription; busy = false
        }
    }
}
