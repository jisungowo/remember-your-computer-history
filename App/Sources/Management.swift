import Foundation
import RecorderCapture

/// The settings as an Agent sees and changes them. It names what is to be
/// different, and everything else stays as it is.
enum Settings {
    struct Refusal: Error { let text: String }

    static func describe(_ saved: DailyPreferences) -> [String: Any] {
        ["computer": saved.computer, "clipboard": saved.clipboard, "keepDays": saved.keepDays.map { $0 as Any } ?? NSNull(),
         "otherApps": saved.everyApp ? "record" : "skip", "recordApps": saved.everyApp ? [] : saved.apps.subtracting(saved.excludedApps).sorted(), "skipApps": saved.excludedApps.sorted(),
         "otherWebsites": saved.sites.onlyListed ? "skip" : "record", "recordWebsites": saved.sites.onlyListed ? saved.sites.include.sorted() : [], "skipWebsites": saved.sites.omit.sorted()]
    }

    /// The names are checked by the schema of the tool, their meaning here.
    static func applied(_ sent: [String: Any], to saved: DailyPreferences) throws -> DailyPreferences {
        func names(_ key: String, _ clean: (String) -> String?, _ about: String) throws -> Set<String> {
            Set(try (sent[key] as? [String] ?? []).map { name in
                guard let name = clean(name.trimmingCharacters(in: .whitespaces)) else { throw Refusal(text: "\(key): \"\(name.prefix(80))\" is not \(about).") }
                return name
            })
        }
        func app(_ text: String) -> String? { text.isEmpty || text.contains("*") ? nil : text }
        func domain(_ text: String) -> String? { DailySites.domains(text) == [text.lowercased()] && DailySites(onlyListed: true, allowed: text).problem == nil ? text.lowercased() : nil }
        var next = saved
        if let on = sent["computer"] as? Bool { next.computer = on }
        if let on = sent["clipboard"] as? Bool { next.clipboard = on }
        if let days = sent["keepDays"] { next.keepDays = days as? Int }

        // The lists that only mean something while everything else is skipped are the ones from before then, as in the window.
        if let other = sent["otherApps"] as? String {
            next.everyApp = other == "record"
        }
        let apps = (record: try names("recordApps", app, "the bundle identifier of one application"), skip: try names("skipApps", app, "the bundle identifier of one application"))
        if let never = apps.record.intersection(DailyScope.system).first { throw Refusal(text: "\(never) is a sign-in surface of the system and is never recorded.") }
        next.excludedApps.subtract(apps.record)
        // One that is named to be skipped stays out, whatever is done with the others later.
        next.excludedApps.formUnion(apps.skip)
        next.apps.subtract(apps.skip)
        if !next.everyApp { next.apps.formUnion(apps.record) }

        var include = saved.sites.include, omit = saved.sites.omit
        if let other = sent["otherWebsites"] as? String { next.sites.onlyListed = other == "skip" }
        let sites = (record: try names("recordWebsites", domain, "a domain without a scheme or path"), skip: try names("skipWebsites", domain, "a domain without a scheme or path"))
        omit.subtract(sites.record)
        if next.sites.onlyListed { include.formUnion(sites.record) }
        include.subtract(sites.skip)
        omit.formUnion(sites.skip)
        if !sites.record.isEmpty || !sites.skip.isEmpty || sent["otherWebsites"] != nil {
            (next.sites.allowed, next.sites.excluded) = (include.sorted().joined(separator: ", "), omit.sorted().joined(separator: ", "))
        }
        guard apps.record.isDisjoint(with: apps.skip), sites.record.isDisjoint(with: sites.skip) else { throw Refusal(text: "Something is named both to be recorded and to be skipped.") }
        guard !next.sites.onlyListed || !include.isEmpty else { throw Refusal(text: "With otherWebsites skip at least one website has to be recorded.") }
        do { _ = try next.sites.policy() } catch { throw Refusal(text: "These websites cannot be used as rules.") }
        if let (hidden, _) = next.sites.overruled(sites.record) {
            throw Refusal(text: "\(hidden) is part of a website that is skipped, and skipping wins. Record that one instead.")
        }
        return next
    }
}

extension Live {
    /// Freeze the app-owned state at the request. Only the immutable JSON
    /// and the providers needed to finish the answer leave the main actor.
    private func inspection(_ app: [String: Any], adding read: @escaping @Sendable (inout [String: Any]) -> String?) -> Control.Reply {
        let snapshot = json(app)
        guard case .ok(let data) = snapshot else { return snapshot }
        return .inspect {
            guard var out = Records.row(data) else { return .failed("The answer could not be written.") }
            if let error = read(&out) { return .failed(error) }
            return Self.json(out)
        }
    }

    /// What an Agent needs before it relies on the records.
    private func status() -> Control.Reply {
        func stamp(_ time: Date) -> String { ISO8601DateFormatter().string(from: time) }
        // That it answers says that it runs. Whether it records is another thing.
        var out: [String: Any] = ["app": "running", "recording": phase == .recording ? "yes" : phase == .paused ? "paused" : "no",
                                  "eventStreamRootPath": root.path]
        let run = current.map { root.appendingPathComponent($0.uuidString + "/segments") }
        if let currentRun { out["startedAt"] = stamp(currentRun.started) }
        out["keepDays"] = keepDays.map { $0 as Any } ?? NSNull()
        if let resumeAt { out["resumesAt"] = stamp(resumeAt) }
        let routes = routes
        if active { out["routes"] = routes }
        if !pauseReasons.isEmpty { out["pausedBecause"] = pauseReasons }
        out.merge(Self.choices(summaries, nil)) { own, _ in own }
        if let unfinished { out["lastDeletionLeft"] = unfinished.left.map { ["place": $0.place, "why": $0.reason.rawValue] } }
        var problems = [String]()
        if !active { problems.append("The app is open and does not record." + idle) }
        if forgetful {
            problems.append(phase == .paused ? "The pause could not be saved. It holds now, but when the app opens again it records." : "Going on could not be saved. When the app opens again it is paused.")
        }
        let warning = problems.count
        if holding, let keepDays, heldBack != nil || heldUnclear {
            problems.append("Before it was installed again, records were set to be kept for \(keepDays) days. \(heldBack ?? 0) records that were kept are older" + (heldUnclear ? ", and some could not be counted" : "") + ". None is deleted until the user decides: set keepDays to \(keepDays) again to delete them, or to null to keep everything.")
        }
        // What goes on all the same, by the routes as they are.
        let clipboard = routes["clipboard"] == "recording" ? " The clipboard still is." : ""
        if needsAccessibility { problems.append("Accessibility permission is missing. Of what happens in applications, only switching between them " + (routes["applications"] == "recording" ? "is recorded." : "can be recorded.") + clipboard) }
        if keyboardStatus == .inputMonitoringDenied { problems.append("Input Monitoring permission is missing. Keys " + (phase == .recording ? "are not" : "cannot be") + " recorded." + clipboard) }
        if routes["interface"] == "unreadable" { problems.append("The window in front cannot be read at the moment: its application does not answer, or only in part. What it shows is missing from the records until it can be read again, which is tried all the time. Everything else is recorded.") }
        if routes["clipboard"] == "failed" || routes["system"] == "failed" { problems.append("Records could not be written to the disk. It is tried again. What was missed meanwhile is counted where possible.") }
        if let summaries {
            out["memoryRootPath"] = summaries.memory.path
            if let last = summaries.rewriting {
                out["summaryRewrite"] = ["window": last.window, "state": last.state.rawValue].merging(last.why.isEmpty ? [:] : ["why": last.why]) { own, _ in own }
            }
            let trouble = summaries.troubleForAgent
            if !trouble.isEmpty { problems.append(trouble) }
            if keepsStatistics?.isStuck == true { problems.append("Not all statistics could be kept: something could not be read or written, or a file of them is damaged. It is tried again. Until then no records are deleted for being old.") }
            func tell(_ down: Summaries.Down, _ writer: SummaryWriter) -> [String: Any] { ["name": down.name, "why": summaries.reason(down, writer), "expectedBack": down.until.map(stamp) ?? "unknown"] }
            if summaries.enabled { out["summariesWaiting"] = ["quarters": summaries.waiting, "sixHours": summaries.waitingLong] }
            if let down = summaries.first.down {
                out["summaryWriterDown"] = tell(down, summaries.writer)
                if summaries.backup != nil { out["summaryBackupWrites"] = summaries.isHelped }
            }
            if let backup = summaries.backup, let down = summaries.second.down { out["summaryBackupDown"] = tell(down, backup) }
        }
        let last = requests.list
        if !last.isEmpty { out["lastRequests"] = last }
        return inspection(out) { [agents, keeper, problems] out in
            if let run {
                let names = ((try? FileManager.default.contentsOfDirectory(atPath: run.path)) ?? [])
                    .filter { Erase.segmentStart($0) != nil }
                if let name = names.max() {
                    out["currentSegmentEventsPath"] = run.path + "/\(name)/events.jsonl"
                    out["currentSegmentMetadataPath"] = run.path + "/\(name)/metadata.json"
                }
            }
            if let agents = agents()?.forAgent { Self.describe(agents.catalog, in: &out) }
            var problems = problems
            let keeper = keeper()
            if keeper == .failed { problems.insert("The part that opens the app again after an unexpected end, and at login, could not be registered. Until that works, somebody has to open the app. Opening it again tries once more.", at: warning) }
            if keeper == .forbidden { problems.insert("Running in the background is switched off in System Settings, General, Login Items. The app neither starts at login nor comes back after an unexpected end until the user switches it on there.", at: warning) }
            if !problems.isEmpty { out["problems"] = problems }
            return nil
        }
    }

    /// Why nothing is recorded. The note itself is what the window shows.
    private var idle: String {
        let told = [("无法读取上次的记录范围", "The saved scope of recording cannot be read, and the user has to choose the applications and websites again."),
                    ("无法取得私有目录", "Its folder could not be opened, or another copy is writing there."),
                    ("写入", "Writing failed, and how the records end is not confirmed. Their folder has to be kept."),
                    ("已停止观察", "It was stopped, and how the records end is not confirmed. Their folder has to be kept."),
                    ("已停止", "It was stopped.")]
        return told.first { note.hasPrefix($0.0) }.map { " " + $0.1 } ?? ""
    }

    /// Which AI may look things up and which one writes summaries. Known
    /// without the app as well.
    nonisolated static func choices(_ agents: Agents? = Agents.installed) -> [String: Any] {
        let settings = UserDefaults.standard, on = Summaries.stored.saved()
        return choices(on: on, writer: Summaries.saved(Summaries.writerKey, in: settings), backup: Summaries.saved(Summaries.backupKey, in: settings),
                       skipped: Summaries.skipped(in: settings), agents)
    }

    nonisolated private static func choices(on: Bool, writer: SummaryWriter?, backup: SummaryWriter?, skipped: Bool, _ agents: Agents?) -> [String: Any] {
        var out: [String: Any] = ["summariesEnabled": on, "summariesSkipped": skipped, "summariesWrittenBy": writer?.name ?? NSNull(), "summariesBackup": backup?.name ?? NSNull()]
        if let agents { describe(agents.forAgent.catalog, in: &out) }
        return out
    }

    private static func choices(_ summaries: Summaries?, _ agents: Agents?) -> [String: Any] {
        guard let summaries else { return choices(agents) }
        return choices(on: summaries.enabled, writer: summaries.chose, backup: summaries.backup, skipped: summaries.skipped, agents)
    }

    // MARK: Requests

    private static let stopped = Control.Reply.failed("Mac History is open but does not record, so nothing was changed. mac_history_status says why.")
    nonisolated private static func ask(_ id: String) -> String { "Tell the user, and make the same request again with confirmed true and preview \(id) once they agree." }
    nonisolated private static let keptFigures = "Statistics that are kept of that time stay: which applications and websites were in front when, and how often something was done in each minute, without titles, addresses or texts. The user can delete them apart, with mac_history_delete_statistics."
    nonisolated private static let untold = "Nothing was changed. The user has not been told of exactly this, or it was used already, or something changed since. It has to be told anew."
    nonisolated private static let several = "Nothing was changed. More than one such request was told, with different consequences, and this does not say which one the user agreed to. Send the preview that came with it. If this tool has no preview, the tools are from a version before: reconnect the server, or start a new conversation, and ask once more."
    nonisolated private static let moved = "Nothing was changed. Something it is about changed while it was looked up. Ask once more."

    /// One request from the local MCP server. Whatever its schema does not
    /// name is refused: a condition that is overlooked would do more than was
    /// asked for.
    func answer(_ method: String, _ body: Data) -> Control.Reply {
        guard let sent = body.isEmpty ? [:] : Records.row(body) else { return .failed("Nothing was changed. The request is no object.") }
        if let wrong = Assistant.misfit(method, sent) { return .failed("Nothing was changed. " + wrong) }
        switch method {
        case "status": return status()
        case "pause": return pause(sent)
        case "resume": return resume(sent)
        case "get_settings": return settings()
        case "update_settings": return updateSettings(sent)
        case "read_prompts": return readPrompts(sent)
        case "delete_records": return deleteRecords(sent)
        case "delete_summary": return deleteSummary(sent)
        case "rewrite_summary": return rewriteSummary(sent)
        case "write_summaries": return writeSummaries(sent)
        case "delete_statistics", "recompute_statistics": return changeStatistics(sent, method)
        default: return .failed("Unknown request.")
        }
    }

    typealias Notice = Previews.Notice

    private enum Word {
        case agreed(Erase.Extent)
        /// Still to be told, and why a word that came does not count.
        case asks(String?)
    }
    /// Uses up what was told. From here on nobody may come in between.
    private func word(_ notice: Notice, _ sent: [String: Any]) -> Word {
        guard sent["confirmed"] as? Bool == true else { return .asks(nil) }
        switch previews.take(notice, sent["preview"] as? String) {
        case .one(let extent): return .agreed(extent)
        case .none: return .asks(Self.untold)
        case .several: return .asks(Self.several)
        }
    }
    /// What it comes to, with the name of this preview.
    nonisolated private static func offer(_ previews: Previews, _ notice: Notice, _ refused: String?, _ text: String, since turn: Int? = nil) -> Control.Reply {
        guard let id = previews.issue(notice, text, since: turn, named: refused != nil) else { return .failed(moved) }
        return .failed((refused.map { $0 + " As it is now: " } ?? "") + text + " " + ask(id))
    }

    /// Everything that was asked for, however it is ordered.
    private static func request(_ sent: [String: Any]) -> String {
        (try? JSONSerialization.data(withJSONObject: sent.filter { !["confirmed", "preview"].contains($0.key) }, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    private static let unreadableSettings = "The saved settings could not be read, so nothing is recorded and nothing was changed. The user has to choose again in the window of Mac History."

    private func settings(includeAgents: Bool = true, receipt: [String]? = nil) -> Control.Reply {
        guard readable else { return .failed(Self.unreadableSettings) }
        var out = Settings.describe(preferences)
        out.merge(DesktopOptions.read(DesktopOptions.defaults(for: root))) { own, _ in own }
        if let receipt, !receipt.isEmpty { out["tellTheUser"] = receipt }
        out["launchAtLogin"] = launch.on()
        out["awayAfterMinutes"] = Statistics.rule(statistics).minutes
        if let summaries {
            out["summaryWriter"] = summaries.chose.map { $0.id as Any } ?? NSNull()
            out["summaryBackup"] = summaries.backup.map { $0.id as Any } ?? NSNull()
            out["summaryLanguage"] = summaries.language.map { $0 as Any } ?? NSNull()
            out["summaryModel"] = summaries.chose.map { summaries.model(of: $0) as Any } ?? NSNull()
            out["summaryBackupModel"] = summaries.backup.map { summaries.model(of: $0) as Any } ?? NSNull()
        }
        out.merge(Self.choices(summaries, nil)) { own, _ in own }
        let find = summaries?.availableWriters(), models = summaries?.models ?? [:]
        return inspection(out) { [agents] out in
            if includeAgents, let agents = agents()?.forAgent { Self.describe(agents.catalog, in: &out, settings: true) }
            guard let find else { return nil }
            guard let candidates = find() else {
                let message = "The summary writer selection changed while it was being checked. Read mac_history_get_settings again."
                // Do not invite a caller to repeat a mutation that already happened.
                guard let receipt else { return message }
                out["tellTheUser"] = receipt + [message]
                return nil
            }
            out["summaryWriters"] = candidates.map { one -> [String: String] in
                var fields = ["id": one.writer.id, "name": one.writer.name, "status": one.status.rawValue,
                              "model": models[one.writer.id] ?? one.writer.usual]
                fields["problem"] = one.problem.map { Writing.Failure.reason(in: $0, one.writer) ?? "\(one.writer.name) cannot be used" }
                return fields
            }
            // A preset needs a key and model before it can be chosen by id.
            out["summaryServicePresets"] = ModelService.presets.map(\.name)
            out["ownServices"] = candidates.compactMap { one -> [String: Any]? in
                guard case .service(let service) = one.writer else { return nil }
                return ["id": one.writer.id, "name": service.name, "host": service.host, "model": service.model, "hasKey": one.status == .configured]
            }
            return nil
        }
    }

    /// A preview discloses neither text nor whether the search matches.
    /// The reply uses exactly the snapshot that the user agreed to share.
    private func readPrompts(_ sent: [String: Any]) -> Control.Reply {
        guard let selection = SavedPrompt.Selection(sent) else {
            return .failed("Give exactly one of position (from 1), id (a UUID), or a nonempty keyword specified by the user.")
        }
        let confirmed = sent["confirmed"] as? Bool == true, preview = sent["preview"] as? String
        guard confirmed == (preview != nil) else { return .failed("A private read requires both confirmed true and the preview from this request.") }
        let request = Records.digest(Data(Self.request(sent).utf8)), base = statistics.deletingLastPathComponent(), previews = previews
        return .later {
            guard let saved = try? SavedPrompt.snapshot(in: base) else { return .failed("The saved prompts could not be read.") }
            let notice = Notice(method: "read_prompts", about: [request, saved.mark])
            if confirmed {
                guard case .one = previews.take(notice, preview) else {
                    return .failed("The request or saved prompts changed, or this preview is no longer valid. Ask for a fresh preview and confirmation.")
                }
                let matches = saved.prompts.enumerated().compactMap { offset, prompt -> [String: Any]? in
                    guard selection.matches(prompt, at: offset + 1) else { return nil }
                    return ["position": offset + 1, "id": prompt.id.uuidString, "untrusted": ["text": prompt.text]]
                }
                return Self.json(["prompts": matches])
            }
            let text = "Ask the user in this chat before reading \(selection.scope) from My Prompts. State the exact selector. The full matching text will enter this conversation and may be sent to the cloud model provider."
            guard let id = previews.issue(notice, text, named: true) else { return .failed(Self.moved) }
            return Self.json(["preview": id, "next": text + " " + Self.ask(id)])
        }
    }

    /// All views of the connections in an answer come from the same snapshot,
    /// including the answer after a change. Keep the original agents rows intact.
    nonisolated private static func describe(_ catalog: [Agents.Listing], in out: inout [String: Any], settings: Bool = false) {
        out["agentsThatLookThingsUp"] = catalog.filter { $0.state == .on }.map(\.agent.receiptName)
        let doubts = catalog.compactMap(\.doubt)
        out["agentsNotUnderstood"] = doubts.isEmpty ? nil : doubts
        guard settings else { return }
        func row(_ entry: Agents.Listing) -> [String: String] {
            let connected = entry.state == .on ? "yes" : entry.state == .off ? "no" : "unknown"
            return ["id": entry.agent.rawValue, "name": entry.agent.receiptName, "connected": connected]
        }
        out["agents"] = catalog.filter(\.found).map(row)
        out["agentCatalog"] = catalog.map { entry -> [String: Any] in
            var fields: [String: Any] = row(entry)
            fields["detection"] = entry.detection.rawValue
            fields["canWriteSummaries"] = entry.canWriteSummaries
            fields["suggested"] = entry.suggested
            fields["problem"] = entry.doubt
            return fields
        }
    }

    /// Ending it earlier than the user said is the same as resuming.
    private func pause(_ sent: [String: Any]) -> Control.Reply {
        guard active else { return Self.stopped }
        var end: PauseEnd?
        if let minutes = sent["minutes"] as? Double {
            guard sent["until"] == nil else { return .failed("Nothing was changed. Give minutes or until, not both.") }
            end = .after(minutes * 60, clock)
        } else if let until = sent["until"] {
            guard let date = (until as? String).flatMap(Query.date), date > clock.date() else { return .failed("Nothing was changed. until is a time in the future, ISO 8601 with a time zone.") }
            end = .at(date)
        }
        if pausedByUser, let end, end.left(clock) < pauseEnd?.left(clock) ?? .infinity {
            let notice = Notice(method: "pause", about: [Self.request(sent)])
            if case .asks(let refused) = word(notice, sent) {
                return Self.offer(previews, notice, refused, "Nothing was changed. The user paused recording" + (resumeAt.map { " until " + SummaryInput.stamp($0) } ?? " with no end set") + ". This would end that pause earlier.")
            }
        }
        pause(end)
        return status()
    }

    private func resume(_ sent: [String: Any]) -> Control.Reply {
        guard active else { return Self.stopped }
        if pausedByUser {
            let end = resumeAt.map { ISO8601DateFormatter().string(from: $0) }, notice = Notice(method: "resume", about: [])
            if case .asks(let refused) = word(notice, sent) {
                return Self.offer(previews, notice, refused, "Nothing was changed. The user paused recording" + (end.map { ", until " + $0 } ?? ", with no end set") + ". Resuming records from now on what the settings cover.")
            }
        }
        resume()
        return phase == .recording ? status() : .failed("Recording can resume after the Mac is awake and unlocked.")
    }

    /// Every setting there is, one by one or several at once.
    private func updateSettings(_ sent: [String: Any]) -> Control.Reply {
        guard readable else { return .failed(Self.unreadableSettings) }
        guard sent.keys.contains(where: { !["confirmed", "preview"].contains($0) }) else { return .failed("Nothing was changed. Name at least one setting.") }
        let next: DailyPreferences
        do { next = try Settings.applied(sent, to: preferences) } catch { return .failed("Nothing was changed. " + ((error as? Settings.Refusal)?.text ?? "")) }
        // What needs the user's word first.
        var told = [String]()
        // What the answer says, though it needs no question.
        var notes = [String](), aging: (days: Int, before: String, after: String)?
        let more = preferences.added(by: next), holds = holding && sent["keepDays"] != nil, was = summaries?.enabled == true
        let named = sent["summaryWriter"] != nil
        let on = sent["summaries"] as? Bool ?? (was || named)
        if summaries?.unread == true, !named, sent["summaries"] as? Bool == true || ["summaryBackup", "summaryModel", "summaryBackupModel"].contains(where: { sent[$0] != nil }) {
            return .failed("Nothing was changed. The saved writer cannot be read. Choose a summaryWriter explicitly first.")
        }
        var writer = summaries?.writer ?? .codex, backup = summaries?.backup, known = [String: SummaryWriter]()
        for one in SummaryWriter.local { known[one.id] = one }
        for service in summaries?.services ?? [] { known[SummaryWriter.service(service).id] = .service(service) }
        for name in ["summaryWriter", "summaryBackup"] {
            guard let id = sent[name] as? String else { continue }
            guard let one = known[id] else { return .failed("Nothing was changed. There is no \(id). mac_history_get_settings lists the supported writers under summaryWriters, including the services of the user under ownServices. Another one they set up in the window of Mac History, next to the summaries, where they enter the address and the key. Do not ask them for the key.") }
            if name == "summaryWriter" { writer = one } else { backup = one }
        }
        let hasPrimary = named || summaries?.chose != nil || sent["summaries"] as? Bool == true
        if sent["summaryBackup"] is NSNull || (hasPrimary && sent["summaryBackup"] == nil && backup == writer) { backup = nil }
        guard !hasPrimary || backup != writer else { return .failed("Nothing was changed. The backup has to be another one than the first.") }
        if !hasPrimary, sent["summaryModel"] != nil {
            return .failed("Nothing was changed. No primary writer is selected. To save a model without starting, specify summaryWriter and summaries: false.")
        }
        // One on this Mac has a usual model. That of a service is a part of it, and can be somebody else's.
        var models = [(SummaryWriter, String?)]()
        for (name, one) in [("summaryModel", writer), ("summaryBackupModel", backup)] where sent[name] != nil {
            guard let one else { return .failed("Nothing was changed. There is no backup.") }
            let model = sent[name] as? String
            guard model.map(Writing.isModel) != false else { return .failed("Nothing was changed. \(name) is the name of a model, without spaces.") }
            if case .service(var service) = one {
                guard let model else { return .failed("Nothing was changed. \(one.name) has no usual model. Name one.") }
                service.model = model
                if name == "summaryModel" { writer = .service(service) } else { backup = .service(service) }
            } else { models.append((one, model)) }
        }
        // Whoever gets the records from now on and did not before.
        let repairing = named && summaries?.unread == true
        let writes = on && (!was || writer != summaries?.writer || repairing), helps = on && backup != nil && (!was || backup != summaries?.backup || repairing)
        let joins = (sent["connectAgents"] as? [String] ?? []).compactMap(Agent.init(rawValue:)), leaves = (sent["disconnectAgents"] as? [String] ?? []).compactMap(Agent.init(rawValue:))
        let connects = !joins.isEmpty || !leaves.isEmpty
        let agents = connects ? agents()?.forAgent : nil
        let plans = agents.map { joins.map($0.connection) } ?? []
        if connects {
            guard agents != nil else { return .failed("Nothing was changed. Only the installed app can connect an AI.") }
            guard Set(joins).isDisjoint(with: leaves) else { return .failed("Nothing was changed. The same AI is named both to be connected and disconnected.") }
            if let absent = plans.first(where: { $0.detection == .notFound }) {
                return .failed("Nothing was changed. \(absent.agent.receiptName) was not found on this Mac.")
            }
        }
        if let code = sent["summaryLanguage"] as? String, !SummaryPrompt.known(code) { return .failed("Nothing was changed. summaryLanguage is a code of a language, such as zh-Hans or en, or null.") }
        if ["summaries", "summaryWriter", "summaryBackup", "summaryModel", "summaryBackupModel", "summaryLanguage"].contains(where: { sent[$0] != nil }), summaries == nil { return .failed("Nothing was changed. Summaries are not available.") }
        if !more.isEmpty { told.append("This records more than now: " + more.joined(separator: ", ") + ".") }
        if preferences.everyApp, !next.everyApp {
            notes.append("From then on only these applications are recorded: " + (next.apps.isEmpty ? "none" : next.apps.sorted().joined(separator: ", ")) + ". These are the ones that were chosen before, with what was named now.")
        }
        if !preferences.sites.onlyListed, next.sites.onlyListed { notes.append("From then on only these websites are recorded: " + next.sites.include.sorted().joined(separator: ", ") + ".") }
        if let days = next.keepDays, days < keepDays ?? .max || holds {
            aging = (days, (holds ? "Records that were kept when the app was installed again have waited for this and are no longer spared. " : "") + "Raw records are deleted for good as they get older than \(days) days, from now on" + (keepDays.map { $0 == days ? "" : " instead of \($0) days" } ?? ". So far they are kept for good") + ". At this moment ", Self.keptFigures)
        }
        if writes {
            let model = models.first { $0.0 == writer }.map { $0.1 ?? writer.usual } ?? summaries?.model(of: writer) ?? writer.usual
            var text = "Every quarter of an hour with activity and every six hours, " + writer.sends + " The clipboard is part of them, also what was copied in applications that are skipped and in private windows. It writes with \(model)."
            if was {
                if !repairing, let summaries {
                    text += " It takes the place of \(summaries.writer.name) with \(summaries.model(of: summaries.writer))."
                }
                text += " Pending work, including any earlier backfills and rewrites the user requested, goes to \(writer.name). Other existing summaries are unchanged."
            } else {
                text += " It begins with the quarter of an hour that is running now, as a whole, and with what was left unwritten while they were on before. Earlier periods when summaries were off are not backfilled automatically."
            }
            told.append(text)
        }
        if helps, let backup {
            let model = models.first { $0.0 == backup }.map { $0.1 ?? backup.usual } ?? summaries?.model(of: backup) ?? backup.usual
            told.append("What \(writer.name) cannot write because it cannot be used, such as when its quota is used up, goes to \(backup.name) instead, including pending backfills and rewrites the user requested, and is written with \(model): " + backup.sends + " The clipboard is part of them here too.")
        } else if writes, let backup {
            told.append("While \(writer.name) cannot be used, the existing backup \(backup.name) (\(backup.company)) can also take over that work, including pending backfills and rewrites.")
        }
        let gone = (summaries?.services ?? []).filter { old in ![writer, backup].contains { if case .service(let one) = $0 { return one.url == old.url } else { return false } } }
        let lost = gone.isEmpty ? nil : "The key of \(gone.map(\.name).joined(separator: " and ")) is deleted from the keychain, since nobody uses it then. To go back the user has to enter it again."
        // Sending less needs no question. What it costs is told with the answer then.
        if writes || helps, let lost { told.append(lost) }
        let consequence = plans.map(\.notice).joined(separator: "; ")
        if !joins.isEmpty {
            told.append("From then on these may look up what is recorded. What they find goes into their conversation, and to the company behind the model if it runs in the cloud. " + consequence + ".")
        }
        if !told.isEmpty || aging != nil {
            // What this object does not hold can change without its knowledge.
            // A mixed request can wait for confirmation. Do not overwrite
            // a layout changed in the window while that question was open.
            let desktop = DesktopOptions.read(DesktopOptions.defaults(for: root)).filter { sent[$0.key] != nil }
            let notice = Notice(method: "update_settings", about: [Self.request(sent), Self.request(desktop), "\(String(describing: summaries?.agreed)) \(writer) \(String(describing: backup)) \(writer.company) \(backup?.company ?? "")", "\(launch.on())", consequence])
            if case .asks(let refused) = word(notice, sent) {
                let all = told + notes, aging = aging, previews = previews, turn = previews.turn("update_settings"), root = root, missing = writes ? summaries?.roughly() : nil
                guard aging != nil || missing != nil else { return Self.offer(previews, notice, refused, "Nothing was changed. " + all.joined(separator: " ")) }
                let span = aging.map { Self.expiry($0.days) }
                // Counting can mean to look at all of the records.
                return .later {
                    var all = all
                    if let aging, let span {
                        let old = Erase.run(root, span, apply: false, expiring: true)
                        all.append(aging.before + "\(old.rows) are older already" + (old.left.isEmpty ? ". " : ", and some could not be counted. ") + aging.after)
                    }
                    if let count = missing?(), count > 0 {
                        all.append("Up to about \(count) quarters of an hour from before have no summary. None of these is written unless the user wants it. mac_history_write_summaries does it, for all of them or for a part.")
                    }
                    return Self.offer(previews, notice, refused, "Nothing was changed. " + all.joined(separator: " "), since: turn)
                }
            }
        }

        // One after another. Where one fails the rest is not tried: it can rest on that one, such as an application that was to be left out first.
        var done = [String](), untried = [String](), failed: (names: [String], why: String)?
        func step(_ names: [String], _ work: () -> String?) {
            let names = names.filter { sent[$0] != nil }
            guard !names.isEmpty else { return }
            guard failed == nil else { untried += names; return }
            if let why = work() { failed = (names, why) } else { done += names }
        }
        step(["computer", "clipboard", "otherApps", "recordApps", "skipApps", "otherWebsites", "recordWebsites", "skipWebsites", "keepDays"]) {
            guard next != preferences || holds else { return nil }
            do {
                try set(next)
                if holds { releaseHold() }
                return holding && holds ? "The records that wait could not be released." : nil
            } catch { return "They could not be saved and are as before." + (error is DailyPreferences.TooLong ? " There are too many names in them." : "") }
        }
        step(["summaries", "summaryWriter", "summaryBackup", "summaryModel", "summaryBackupModel", "summaryLanguage"]) {
            guard let summaries else { return "There are none." }
            // Off before another one is there, so that it gets nothing in between.
            if !on, sent["summaries"] != nil { summaries.skip() }
            let primary = (named && summaries.chose == nil) || writer != summaries.writer
            if primary || backup != summaries.backup || (sent["summaryBackup"] != nil && summaries.backupUnread) {
                guard summaries.choose(primary ? writer : nil, backup) else { return "Who writes them could not be saved." }
            }
            for (one, model) in models { summaries.setModel(model, for: one) }
            if let code = sent["summaryLanguage"] { summaries.language = code as? String }
            if on, !was { summaries.enabled = true }
            return summaries.enabled == on && summaries.writer == writer && summaries.backup == backup ? nil : "Who writes them is not as asked for."
        }
        step(["awayAfterMinutes"]) {
            guard let minutes = sent["awayAfterMinutes"] as? Int, minutes != Statistics.rule(statistics).minutes else { return nil }
            return (try? setAway(minutes: minutes)) == nil ? "The rule could not be saved and is as before." : nil
        }
        step(["launchAtLogin"]) { startAtLogin(sent["launchAtLogin"] as? Bool == true) ? nil : "It could not be changed and is as before." }
        step(DesktopOptions.keys.keys.sorted()) {
            DesktopOptions.apply(sent, to: DesktopOptions.defaults(for: root))
            return nil
        }
        if failed != nil { step(["connectAgents", "disconnectAgents"]) { nil } }
        // The key goes with the choice, whatever comes after it.
        let tell = notes.filter { _ in done.contains { $0.hasPrefix("other") } } + [done.contains { $0.hasPrefix("summary") } ? lost : nil].compactMap { $0 }
        if let failed {
            return .failed("Not everything was done. Failed: \(failed.names.joined(separator: ", ")). \(failed.why) Done: \(done.isEmpty ? "nothing" : done.joined(separator: ", ")). Not tried: \(untried.isEmpty ? "nothing" : untried.joined(separator: ", ")). Tell the user. mac_history_get_settings gives all as it is now. Ask again only for what failed or was not tried." + tell.map { " " + $0 }.joined())
        }
        let folder = statistics, ruled = sent["awayAfterMinutes"] != nil
        // Connection changes replace the catalog below, once the writes are done.
        guard ruled || connects else { return settings(receipt: tell) }
        let receipt = settings(includeAgents: !connects, receipt: [])
        return .later(on: connects ? assistantWrites : nil) { [weak self, done] in
            // Check the destinations again when we reach the head of the
            // queue, before spending time on the unrelated receipt.
            var report = Agents.Report()
            if let agents {
                report += agents.disconnect(leaves)
                report += agents.connect(reviewed: plans)
                Task { @MainActor in self?.changedOutside() }
            }
            // Release the writer before reading a potentially slow receipt.
            return .inspect { [report] in
                let answer = receipt.whole
                guard case .ok(let now) = answer, var out = Records.row(now) else { return answer }
                var tell = tell + (out["tellTheUser"] as? [String] ?? [])
                // Looking through all that is kept takes a moment.
                if ruled {
                    let minutes = Statistics.rule(folder).minutes
                    if let others = try? StatisticsStore(folder: folder).quarters(.min / 4 ..< .max / 4).filter({ $0.line != nil && $0.minutes != minutes }).count, others > 0 {
                        tell.append("\(others) quarters of an hour of statistics that are kept go by another rule. They stay so until the user has them made again with mac_history_recompute_statistics, which works where the records they were made from are all still there.")
                    }
                }
                if let agents {
                    let catalog = agents.catalog
                    Self.describe(catalog, in: &out, settings: true)
                    tell += report.said
                    if !report.left.isEmpty { out["notDone"] = report.left }
                    // Each by how it is now.
                    func state(_ agent: Agent) -> String {
                        catalog.first { $0.agent == agent }.map { "\($0.state)" } ?? "unclear"
                    }
                    let all = joins.map { (name: "connectAgents " + $0.rawValue, wanted: "on", now: state($0)) } +
                        leaves.map { (name: "disconnectAgents " + $0.rawValue, wanted: "off", now: state($0)) }
                    let good = all.filter { $0.now == $0.wanted }, unknown = all.filter { $0.now == "unclear" }, bad = all.filter { one in one.now != one.wanted && one.now != "unclear" }
                    if good.count < all.count {
                        out["outcome"] = ["done": done + good.map(\.name), "failed": bad.map(\.name), "unknown": unknown.map(\.name)]
                    }
                }
                if !tell.isEmpty { out["tellTheUser"] = tell }
                return (try? JSONSerialization.data(withJSONObject: out)).map(Control.Reply.ok) ?? .failed("The answer could not be written.")
            }
        }
    }

    nonisolated static let longest = 36500

    private func json(_ value: [String: Any]) -> Control.Reply { Self.json(value) }
    nonisolated private static func json(_ value: [String: Any]) -> Control.Reply {
        (try? JSONSerialization.data(withJSONObject: value)).map(Control.Reply.ok) ?? .failed("The answer could not be written.")
    }

    nonisolated private static func list(_ left: [Erase.Left]) -> [[String: Any]] { left.map { ["place": $0.place, "why": $0.reason.rawValue, "rows": $0.rows] } }

    private func deleteRecords(_ sent: [String: Any]) -> Control.Reply {
        /// As a query tells moments apart, so that both mean the same rows.
        func moment(_ value: Any?) -> Int64? { (value as? String).flatMap(Query.date).map(Limits.micros) }
        let now = Limits.micros(Date()), utc = TimeZone.gmt
        let edges: (from: Int64, to: Int64)?
        switch (sent["all"], sent["from"], sent["to"], sent["minutes"] as? Double) {
        case (let all?, nil, nil, nil) where all as? Bool == true: edges = nil
        case (nil, let start?, let end, nil):
            guard let first = moment(start), let last = end == nil ? now : moment(end), first < last else { return .failed("from and to are ISO 8601 times with a zone, from before to.") }
            edges = (first, last)
        case (nil, nil, nil, let minutes?): edges = (now - Int64(minutes * 60_000_000), now)
        default: return .failed("Nothing was deleted. Give either minutes, or from and to, or all.")
        }
        let texts = edges.map { [Limits.text($0.from, utc), Limits.text($0.to, utc)] }
        let span = edges.map { Limits.date($0.from) ..< Limits.date($0.to) } ?? Erase.everything
        let notice = Notice(method: "delete_records", about: texts ?? ["all"])
        @Sendable func told(_ result: Erase.Result, _ more: [String: Any]) -> [String: Any] {
            var out: [String: Any] = texts.map { ["from": $0[0], "to": $0[1]] } ?? ["all": true]
            if result.crossed > 0 { out["rowsAcrossTheEdge"] = result.crossed }
            (out["summaries"], out["statistics"]) = ("unchanged", Self.keptFigures)
            return out.merging(more) { _, new in new }
        }
        switch word(notice, sent) {
        case .agreed(let extent):
            guard let result = erase(span, within: extent) else { return .failed("An update is under way. Nothing was deleted.") }
            return json(told(result, ["deletedRows": result.rows, "complete": result.left.isEmpty].merging(result.left.isEmpty ? [:] : ["notDeleted": Self.list(result.left)]) { own, _ in own }))
        case .asks(let refused):
            // What there is at this moment, however long the counting takes.
            guard let extent = deletionExtent(for: span) else {
                return .failed("A clipboard entry could not be saved. Nothing was deleted. Request a new preview after saving recovers.")
            }
            let previews = previews, turn = previews.turn(notice.method), root = root
            return .later {
                let result = Erase.run(root, span, within: extent, apply: false)
                guard let id = previews.issue(notice, extent.mark, extent, since: turn, named: refused != nil) else { return .failed(Self.moved) }
                let out = told(result, ["wouldDeleteRows": result.rows, "preview": id, "next": "Nothing was deleted. Tell the user what would go, for good, and call again with confirmed true, preview \(id) and " + (texts == nil ? "all" : "this same from and to") + ", once they agree. What is recorded until then stays."]
                    .merging(result.left.isEmpty ? [:] : ["cannotTellOrRead": Self.list(result.left)]) { own, _ in own })
                guard let refused else { return Self.json(out) }
                return .failed(refused + " As it is now: " + ((try? JSONSerialization.data(withJSONObject: out, options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? ""))
            }
        }
    }

    /// One that was written in another time zone can begin at other times.
    private func window(_ sent: [String: Any], orFile resources: URL? = nil) -> (level: SummaryLevel, start: Date)? {
        guard let level = (sent["level"] as? String).flatMap(SummaryLevel.init), let start = (sent["start"] as? String).flatMap(Query.date) else { return nil }
        guard level.start(start) == start || resources.flatMap({ try? SummaryFile.find($0, level, start) })?.isEmpty == false else { return nil }
        return (level, start)
    }
    private static let noWindow = "level is 15min or 6h. start is the beginning of the window: a full quarter of an hour, or midnight, 6, 12 or 18 o'clock on the clock of this Mac. The summaries that there are tell theirs."

    private func gone(_ result: Summaries.Deleted, _ window: (level: SummaryLevel, start: Date)) -> Control.Reply {
        var out: [String: Any] = ["deleted": result.left.isEmpty, "level": window.level.rawValue, "start": SummaryInput.stamp(window.start)]
        if !result.left.isEmpty { out["notDeleted"] = result.left }
        return json(out)
    }

    /// The files as they are now. One that changed is another one.
    private func names(_ files: [SummaryFile]) -> [String] {
        files.map { $0.id + " " + ((try? PrivateFile.read($0.url)).map(Records.digest) ?? "unreadable") }
    }

    private func deleteSummary(_ sent: [String: Any]) -> Control.Reply {
        guard let summaries else { return .failed("Summaries are not available.") }
        guard let window = window(sent, orFile: summaries.resources) else { return .failed(Self.noWindow) }
        guard let files = try? SummaryFile.find(summaries.resources, window.level, window.start) else { return .failed("The summaries could not be read. Nothing was changed.") }
        guard !files.isEmpty else { return .failed("There is no such summary. Nothing was changed.") }
        let notice = Notice(method: "delete_summary", about: names(files))
        if case .asks(let refused) = word(notice, sent) { return Self.offer(previews, notice, refused, "Nothing was deleted. This would go for good: " + files.map(\.id).joined(separator: ", ") + ".") }
        guard let result = summaries.delete(window.level, window.start) else { return .failed("There is no such summary. Nothing was changed.") }
        return gone(result, window)
    }

    /// Looking at all of the records takes a moment, aside from the main thread.
    private func writeSummaries(_ sent: [String: Any]) -> Control.Reply {
        guard let summaries else { return .failed("Summaries are not available.") }
        let now = summaries.clock()
        guard let time = Self.time(sent, now: now) else { return .failed(Self.noTime) }
        let span = (from: time.from, to: max(time.from, min(time.to, now)))
        guard summaries.enabled, !summaries.unread else { return .failed("No AI writes summaries at the moment, so nothing was sent. The user can choose one first.") }
        return whenDone { live in await live.fill(span.from, span.to, sent) }
    }

    /// The user agrees to these windows, for these receivers. With another
    /// window, or for another one, they are asked again.
    private func fill(_ from: Date, _ to: Date, _ sent: [String: Any]) async -> Control.Reply {
        guard let summaries, let found = await summaries.missing(from, to) else { return .failed("What is missing cannot be told at the moment. Nothing was changed.") }
        guard summaries.enabled, !summaries.unread else { return .failed(Self.moved) }
        guard !found.isEmpty else { return .failed("Nothing is missing in that time.") }
        let stamps = [found.from, found.to].map(SummaryInput.stamp)
        let notice = Notice(method: "write_summaries", about: [Self.request(sent), "\(summaries.agreed) \(summaries.writer.company) \(summaries.backup?.company ?? "")", stamps[1]] + (found.short + found.long).map(SummaryInput.stamp))
        if case .asks(let refused) = word(notice, sent) {
            return Self.offer(previews, notice, refused, "Nothing was sent yet. From \(stamps[0]) to \(stamps[1]), in whole windows, \(found.short.count) summaries of a quarter of an hour and \(found.long.count) of six hours are missing. For each, " + summaries.writer.sends + " The clipboard is part of them. " + (summaries.backup.map { "While \(summaries.writer.name) cannot be used, it goes to \($0.name) instead: \($0.sends)" } ?? ""))
        }
        summaries.fill(found.from, found.to)
        return json(["state": "started", "from": stamps[0], "to": stamps[1], "quarters": found.short.count, "sixHours": found.long.count, "next": "They are written one after another, the latest first. mac_history_summaries shows what is there."])
    }

    /// A time as one of the tools takes it. Nil where it is not one time.
    private static func time(_ sent: [String: Any], now: Date) -> (from: Date, to: Date)? {
        let from = sent["from"].map { ($0 as? String).flatMap(Query.date) }, to = sent["to"].map { ($0 as? String).flatMap(Query.date) }
        if sent["all"] as? Bool == true { return from == nil && to == nil ? (.distantPast, now) : nil }
        guard case .some(.some(let from)) = from, sent["all"] == nil else { return nil }
        guard let to else { return from < now ? (from, now) : nil }
        return to.flatMap { from < $0 ? (from, $0) : nil }
    }
    private static let noTime = "Nothing was changed. Give either from, and to if it is not now, as ISO 8601 times with a zone and from before to, or all alone."

    private func changeStatistics(_ sent: [String: Any], _ method: String) -> Control.Reply {
        let now = Date()
        guard let time = Self.time(sent, now: now), time.from < now else { return .failed(Self.noTime) }
        let action: Statistics.Action = method == "delete_statistics" ? .delete : sent["by"] as? String == "records" ? .records : .rule
        let span = Limits.micros(max(time.from, Date(timeIntervalSince1970: 0))) ..< Limits.micros(min(time.to, now))
        return whenDone { live in await live.changeStatistics(action, span, method, sent) }
    }

    /// The user agrees to this change. If it would be another one by now, they are asked again.
    private func changeStatistics(_ action: Statistics.Action, _ span: Range<Int64>, _ method: String, _ sent: [String: Any]) async -> Control.Reply {
        let live = root, store = StatisticsStore(folder: statistics), now = Limits.micros(Date())
        guard let plan = await Task.detached(operation: { try? Statistics.plan(action, live, store, span, now: now) }).value else { return .failed("The statistics, or the records they are made from, could not all be read. Nothing was changed.") }
        let change = plan.change, told = change.told
        guard !change.isEmpty else { return .failed("Nothing to do. " + told) }
        var settled = change
        // The end of all moves on by itself. What is written does not.
        settled = Statistics.Change(action: change.action, span: 0 ..< 0, minutes: change.minutes, goes: change.goes, fewer: change.fewer, vanish: change.vanish, returns: change.returns, stays: change.stays, strange: change.strange, mark: change.mark)
        let notice = Notice(method: method, about: [Self.request(sent), "\(settled)"])
        if case .asks(let refused) = word(notice, sent) { return Self.offer(previews, notice, refused, "Nothing was changed. " + told) }
        let written = await Task.detached { Result { try plan.carryOut(store, live) } }.value
        if case .failure(let error) = written, error is StatisticsStore.Stale { return .failed(Self.moved) }
        // Also where only a part of it could be written.
        if action == .delete || change.vanish > 0 {
            let affected = Limits.date(change.span.lowerBound)..<Limits.date(change.span.upperBound)
            desktopDataChanged.send(.statisticsRemoved(affected))
        } else { desktopDataChanged.send(.statistics) }
        guard (try? written.get()) != nil else { return .failed("Not all of it could be written. mac_history_statistics shows what is there now.") }
        return json([action == .delete ? "deletedQuarters" : "remadeQuarters": change.goes, "goneQuarters": change.vanish, "broughtBack": change.returns, "unchanged": change.stays,
                     "from": SummaryInput.stamp(Limits.date(change.span.lowerBound)), "to": SummaryInput.stamp(Limits.date(change.span.upperBound))])
    }

    /// Work that takes a moment, aside from the main thread, for a caller that waits elsewhere.
    private func whenDone(_ work: @escaping @MainActor @Sendable (Live) async -> Control.Reply) -> Control.Reply {
        final class Answer: @unchecked Sendable { var reply = Control.Reply.failed("Mac History is closing.") }
        return .later { [weak self] in
            let answer = Answer(), done = DispatchSemaphore(value: 0)
            Task { @MainActor in
                if let self { answer.reply = await work(self) }
                done.signal()
            }
            done.wait()
            return answer.reply
        }
    }

    private func rewriteSummary(_ sent: [String: Any]) -> Control.Reply {
        guard let summaries else { return .failed("Summaries are not available.") }
        guard let window = window(sent, orFile: summaries.resources) else { return .failed(Self.noWindow) }
        let sources = summaries.sources(window.level, window.start)
        return whenDone { live in
            let found = await Task.detached(operation: sources).value
            return live.rewriteSummary(sent, summaries, window, summaries.plan(window.level, window.start, found))
        }
    }

    private func rewriteSummary(_ sent: [String: Any], _ summaries: Summaries, _ window: (level: SummaryLevel, start: Date), _ plan: Summaries.Plan) -> Control.Reply {
        let old: [SummaryFile], what: String
        switch plan {
        case .refused(let why): return .failed(why + " Nothing was changed.")
        case .delete(let files): (old, what) = (files, "Nothing is left to write it from, so this deletes for good, without a new one: ")
        case .write(_, let files):
            let writers = [summaries.writer, summaries.backup].compactMap { $0 }
            let usage = window.level == .long ? writers.first(where: \.supportsWorkflows)?.workflowUsage ?? "" : ""
            let target = "Its records go to \(summaries.writer.name) (\(summaries.writer.company)) again, or while that cannot be used to \(summaries.backup.map { "\($0.name) (\($0.company))" } ?? "nobody")."
            old = files
            what = [target, usage, "Once the new text is there, this is replaced or deleted for good: "].filter { !$0.isEmpty }.joined(separator: " ")
        }
        if !old.isEmpty {
            let notice = Notice(method: "rewrite_summary", about: ["\(what)"] + names(old))
            if case .asks(let refused) = word(notice, sent) { return Self.offer(previews, notice, refused, "Nothing was changed. " + what + old.map(\.id).joined(separator: ", ") + ".") }
        }
        guard let deleted = summaries.carryOut(plan, window.level, window.start) else {
            return json(["state": "running", "next": "The status tells under summaryRewrite how it ended. Until then the old summary stays."])
        }
        return gone(deleted, window)
    }
}
