import SwiftUI

struct StatsPage: View {
    @ObservedObject var store: DesktopStore
    @ObservedObject private var source: StatsSource
    init(store: DesktopStore) { self.store = store; source = store.stats }

    var body: some View {
        if let period = source.shown(store) {
            content(period)
        } else if store.interval.lowerBound >= store.now {
            message(Words.statistics.thisTimeIsInTheFuture)
        } else if let issue = source.issue, source.request == StatsRequest(store) {
            VStack(spacing:8) {
                message(Words.statistics.couldnTLoadStatistics, issue)
                Button(Words.provider.retry) { store.reload() }
            }
        } else {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text(Words.statistics.loadingStatistics).foregroundStyle(.secondary)
            }.padding(.top,42).frame(maxWidth:.infinity)
        }
    }

    @ViewBuilder private func content(_ p: StatPeriod) -> some View {
        let noActions = p.counts.values.allSatisfy { $0 == 0 } && p.clips == 0
        let hasDuration = p.present > 0 || p.away > 0
        if !hasDuration && noActions {
            let reason = p.missingThroughout(p.span)
            message(reason?.title ?? Words.statistics.noStatisticsAvailable)
        } else {
            VStack(spacing: Look.section) {
                if hasDuration {
                    HStack(alignment:.top, spacing:6) {
                        figure(usageTime(p.present), Words.statistics.active)
                        figure(usageTime(p.longest), Words.statistics.longestSession)
                        figure(usageTime(p.away), Words.statistics.away)
                    }.padding(.horizontal, Look.inset)
                } else {
                    Text(Words.statistics.noUsageTimesAvailable).foregroundStyle(.secondary)
                }
                if !p.apps.isEmpty {
                    Rank(store:store, list:p.apps, sites:false, omitted:p.omittedApps, all:$store.expandedApps)
                }
                if !p.sites.isEmpty {
                    Rank(store:store, list:p.sites, sites:true, omitted:p.omittedSites, all:$store.expandedSites)
                }
                if !noActions || p.present > 0 { actions(p) }
            }.id(store.interval)
        }
    }

    private func figure(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 16, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.78)
            Text(label).font(.callout).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func message(_ title: String, _ body: String = "") -> some View {
        VStack(spacing:8) {
            Text(title).font(.headline)
            if !body.isEmpty { Text(body).foregroundStyle(.secondary).font(.callout) }
            if store.range != nil { Button(Words.statistics.showFullDay) { store.range = nil } }
        }.padding(.top,42).frame(maxWidth:.infinity)
    }

    private func actions(_ p: StatPeriod) -> some View {
        let data = p.counts
        let numbers: [(String,Int)] = [
            (Words.statistics.copies,data["copy"] ?? 0), (Words.statistics.pastes,data["paste"] ?? 0), (Words.statistics.clipboardChanges,p.clips),
            (Words.statistics.clicks,data["click"] ?? 0), (Words.statistics.scrolls,data["scroll"] ?? 0), (Words.statistics.charactersTyped,data["typed_characters"] ?? 0)
        ]
        return Box {
            LazyVGrid(columns:Array(repeating:GridItem(.flexible(), alignment:.leading),count:3), alignment:.leading, spacing:10) {
                ForEach(numbers, id:\.0) { name, value in
                    VStack(alignment:.leading, spacing:2) {
                        Text(value,format:.number).font(.body.weight(.medium)).monospacedDigit()
                        Text(name).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }.padding(Look.inset)
        }
    }
}

private struct Rank: View {
    @ObservedObject var store: DesktopStore
    let list: [StatUse], sites: Bool, omitted: Int
    @Binding var all:Bool

    var body: some View {
        let count = sites ? 3 : 5
        let visible = Array(list.prefix(all ? list.count : count))
        let name = sites ? Words.statistics.websites : Words.exclusions.apps
        let section = sites ? "stats.websites" : "stats.apps"
        let limit = max(1, list.first?.seconds ?? 1)
        Box(title:name) {
            VStack(spacing:0) {
                ForEach(visible) { item in row(item, limit) }
            }.padding(.vertical,3)
            if list.count > count {
                Line(left: Look.inset)
                let caption = omitted > 0
                    ? Words.statistics.showTop(listCount: "\(list.count)", name: isEnglish ? name.lowercased() : name)
                    : Words.statistics.showAll(listCount: "\(list.count)", name: isEnglish ? name.lowercased() : name)
                // 这是列表末尾的操作，箭头表示会展开或收起的方向。
                Button {
                    all.toggle()
                    if !all { store.scrollTo(section) }
                } label: {
                    HStack(spacing:5) {
                        Image(systemName:all ? "chevron.up" : "chevron.down").font(.system(size:10, weight:.semibold))
                        Text(all ? Words.statistics.showLess : caption)
                        Spacer()
                    }.font(.callout).padding(.horizontal,Look.inset).frame(height:28).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.id(section)
    }

    private func row(_ item: StatUse, _ maximum: Int) -> some View {
        let on = store.focus == item.key
        let color = sites ? Color.teal : Color.accentColor
        return Hover { over in
            Button {
                store.focus = on ? nil : item.key
                store.visibleStatFocus = store.focus
            } label: {
                HStack(spacing:10) {
                    HStack(spacing:6) {
                        if !sites { Icon(app:item.id, size:16) }
                        Text(verbatim:item.label).lineLimit(1).truncationMode(.middle).fontWeight(on ? .semibold : .regular)
                    }.frame(width:148, alignment:.leading)
                    GeometryReader { box in
                        ZStack(alignment:.leading) {
                            Capsule().fill(Color.primary.opacity(0.06))
                            Capsule().fill(color.opacity(on ? 1 : store.focus == nil ? 0.74 : 0.36))
                                .frame(width:max(2,box.size.width * CGFloat(item.seconds) / CGFloat(maximum)))
                        }
                    }.frame(height:6)
                    Text(usageTime(item.seconds)).monospacedDigit().foregroundStyle(on ? .primary : .secondary)
                        .lineLimit(1).minimumScaleFactor(0.85).frame(width:100,alignment:.trailing)
                }.font(.callout).padding(.horizontal, Look.inset).frame(height:28)
                    .background(on ? color.opacity(0.10) : fill(false,over)).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .background {
                    // 只观察选中行。滚动跨过行中心时才通知固定在上方的图表。
                    if on {
                        Color.clear.onGeometryChange(for: Bool.self) { proxy in
                            guard let bounds = proxy.bounds(of: .scrollView) else { return false }
                            return bounds.minY <= proxy.size.height / 2 && bounds.maxY >= proxy.size.height / 2
                        } action: { visible in
                            guard store.focus == item.key else { return }
                            let key = visible ? item.key : nil
                            if store.visibleStatFocus != key { store.visibleStatFocus = key }
                        }
                        .onDisappear {
                            if store.visibleStatFocus == item.key { store.visibleStatFocus = nil }
                        }
                    }
                }
                .disabled(store.days.count > 60)
                .accessibilityLabel(item.label + Words.statistics.separator + usageTime(item.seconds))
                .accessibilityAddTraits(on ? .isSelected : [])
                .accessibilityHint(on ? Words.statistics.clearHighlight : Words.statistics.highlightUsageInTheChart)
                .help(on ? Words.statistics.clearHighlight : Words.statistics.highlightItemlabelInTheChart(itemLabel: "\(item.label)"))
        }
    }
}
