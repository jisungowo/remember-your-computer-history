import SwiftUI

struct DesktopAISettings: View {
    @ObservedObject var live: Live

    var body: some View {
        VStack(alignment: .leading, spacing: Look.section) {
            if let agents = live.agents()?.forDisplay {
                AssistantAccess(live: live, agents: agents)
            } else { Text(unavailable).foregroundStyle(.secondary) }
            if let summaries = live.summaries { WriterSettings(live: live, summaries: summaries) }
        }.disabled(live.transferring)
    }
}

private var unavailable: String {
    L("安装后才能接入 AI。", "Install Mac History to connect assistants.")
}

/// A step of the first run: what is asked, one line about it, and the choice.
struct StepHeading: View {
    let title: String, detail: String
    var body: some View {
        VStack(alignment: .leading, spacing: Look.compact) {
            Text(title).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
            Text(detail).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct FirstAssistants: View {
    @ObservedObject var live: Live
    let done: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Look.section) {
            StepHeading(title: L("哪些 AI 可以查你的记录？", "Which assistants can search your history?"), detail: Words.aiPrefs.searchPrivacy)
            if let agents = live.agents()?.forDisplay {
                AssistantAccess(live: live, agents: agents, done: done)
            } else {
                Text(unavailable).foregroundStyle(.secondary)
                Button(Words.common.continue, action: done)
            }
        }.disabled(live.transferring)
    }
}

private extension Agent {
    var title: String { isEnglish ? receiptName : name }
}
private extension Agents {
    var forDisplay: Self {
        var copy = self
        copy.englishReceipts = isEnglish
        return copy
    }
}

/// The assistants on this Mac, each with a box to tick. What is written where
/// is in docs/agents.md, and only what went wrong is worth a word here.
private struct AssistantAccess: View {
    @ObservedObject var live: Live
    let agents: Agents
    var done: (() -> Void)? = nil
    @State private var catalog: [Agents.Listing] = []
    @State private var proposal: Set<Agent>?
    @State private var refused: Set<Agent> = []
    @State private var silent: [Agent] = []
    @State private var busy = false
    @State private var more = false
    @State private var info = false
    @State private var trouble = false
    @State private var saved = false
    @State private var visible = false
    @State private var left = [String]()
    @State private var reopen = [Agent]()
    @State private var retry: [Agent: Bool] = [:]

    private var first: Bool { done != nil }
    private var found: [Agents.Listing] { catalog.filter(\.found) }
    private var others: [Agents.Listing] { catalog.filter { !$0.found } }
    private var columns: [GridItem] { Array(repeating: GridItem(.flexible(), alignment: .leading), count: 2) }

    private func refresh() {
        catalog = agents.catalog
        proposal = Agents.proposal(catalog, chosen: agents.kept.chosen, keeping: proposal, without: refused)
        silent = agents.withoutHint
        retry = retry.filter { agent, connect in catalog.contains { $0.agent == agent && $0.state == (connect ? .off : .on) } }
    }

    private func change(initial: Bool = false, requested: [Agent: Bool] = [:], _ work: @escaping @Sendable (Agents) -> Agents.Report) {
        guard !busy, !live.transferring else { return }
        busy = true
        Task {
            left = await Task.detached(priority: .userInitiated) { [agents] in work(agents) }.value.left
            live.changedOutside()
            refresh()
            if initial {
                if agents.kept.chosen {
                    saved = true
                    proposal = nil
                } else {
                    left.append(L("无法保存这次选择，请再试一次。", "Couldn’t save your choice. Try again."))
                }
            }
            for (agent, connect) in requested {
                let actual = catalog.first { $0.agent == agent }?.state
                if actual == (connect ? .off : .on) { retry[agent] = connect }
                else { retry[agent] = nil }
            }
            reopen = requested.keys.filter { agent in agent.restarts && catalog.contains { $0.agent == agent && $0.state == .on } }.sorted { $0.title < $1.title }
            busy = false
            if initial && first && visible && left.isEmpty && retry.isEmpty { done?() }
        }
    }

    private func accept(_ selected: Set<Agent>) {
        let list = Agent.allCases.filter(selected.contains)
        let expected = catalog
        change(initial: true, requested: Dictionary(uniqueKeysWithValues: list.map { ($0, true) })) { agents in
            let current = agents.catalog
            guard !agents.kept.chosen, current.allSatisfy({ item in
                expected.contains { $0.agent == item.agent && $0.state == item.state && $0.detection == item.detection }
            }) else {
                return Agents.Report(left: [L("可用的 AI 变了，请再看一遍。", "Available assistants changed. Review your selection again.")])
            }
            let result = agents.connect(list)
            agents.keep { $0.chosen = true }
            return result
        }
    }
    private func set(_ agent: Agent, _ connect: Bool) {
        if proposal != nil {
            if connect { proposal?.insert(agent); refused.remove(agent) }
            else { proposal?.remove(agent); refused.insert(agent) }
        } else {
            change(requested: [agent: connect]) { connect ? $0.connect(agent) : $0.disconnect(agent) }
        }
    }

    @ViewBuilder private func row(_ item: Agents.Listing) -> some View {
        let agent = item.agent
        if item.state == .unclear {
            Label(agent.title, systemImage: "questionmark.square").foregroundStyle(.secondary)
                .help(item.doubt ?? Words.aiPrefs.unverifiedConnection)
                .accessibilityValue(Words.aiPrefs.unverifiedConnection)
        } else {
            HStack(spacing: Look.compact) {
                Toggle(agent.title, isOn: Binding(get: { item.state == .on || proposal?.contains(agent) == true }, set: { set(agent, $0) }))
                    .toggleStyle(.checkbox).lineLimit(1)
                if let connect = retry[agent], proposal == nil {
                    Button(Words.provider.retry) { set(agent, connect) }.buttonStyle(.link).font(Look.meta)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: Look.compact) {
            Text(Words.aiPrefs.allowSearch).font(.callout.weight(.semibold))
            Button { info.toggle() } label: { Image(systemName: "info.circle") }
                .accessibilityLabel(Words.aiPrefs.aboutHistoryAccess).buttonStyle(.plain)
                .popover(isPresented: $info) {
                    VStack(alignment: .leading, spacing: Look.inset) {
                        Text(Words.aiPrefs.searchPrivacy)
                        Text(Words.aiPrefs.accessChanges)
                    }.fixedSize(horizontal: false, vertical: true).frame(width: 270, alignment: .leading).padding(14)
                }
            Spacer(minLength: 0)
            if busy { ProgressView().controlSize(.small) }
        }.foregroundStyle(.secondary).padding(.horizontal, Look.inset).frame(minHeight: 16)
    }

    private var grid: some View {
        Box {
            if found.isEmpty { Text(Words.aiPrefs.empty).foregroundStyle(.secondary).padding(Look.inset) }
            else {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(found, id: \.agent) { item in row(item) }
                }.padding(Look.inset)
            }
            if !first && !others.isEmpty {
                Line()
                DisclosureGroup(Words.aiPrefs.otherSupportedAssistants, isExpanded: $more) {
                    LazyVGrid(columns: columns, spacing: 9) {
                        ForEach(others, id: \.agent) { item in Text(item.agent.title).lineLimit(1) }
                    }.padding(.vertical, Look.compact)
                }.font(.callout).foregroundStyle(.secondary).padding(Look.inset)
            }
        }
    }
    @ViewBuilder private var messages: some View {
        ForEach(silent, id: \.self) { agent in
            let file = agents.hintFile(agent)
            HStack {
                Text(L("让 \(agent.title) 在需要时想起来查记录？", "Remind \(agent.title) to search your history when it helps?")).help(file)
                Spacer(minLength: 0)
                Button(L("不用", "Skip")) { change { store in store.keep { $0.declined.insert(agent.rawValue) }; return Agents.Report() } }
                Button(L("好", "OK")) { change { $0.addHint(agent, to: file) } }
            }.controlSize(.small).font(Look.meta).foregroundStyle(.secondary).padding(.horizontal, Look.inset)
        }
        let issues = left + catalog.compactMap(\.doubt).filter { !left.contains($0) }
        if !issues.isEmpty {
            HStack(spacing: Look.compact) {
                Label(L("有 \(issues.count) 处没设好", issues.count == 1 ? "1 thing couldn’t be set up" : "\(issues.count) things couldn’t be set up"), systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                Button(L("详情", "Details")) { trouble = true }.buttonStyle(.link)
                    .popover(isPresented: $trouble) {
                        ScrollView { Text(issues.joined(separator: "\n\n")).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(14) }
                            .frame(width: 320, height: min(260, CGFloat(issues.count) * 70 + 28))
                    }
            }.font(Look.meta).padding(.horizontal, Look.inset)
        }
        if !first && !reopen.isEmpty { ReopenNote(agents: reopen).padding(.horizontal, Look.inset) }
    }

    @ViewBuilder private var actions: some View {
        if let proposal {
            HStack {
                if !found.isEmpty { Button(Words.common.skip) { accept([]) } }
                Spacer()
                Button(first ? Words.common.continue : L("接入", "Connect")) { accept(proposal) }
                    .buttonStyle(.borderedProminent).disabled(proposal.isEmpty && !found.isEmpty)
            }.controlSize(first ? .large : .regular)
        } else if first {
            HStack {
                Spacer()
                Button(Words.common.continue) {
                    if !saved && !agents.kept.chosen && !catalog.contains(where: { $0.state == .on }) { accept([]) }
                    else { done?() }
                }.buttonStyle(.borderedProminent).controlSize(.large)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: first ? Look.section : Look.compact) {
            if !first { header }
            grid
            messages
            actions
        }.disabled(busy)
        .onAppear { visible = true; refresh() }
        .onDisappear { visible = false }
        .onChange(of: live.outside) { if !busy { refresh() } }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in if !busy { refresh() } }
    }
}

/// The one thing only the user can do.
struct ReopenNote: View {
    let agents: [Agent]
    /// Those that were connected and need it.
    @MainActor static func connected(_ live: Live) -> [Agent] {
        live.agents()?.catalog.filter { $0.state == .on && $0.agent.restarts }.map(\.agent) ?? []
    }
    var body: some View {
        let names = isEnglish ? agents.map(\.title).formatted(.list(type: .and).locale(interfaceLocale)) : agents.map(\.title).joined(separator: "、")
        Text(L("\(names) 要重新打开一次才能查。", "Reopen \(names) to start searching."))
            .font(Look.meta).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
