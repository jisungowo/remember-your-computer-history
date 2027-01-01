import SwiftUI

/// A settings sheet keeps its own receipts across tab changes. A new
/// sheet starts clean. The setup flow owns a separate receipt.
@MainActor @Observable final class AssistantFeedback {
    var left = [String]()
    var reopen = [Agent]()
    var retry: [Agent: Bool] = [:]
}

/// Setup and Settings share the same lookup, including the initial disk
/// access needed to locate the installed app. Neither opens a second scan.
struct DesktopAISettings: View {
    @ObservedObject var live: Live
    var done: (() -> Void)? = nil
    @State var feedback = AssistantFeedback()
    @State private var agents: Agents?
    @State private var asked = false

    var body: some View {
        VStack(alignment: .leading, spacing: Look.section) {
            if done != nil {
                StepHeading(title: L("哪些 AI 可以查你的记录？", "Which assistants can search your history?"))
            }
            if let agents {
                AssistantAccess(live: live, agents: agents, done: done, feedback: feedback)
            } else if asked {
                Text(unavailable).foregroundStyle(.secondary)
                if let done { Button(Words.common.continue, action: done) }
            } else {
                ProgressView().controlSize(.small).padding(Look.inset)
            }
            if done == nil, let summaries = live.summaries { WriterSettings(live: live, summaries: summaries) }
        }
        .disabled(live.transferring)
        .task {
            let result = await live.inspectAgents { $0 }
            guard !Task.isCancelled else { return }
            agents = result?.forDisplay
            asked = true
        }
    }
}

private var unavailable: String {
    L("安装后才能接入 AI。", "Install Mac History to connect assistants.")
}

/// What a step of the first run asks.
struct StepHeading: View {
    let title: String
    var body: some View {
        Text(title).font(.title2.bold()).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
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
    @State private var seen: Seen?
    private var catalog: [Agents.Listing] { seen?.catalog ?? [] }
    @State private var proposal: Set<Agent>?
    @State private var refused: Set<Agent> = []
    private var silent: [(agent: Agent, file: String)] { seen?.silent ?? [] }
    @State private var looking: Task<Void, Never>?
    fileprivate typealias Seen = Agents.Seen
    private var busy: Bool { live.assistantEdits.busy }
    @State private var trouble = false
    @State private var saved = false
    @State private var visible = false
    let feedback: AssistantFeedback

    private var first: Bool { done != nil }
    private var found: [Agents.Listing] { catalog.filter(\.found) }
    private var columns: [GridItem] { Array(repeating: GridItem(.flexible(), alignment: .leading), count: 2) }

    private func show(_ seen: Seen) {
        self.seen = seen
        proposal = Agents.proposal(catalog, chosen: seen.chosen, keeping: proposal, without: refused)
        feedback.retry = feedback.retry.filter { agent, connect in catalog.contains { $0.agent == agent && $0.state == (connect ? .off : .on) } }
        feedback.reopen.removeAll { agent in !catalog.contains { $0.agent == agent && $0.state == .on } }
    }
    /// What is on this Mac and in the settings of others is looked up aside.
    /// What was found last time is shown until then.
    private func look() {
        looking?.cancel()
        let revision = live.outside
        looking = Task {
            guard let seen = await live.assistantEdits.listings.read(agents),
                  !Task.isCancelled, !busy, live.outside == revision else { return }
            show(seen)
            live.assistantEdits.last = seen
        }
    }

    private func change(initial: Bool = false, requested: [Agent: Bool] = [:], _ work: @escaping @Sendable (Agents) -> Agents.Report) {
        guard !busy, !live.transferring else { return }
        live.assistantEdits.busy = true
        looking?.cancel()
        Task {
            let report = await live.editAssistants { [agents] in work(agents) }
            // A previous activation can still be blocked in a directory
            // lookup. Read back this edit independently. If a second client
            // changes settings meanwhile, only repeat the read, never the edit.
            var revision: Int, result: Seen
            repeat {
                revision = live.outside
                result = await Task.detached(priority: .userInitiated) { [agents] in Agents.Seen(agents) }.value
            } while revision != live.outside
            show(result)
            live.assistantEdits.last = result
            // Publish the error, retry controls and checked values in one turn.
            feedback.left = report.left
            live.assistantEdits.readbackVersion = revision + 1
            if initial {
                if result.chosen {
                    saved = true
                    proposal = nil
                } else {
                    feedback.left.append(L("无法保存这次选择，请再试一次。", "Couldn’t save your choice. Try again."))
                }
            }
            var reopen = [Agent]()
            for (agent, connect) in requested {
                let actual = result.catalog.first { $0.agent == agent }?.state
                feedback.retry[agent] = actual == (connect ? .off : .on) ? connect : nil
                if connect && agent.restarts && actual == .on { reopen.append(agent) }
            }
            feedback.reopen = reopen.sorted { $0.title < $1.title }
            live.assistantEdits.busy = false
            live.changedOutside()
            if initial && first && visible && feedback.left.isEmpty && feedback.retry.isEmpty { done?() }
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
                if let connect = feedback.retry[agent], proposal == nil {
                    Button(Words.provider.retry) { set(agent, connect) }.buttonStyle(.link).font(Look.meta)
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: Look.compact) {
            Text(Words.aiPrefs.allowSearch).font(.callout.weight(.semibold))
            Spacer(minLength: 0)
            if busy { ProgressView().controlSize(.small) }
        }.foregroundStyle(.secondary).padding(.horizontal, Look.inset).frame(minHeight: 16)
    }

    private var grid: some View {
        Box {
            if seen == nil { ProgressView().controlSize(.small).padding(Look.inset) }
            else if found.isEmpty { Text(Words.aiPrefs.empty).foregroundStyle(.secondary).padding(Look.inset) }
            else {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(found, id: \.agent) { item in row(item) }
                }.padding(Look.inset).disabled(busy)
            }
            // Editing a connection locks the other edits, never this read-only list.
            if !first {
                OtherAssistants(items: catalog.filter { !$0.found }.map(\.agent), columns: columns)
            }
        }
    }
    @ViewBuilder private var messages: some View {
        ForEach(silent, id: \.agent) { agent, file in
            HStack {
                Text(L("让 \(agent.title) 在需要时想起来查记录？", "Remind \(agent.title) to search your history when it helps?")).help(file)
                Spacer(minLength: 0)
                Button(L("不用", "Skip")) { change { store in store.keep { $0.declined.insert(agent.rawValue) }; return Agents.Report() } }
                Button(L("好", "OK")) { change { $0.addHint(agent, to: file) } }
            }.controlSize(.small).font(Look.meta).foregroundStyle(.secondary).padding(.horizontal, Look.inset)
                .disabled(busy)
        }
        let issues = feedback.left + catalog.compactMap(\.doubt).filter { !feedback.left.contains($0) }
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
        if !first && !feedback.reopen.isEmpty { ReopenNote(agents: feedback.reopen).padding(.horizontal, Look.inset) }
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
                    if !saved && seen?.chosen == false && !catalog.contains(where: { $0.state == .on }) { accept([]) }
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
            if seen != nil { actions.disabled(busy) }
        }
        .onAppear {
            visible = true
            if let last = live.assistantEdits.last { show(last) }
            if !busy { look() }
        }
        .onDisappear { visible = false; looking?.cancel() }
        // A returning tab can reuse the edit's readback. Any intervening
        // external change, including app activation, needs a fresh listing.
        .onChange(of: live.outside) { _, version in
            guard visible, !busy else { return }
            if version == live.assistantEdits.readbackVersion, let last = live.assistantEdits.last {
                show(last)
            } else { look() }
        }
    }
}

/// Expanding the list needs no scan or update to the connection controls.
private struct OtherAssistants: View {
    let items: [Agent]
    let columns: [GridItem]
    @State private var expanded = false

    var body: some View {
        if !items.isEmpty {
            Line()
            More(text: Words.aiPrefs.otherSupportedAssistants, open: expanded) { expanded.toggle() }
                .accessibilityValue(expanded ? Words.history.expanded : Words.history.collapsed)
            if expanded {
                LazyVGrid(columns: columns, spacing: 9) {
                    ForEach(items, id: \.self) { item in Text(item.title).lineLimit(1) }
                }.font(.callout).foregroundStyle(.secondary).padding(.horizontal, Look.inset).padding(.bottom, Look.inset)
            }
        }
    }
}

/// The one thing only the user can do.
struct ReopenNote: View {
    let agents: [Agent]
    var message: String {
        let names = isEnglish ? agents.map(\.title).formatted(.list(type: .and).locale(interfaceLocale)) : agents.map(\.title).joined(separator: "、")
        return L("\(names) 要重新打开一次才能查。", "Reopen \(names) to start searching.")
    }
    var body: some View {
        Text(message)
            .font(Look.meta).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
