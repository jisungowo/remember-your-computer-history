import Darwin
import Foundation

/// One private index on the inode of a completed long summary. An atomic
/// replacement or deletion automatically removes it. Keep no copies of notes.
/// A later proposal refers to a particular revision, even when two extractions
/// happen to assign the same task identifiers.
struct WorkflowBatch: Codable {
    struct Source: Codable {
        let name, time, digest: String

        init(_ file: SummaryFile, _ text: String) {
            name = file.id
            time = SummaryInput.local(file.start)
            digest = Records.digest(Data(text.utf8))
        }
    }
    let revision: UUID
    let owner, digest: String
    let sources: [Source]
    var items = [WorkItem]()
    var proposal: Proposal?
    var dependencies = [UUID]()

    init(_ file: URL, _ text: String, _ sources: [Source]) {
        revision = UUID()
        owner = file.lastPathComponent
        digest = Records.digest(Data(text.utf8))
        self.sources = sources
    }

    private static let key = "local.machistory.workflows.v1"
    private static let limit = 64 * 1024
    static let history: TimeInterval = 14 * 86_400

    /// Check and attach through the same descriptor. Never follow a link or
    /// recreate a removed summary. Unsupported storage loses only this index.
    func save(to file: SummaryFile) throws {
        let handle = try PrivateFile.handle(file.url)
        defer { try? handle.close() }
        let data = try WorkDiscovery.encode(self)
        guard data.count <= Self.limit, owner == file.id,
              let contents = try handle.readToEnd(), Records.digest(contents) == digest,
              data.withUnsafeBytes({ fsetxattr(handle.fileDescriptor, Self.key, $0.baseAddress, data.count, 0, 0) }) == 0
        else { throw PrivateFile.invalid }
    }

    private static func index(_ handle: FileHandle) -> Data? {
        let size = fgetxattr(handle.fileDescriptor, key, nil, 0, 0, 0)
        guard size > 0, size <= limit else { return nil }
        var data = Data(count: size)
        guard data.withUnsafeMutableBytes({ fgetxattr(handle.fileDescriptor, key, $0.baseAddress, size, 0, 0) }) == size else { return nil }
        return data
    }

    static func read(_ file: SummaryFile) -> Self? {
        guard file.level == .long, let handle = try? PrivateFile.handle(file.url) else { return nil }
        defer { try? handle.close() }
        guard let data = index(handle), let batch = try? JSONDecoder().decode(Self.self, from: data), batch.owner == file.id,
              let contents = try? handle.readToEnd(), Records.digest(contents) == batch.digest,
              (1...6).contains(batch.items.count) else { return nil }
        return batch
    }

    /// A hint for navigation only. Always use read() and window() before
    /// counting a citation or showing anything from the saved proposal.
    private struct Links: Decodable {
        let revision: UUID
        let proposal: Proposal?

        static func peek(_ url: URL) -> Links? {
            guard let handle = try? PrivateFile.handle(url) else { return nil }
            defer { try? handle.close() }
            guard let data = index(handle) else { return nil }
            return try? JSONDecoder().decode(Self.self, from: data)
        }
    }

    enum Purpose { case extract, compare, display }

    /// Recheck every short file against the exact revision used to write the
    /// summary. Never resolve a path supplied by the index outside its folder.
    func window(_ file: SummaryFile, _ purpose: Purpose) throws -> WorkWindow {
        guard file.level == .long, owner == file.id, file.start < file.end,
              file.end.timeIntervalSince(file.start) <= 36_000,
              !sources.isEmpty, Set(sources.map(\.name)).count == sources.count else { throw PrivateFile.invalid }
        var notes = [SourceNote]()
        for source in sources {
            guard !source.name.contains("/"),
                  let short = SummaryFile(file.url.deletingLastPathComponent().appendingPathComponent(source.name)),
                  short.level != .long, short.start >= file.start, short.end <= file.end,
                  file.parts?.contains(short.start) == true,
                  let data = try? PrivateFile.read(short.url), Records.digest(data) == source.digest
            else { throw PrivateFile.invalid }
            if purpose != .display {
                guard let text = String(data: data, encoding: .utf8),
                      let note = SourceNote(text, time: source.time, full: purpose == .extract) else { throw PrivateFile.invalid }
                notes.append(note)
            }
        }
        return WorkWindow(start: file.start, end: file.end, items: items, notes: notes)
    }

    struct Entry {
        let file: SummaryFile
        let batch: WorkflowBatch
        let window: WorkWindow
    }

    static func entries(_ files: [SummaryFile], from: Date, through: Date, for purpose: Purpose) -> [Entry] {
        files.filter { $0.level == .long && $0.start >= from && $0.end <= through }
            .sorted { ($0.start, $0.id) < ($1.start, $1.id) }
            .compactMap { file in
                guard let batch = read(file), let window = try? batch.window(file, purpose) else { return nil }
                return Entry(file: file, batch: batch, window: window)
            }
    }

    /// A cold single-file query only needs the names of long summaries.
    /// Leave the window end and list of short source times unread until a
    /// saved proposal or one of its links actually needs validation.
    private struct Candidate {
        let url: URL
        let start: Date
        let known: SummaryFile?

        init(_ file: SummaryFile) {
            (url, start, known) = (file.url, file.start, file)
        }

        init?(_ url: URL) {
            guard let (level, start) = SummaryFile.identify(url), level == .long else { return nil }
            (self.url, self.start, known) = (url, start, nil)
        }
    }

    static func suggestion(_ file: SummaryFile, now: Date) -> SummaryFile.Suggestion? {
        guard file.level == .long, file.end <= now, Links.peek(file.url)?.proposal != nil else { return nil }
        let folder = file.url.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return nil }
        let candidates = names.filter { $0.hasSuffix("-6h-memory-summary.md") }.compactMap {
            Candidate(folder.appendingPathComponent($0))
        }
        return suggestions(candidates, now: now)[file.id]
    }

    static func suggestions(_ files: [SummaryFile], now: Date) -> [String: SummaryFile.Suggestion] {
        suggestions(files.filter { $0.level == .long && $0.end <= now }.map(Candidate.init), now: now)
    }

    /// Rebuild from surviving proposals, including the ones which were too
    /// early to show. Resolve each merged card to its latest supporting window.
    private static func suggestions(_ candidates: [Candidate], now: Date) -> [String: SummaryFile.Suggestion] {
        // Every proposal can still matter. Its dependencies must be strictly
        // earlier, so one newest-first pass can skip the contents of windows
        // with neither a proposal nor a reference from a later one.
        var wanted = Set<UUID>(), batches = [Entry]()
        let long = candidates.sorted { ($0.start, $0.url.lastPathComponent) > ($1.start, $1.url.lastPathComponent) }
        for candidate in long where candidate.start < now {
            guard let hint = Links.peek(candidate.url), hint.proposal != nil || wanted.contains(hint.revision),
                  let file = candidate.known ?? SummaryFile(candidate.url), file.end <= now,
                  let batch = read(file), batch.revision == hint.revision,
                  let window = try? batch.window(file, .display) else { continue }
            batches.append(Entry(file: file, batch: batch, window: window))
            if batch.proposal != nil { wanted.formUnion(batch.dependencies) }
        }
        // Enforce the discovery horizon separately for each proposal. Each
        // dependency must resolve exactly once, even if indexes repeat a UUID.
        let revisions = Dictionary(grouping: batches, by: \.batch.revision)
        var board = SuggestionBoard(), owners = [String: SummaryFile]()
        for entry in batches.reversed() {
            let batch = entry.batch, file = entry.file
            guard let proposal = batch.proposal, Set(batch.dependencies).count == batch.dependencies.count else { continue }
            let earlier = batch.dependencies.compactMap { revision -> Entry? in
                let matches = revisions[revision, default: []].filter {
                    $0.file.end <= file.start && file.start.timeIntervalSince($0.file.start) <= history
                }
                return matches.count == 1 ? matches.first : nil
            }
            guard earlier.count == batch.dependencies.count,
                  board.apply(proposal, current: batch.items, history: earlier.flatMap(\.batch.items)) else { continue }
            // A dependency can also contain an unrelated, repeated task.
            // Only cited tasks count. A proposal always cites a current
            // task, and its historical evidence ends before this window, so
            // the newest owner is itself a proposing long summary.
            let used = Set(proposal.citations)
            for source in earlier {
                for item in source.batch.items where used.contains(item.id) && owners[item.id] == nil {
                    owners[item.id] = source.file
                }
            }
            for item in batch.items where used.contains(item.id) { owners[item.id] = file }
        }
        var found = [String: SummaryFile.Suggestion]()
        var references = [[String]: [String]]()
        let cards = board.visibleCards.compactMap { card -> (latest: SummaryFile, card: Card)? in
            let evidence = card.ids.compactMap { owners[$0] }.sorted { ($0.end, $0.id) > ($1.end, $1.id) }
            guard let last = evidence.first else { return nil }
            var seen = Set<String>()
            references[card.ids] = evidence.map(\.id).filter { seen.insert($0).inserted }
            return (last, card)
        }.sorted { ($0.latest.end, $0.latest.id) > ($1.latest.end, $1.latest.id) }
        for card in SuggestionBoard.distinct(cards.map(\.card)) {
            guard let refs = references[card.ids], let last = refs.first else { continue }
            found[last] = SummaryFile.Suggestion(type: card.kind, name: card.name, detail: card.description,
                                                 weekdays: card.weekdays, references: Array(refs.prefix(8)),
                                                 explanation: card.explanation, english: card.language?.hasPrefix("English") == true)
        }
        return found
    }
}
