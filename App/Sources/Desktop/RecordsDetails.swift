import SwiftUI

// show 的偏移和长度都是 Unicode scalar 数，不能用 String.count 或 UTF-16 长度翻页。
struct RecordInspector: View {
    let store: DesktopStore
    let hit: Hit, term: String
    @State private var data: RecordDetail?
    @Bindable var position: RecordPosition
    private var field: String { position.field }
    private var start: Int { position.start }
    @State private var value = ""
    @State private var error = ""
    @State private var busy = true
    @State private var trial = 0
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
                    fieldBar
                    if !busy && error.isEmpty { reading }
                } else if hit.isClipboard {
                    Text(hidden ? Words.history.hiddenContent : hit.placeholder).foregroundStyle(.secondary)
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
        .frame(minHeight:busy ? position.inspectorHeight : nil, alignment:.topLeading)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
            if !busy && error.isEmpty && height > 0 { position.inspectorHeight = height }
        }
        .task(id:pageKey) { await load() }
        .onDisappear { position.visible = nil }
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
            Text(Words.details.countChars(count: total)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            if total > 0 && !RecordDetail.redacted(value) {
                Button { store.source.copyField(shown, field, store:store) } label: {
                    Image(systemName:"doc.on.doc").frame(width:18,height:18)
                }.buttonStyle(.plain).help(Words.details.copyEntireFieldC).accessibilityLabel(Words.details.copyAll)
            }
        }.font(.callout)
    }
    private var fieldBinding: Binding<String> {
        Binding(get:{ field },set:{ new in
            guard field != new else { return }
            position.start = 0; position.field = new; value = ""; busy = true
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
        guard position.compact && tree else { return value }
        return value.components(separatedBy:"\n").map { String($0.drop(while: { $0 == "\t" })) }.joined(separator:"\n")
    }
    @ViewBuilder private var reading: some View {
        if tree {
            Toggle(Words.details.hideIndentation,isOn:$position.compact).font(.caption).controlSize(.mini)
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
    private func go(_ offset:Int) {
        position.start = offset; busy = true; value = ""
        store.scrollTo(hit.id)
    }
    private var source: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Button { position.sourceOpen.toggle() } label: {
                    HStack(spacing:5) {
                        Image(systemName:position.sourceOpen ? "chevron.down" : "chevron.right").font(.system(size:9,weight:.medium))
                        Text(Words.details.source)
                    }
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                Button(Words.details.copyReference) { store.copy(hit.ref,Words.history.referenceCopied) }.buttonStyle(.link)
            }
            if position.sourceOpen {
                RecordSourceInfo(hit:hit,data:data,field:field)
            }
        }.font(.caption)
    }

    @MainActor private func load() async {
        error = ""; busy = true
        do {
            if data == nil {
                let result = try await store.source.detail(hit.id)
                try Task.checkCancellation()
                self.data = result
                let all = result.hit.fieldOrder
                guard !hit.hidden, !result.hit.hidden, let key = all.first else { busy = false; return }
                // On a remount the field and its Unicode scalar offset already
                // belong to this same verified record. Read that page again.
                if !all.contains(field) {
                    if let match, all.contains(match.field) {
                        position.field = match.field
                        let n = result.hit.fields[match.field] ?? 0
                        position.start = n <= Self.step ? 0 : max(0, match.offset - 64)
                    } else {
                        position.field = key
                        position.start = 0
                    }
                    return
                }
            }
            guard let data else { throw DesktopQuery.Failure.invalid }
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
            position.visible = start..<end
            busy = false
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription; busy = false
        }
    }
}

/// Where a record comes from, as it was kept.
struct RecordSourceInfo: View {
    let hit: Hit, data: RecordDetail?, field: String
    private var shown: Hit { data?.hit ?? hit }
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            Text(HistoryDay.full(hit.day) + "　" + HistoryDay.clocks(hit.sec) + "　" + App.name(hit.app))
            if hit.isClipboard, let writer = data?.writer, !writer.isEmpty { Text(Words.details.clipboardSource + writer) }
            if !shown.title.isEmpty && field != "title" { Text(shown.title).lineLimit(3) }
            if !shown.url.isEmpty && field != "url" { Text(shown.url).lineLimit(3) }
            Text([hit.kind,hit.route,hit.app].filter { !$0.isEmpty }.joined(separator:" · "))
            if !hit.marks.isEmpty { Text(hit.marks.joined(separator:" · ")) }
            if let data {
                if data.lostFrame { Text(L("无法还原完整界面", "Full screen could not be reconstructed")) }
                if !data.missing.isEmpty {
                    Text(L("未记录　", "Not recorded · ") + data.missing.joined(separator: ", "))
                }
                if let session = data.session { sessionInfo(session) }
            }
            Text(String(shown.ref.split(separator: "/", maxSplits: 1).last ?? "")).font(.system(size:10,design:.monospaced))
        }.textSelection(.enabled).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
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
}
