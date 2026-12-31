import SwiftUI

struct DesktopBackfill: View {
    @ObservedObject var live: Live
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: Look.section) {
            Text(Words.catchup.pastActivity).font(Look.readingTitle)
            if let summaries = live.summaries {
                BackfillReview(live: live, summaries: summaries)
            } else {
                Text(Words.catchup.chooseFirst)
                Button(Words.common.done) { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.padding(20).frame(width: 458)
    }
}

private struct BackfillReview: View {
    @ObservedObject var live: Live
    @ObservedObject var summaries: Summaries
    @Environment(\.dismiss) private var dismiss
    @State private var days = 1
    @State private var review: Recipients?
    @State private var found: Summaries.Missing?
    @State private var scan: Task<Void, Never>?
    @State private var message = ""
    @State private var queued = false

    struct Recipients: Equatable {
        let choice: Summaries.Agreed
        let language: String?
        let destinations: [String]
        @MainActor init(_ summaries: Summaries) {
            choice = summaries.agreed
            language = summaries.language
            destinations = WriterDraft(summaries).destinations
        }
    }

    private var available: Bool { summaries.enabled && summaries.chose != nil && !summaries.unread }
    private func check(submit: Bool = false) {
        scan?.cancel()
        message = ""
        guard available else { scan = nil; return }
        let until = summaries.clock()
        let from = days == 0 ? Date.distantPast : until.addingTimeInterval(-86400 * Double(days))
        let previous = found, recipients = review
        scan = Task {
            let result = await summaries.missing(from, until)
            guard !Task.isCancelled else { return }
            scan = nil
            found = result
            guard let result, available else {
                review = nil
                message = L("无法核对待补写的时段，请稍后重试。", "Couldn’t check missing periods. Try again later.")
                return
            }
            if submit {
                guard !live.transferring, !result.isEmpty, recipients == Recipients(summaries),
                      previous?.short == result.short, previous?.long == result.long else {
                    review = Recipients(summaries)
                    message = Words.catchup.changed
                    return
                }
                // No suspension between the final scope check and enqueueing.
                summaries.fill(result.from, result.to)
                queued = true
            } else {
                review = Recipients(summaries)
            }
        }
    }

    private func row(_ label: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Look.compact) {
            Text(label).fixedSize()
            Spacer(minLength: 0)
            Text(detail).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }.font(Look.body).padding(.horizontal, Look.inset).frame(minHeight: 33)
    }
    private func dates(_ found: Summaries.Missing) -> String {
        guard !found.isEmpty else { return "—" }
        let style = DateIntervalFormatter()
        style.locale = interfaceLocale
        style.timeZone = SummaryLevel.zone
        style.dateStyle = .medium
        style.timeStyle = .short
        return style.string(from: found.from, to: found.to)
    }

    private var selection: some View {
        VStack(alignment: .leading, spacing: Look.inset) {
            Picker(Words.catchup.dateRange, selection: $days) {
                Text(Words.catchup.lastDay).tag(1)
                Text(Words.catchup.lastWeek).tag(7)
                Text(Words.catchup.all).tag(0)
            }.labelsHidden().pickerStyle(.segmented)
            if let found, !found.isEmpty {
                Box {
                    row(Words.catchup.dates, dates(found))
                    Line()
                    row(Words.catchup.minuteSummaries, Words.catchup.longCount(planCountsLong: "\(found.short.count)"))
                    Line()
                    row(Words.catchup.hourRecaps, Words.catchup.longCount(planCountsLong: "\(found.long.count)"))
                }
                // Told anew here: this is about a time that nobody sent before.
                ForEach(WriterDraft(summaries).all, id: \.writer) { option in
                    Text(option.disclosure).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if scan != nil { ProgressView().controlSize(.small) }
            else if !message.isEmpty || found?.isEmpty == true {
                Text(message.isEmpty ? Words.catchup.empty : message).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Look.section) {
            if queued {
                Text(L("开始补写了，先写最近的。", "Started, with the most recent first."))
            } else if available { selection }
            else { Text(Words.catchup.chooseFirst) }
            HStack {
                Spacer()
                if available && !queued && found?.isEmpty != true {
                    Button(Words.common.cancel) { scan?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                    Button(Words.catchup.startSummarizing) { check(submit: true) }
                        .keyboardShortcut(.defaultAction).disabled(scan != nil || review == nil || live.transferring)
                } else { Button(Words.common.done) { dismiss() }.keyboardShortcut(.cancelAction) }
            }
        }
        .onChange(of: days, initial: true) { found = nil; review = nil; check() }
        .onChange(of: summaries.agreed) { review = nil; check() }
        .onChange(of: summaries.language) { review = nil; check() }
        .onDisappear { scan?.cancel() }
    }
}
