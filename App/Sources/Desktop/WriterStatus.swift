import SwiftUI

/// This is the queue of the writer, not an estimate of batch completion.
struct WriterStatus: View {
    @ObservedObject var summaries: Summaries

    private func issue(_ down: Summaries.Down, _ writer: SummaryWriter) -> String {
        if !isEnglish { return down.text }
        let name = writer.name
        let explanations: [(Writing.Failure, String)] = [
            (.missing, "Couldn’t reach \(name)."),
            (.signedOut, writer.id.hasPrefix(SummaryWriter.own) ? Words.catchup.keyRejected(a: name) : Words.catchup.signIn(a: name)),
            (.hooks, "Check \(name)’s hooks. They could read summary requests."),
            (.customProvider, "Check \(name)’s model settings. A different service may receive the request."),
            (.unsupported, "Update the \(name) command-line tool."),
            (.timedOut, "\(name) timed out."),
            (.invalid, "\(name) returned an incomplete summary."),
            (.tooLong, "These records exceed \(name)’s input limit."),
            (.failed("HTTP 402"), Words.catchup.limitReached(a: name)),
            (.failed("HTTP 429"), "\(name) is limiting requests."),
            (.failed("HTTP 500"), "\(name) reported a server error.")
        ]
        let reason = explanations.first(where: { $0.0.why(writer) == down.why })?.1 ?? "\(name) is unavailable."
        return reason + (down.until.map { " Expected to recover \($0.formatted(date: .abbreviated, time: .shortened))." } ?? "")
    }

    private var notes: [String] {
        var lines = [String]()
        if summaries.unread {
            lines.append(L("无法读取首选 AI，摘要已暂停。请重新选择。", "Couldn’t load your primary AI. Choose one to resume summaries."))
        }
        if summaries.backupUnread {
            lines.append(L("无法读取备用 AI，当前没有备用。", "Couldn’t load your backup AI. No backup is active."))
        }
        if summaries.keyStays {
            lines.append(L("有旧密钥未能从钥匙串删除。请查找“\(Keys.label)”。", "Some unused keys remain in Keychain. Search for “\(Keys.label)”."))
        }
        if !summaries.problem.isEmpty {
            lines.append(L(summaries.problem, summaries.desktopIssue))
        }
        if let down = summaries.first.down {
            lines.append(issue(down, summaries.writer))
            if summaries.first.gives, let backup = summaries.backup {
                if let other = summaries.second.down { lines.append(issue(other, backup) + Words.catchup.willResume) }
                else if summaries.isHelped { lines.append(Words.aiPrefs.backupActive(backupName: backup.name)) }
                else { lines.append(Words.catchup.tryingBackup(bName: backup.name)) }
            } else { lines.append(Words.catchup.willResume) }
        } else if let backup = summaries.backup, let other = summaries.second.down {
            lines.append(issue(other, backup))
        }
        return lines
    }
    private var waiting: String {
        let short = summaries.waiting, long = summaries.waitingLong
        let counts = [short > 0 ? Words.catchup.countShortSummaries(count: short) : "",
                      long > 0 ? Words.catchup.countRecaps(count: long) : ""].filter { !$0.isEmpty }
        return counts.isEmpty ? "" : Words.catchup.pending(waitingLabel: counts.joined(separator: Words.catchup.separator))
    }
    var body: some View {
        let notices = notes
        if !notices.isEmpty || !waiting.isEmpty || summaries.working {
            Box {
                HStack(alignment: .top, spacing: Look.compact) {
                    if summaries.working { ProgressView().controlSize(.small) }
                    else if !notices.isEmpty { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    VStack(alignment: .leading, spacing: Look.related) {
                        if !notices.isEmpty {
                            Text(notices.joined(separator: "\n")).fixedSize(horizontal: false, vertical: true)
                        } else if summaries.working {
                            Text(L("正在写摘要", "Writing summaries"))
                        }
                        if !waiting.isEmpty { Text(waiting).font(Look.meta).foregroundStyle(.secondary) }
                    }
                }.padding(Look.inset)
            }
        }
    }
}
