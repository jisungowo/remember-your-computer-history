import AppKit
import SwiftUI

enum Page: String, CaseIterable {
    case summary = "摘要", stats = "统计", clips = "剪贴板", raw = "原始记录", ai = "使用灵感"
    var label: String {
        switch self {
        case .summary: return Words.common.summary
        case .stats: return Words.common.stats
        case .clips: return Words.common.clipboard
        case .raw: return Words.common.records
        case .ai: return Words.mainUI.ideas
        }
    }
    var said: String {
        switch self {
        case .summary: return Words.mainUI.whatYouWorkedOn
        case .stats: return Words.mainUI.timeByAppAndWebsite
        case .clips: return Words.mainUI.itemsYouCopied
        case .raw: return Words.mainUI.activityByTimeAndApp
        case .ai: return Words.mainUI.promptsAndWorkflowSuggestions
        }
    }
}
enum Scale: String, CaseIterable { case day = "日", week = "7 天", month = "30 天", custom = "自选"
    var label:String {
        switch self {
        case .day: return Words.mainUI.day
        case .week: return Words.mainUI.sevenDays
        case .month: return Words.mainUI.thirtyDays
        case .custom: return Words.mainUI.custom
        }
    }
    var days: Int { self == .day || self == .custom ? 1 : self == .week ? 7 : 30 }
}
/// The summary under the pointer. Apart from the rest, since it changes with
/// every row that passes and only the strip above shows it.
@MainActor
final class Pointed: ObservableObject {
    @Published private(set) var note: String?
    var id: String? { get { note } set { if note != newValue { note = newValue } } }
}

/// Views track the properties they read. Navigation bookkeeping and AppKit
/// markers never participate in drawing the page.
@MainActor @Observable
final class DesktopStore {
    @ObservationIgnored weak var shell: Shell?
    let live: Live
    let defaults: UserDefaults
    var base: URL { live.base }
    let summaries: Summaries
    @ObservationIgnored private var reloadTask: Task<Void,Never>?
    @ObservationIgnored private var due = Parts()
    init(live: Live, summaries: Summaries) {
        self.live = live
        let prefs = DesktopOptions.defaults(for:live.root)
        defaults = prefs
        self.composer = Composer(base:live.root.deletingLastPathComponent())
        self.summaries = summaries
        pages = Page.saved(in:prefs)
        records = RecordsState(prefs)
        language = UILanguage(rawValue:prefs.string(forKey:"ui.language") ?? "") ?? .system
        UILanguage.current = language
        page = pages.first ?? .summary
        if page == .clips { scale = .week }
    }


    var page = Page.summary
    var pages = Page.standard
    var prefTab = PrefTab.pages
    var language = UILanguage.current {
        didSet {
            UILanguage.current = language
            defaults.set(language.rawValue,forKey:"ui.language")
            DesktopOptions.changed.send()
        }
    }
    var sortTopicsByCount = true
    var byTopic = false
    var openedTopics = Set<String>()
    let composer: Composer
    var custom = AcrossDays()
    var scale = Scale.day { didSet {
        if scale != oldValue { day = max(day, HistoryDay.oldest + length - 1); range = nil; changedTime() }
    } }
    var day = 0 { didSet { if day != oldValue && !restoring { range = nil; changedTime() } } }
    var range: Range<Int>? { didSet {
        let adjusted = exact != nil
        exact = nil
        if adjusted || range != oldValue { changedTime() }
    } }
    var exact: Range<Int>?
    var focus: String?
    var visibleStatFocus: String?
    var expandedApps = false
    var expandedSites = false
    let pointed = Pointed()
    var finding = false
    func closeSearch() {
        finding = false
        if !query.isEmpty { query = "" }
    }
    var query = "" {
        willSet {
            // Capture the visible scroller before the first character
            // replaces the reader or the list with the search results.
            if !restoring && query.isEmpty && !newValue.isEmpty { beforeSearch.append(snapshot()) }
        }
        didSet {
            guard oldValue != query && !restoring else { return }
            if query.isEmpty, let before = beforeSearch.popLast() {
                restore(before)
            } else {
                if oldValue.isEmpty { search = SearchState(domain: page.searchDomain, records: records) }
                else { search.selection = nil; search.expanded = []; search.more = 0 }
                records = RecordsState(defaults); anchor = nil
                target = nil; term = ""
            }
        }
    }
    var records: RecordsState
    var target: String?
    var term = ""
    var readerToggles = Set<Int>()
    var openParts: Set<String> = []

    var history = [Location]()
    var scrollTick = 0
    @ObservationIgnored var locateTask: Task<Void,Never>?
    var dialog: Dialog?
    @ObservationIgnored var beforeSearch = [Location]()
    @ObservationIgnored var restoring = false
    @ObservationIgnored var scrollID = "top"
    @ObservationIgnored var scrollPosition: ReadingPosition?
    @ObservationIgnored weak var readerMarker:NSView?
    @ObservationIgnored weak var pageMarker:NSView?
    @ObservationIgnored var savedPages = [Page: PageVisit]()
    @ObservationIgnored var anchor: String?
    let source = RecordSource()
    let stats = StatsSource()
    let results = Matches()
    var search = SearchState()
    private(set) var noteIndex = NoteIndex()
    var notes: [Note] { noteIndex.all }
    let reading = SummaryReader()
    var reader: Note? {
        get { reading.note }
        set { reading.show(newValue, in: self) }
    }
    var readerSection = ""
    /// Each goes up when its source has to be read again. What is shown stays
    /// until that has been done. See `forget` for what must not stay.
    private(set) var versions = Versions()
    // Suggestions can expire as time passes, even with identical files.
    private(set) var suggestionVersion = 0
    struct Versions: Equatable { var notes = 0, records = 0, statistics = 0 }
    struct Parts: OptionSet {
        let rawValue: Int
        static let notes = Parts(rawValue:1), others = Parts(rawValue:2), manual = Parts(rawValue:4)
    }
    @ObservationIgnored var place: Place?
    /// The views behind the rows, which go with them.
    let rowSpots = NSHashTable<NSView>.weakObjects()
    private(set) var now = Date()
    private(set) var today = HistoryDay.base

    // Views bound to a day move at midnight, not on every clock tick.
    func updateTime(_ instant: Date = Date()) {
        now = instant
        let midnight = HistoryDay.calendar.startOfDay(for: instant)
        guard today != midnight else { return }
        // Only an explicit record link is pinned to an absolute day.
        // A regular “today” list follows the calendar.
        if let pinned = recordDate {
            let was = restoring
            restoring = true
            day = HistoryDay.offset(pinned, relativeTo:midnight)
            restoring = was
        }
        today = midnight
    }
    var recordDate: Date? {
        guard target != nil, page == .clips || page == .raw else { return nil }
        return HistoryDay.date(day, relativeTo:today)
    }
    var said = ""
    var loading = false
    var failure = ""
    var interval: Range<Date> {
        let a = days.first ?? day
        let lower = HistoryDay.start(a,seconds(a).lowerBound, relativeTo:today)
        return lower ..< max(lower,HistoryDay.start(day,seconds(day).upperBound, relativeTo:today))
    }
    func reload(_ parts: Parts = [.notes, .others, .manual]) {
        // One that is cut short is made up for by the next.
        updateTime()
        due.formUnion(parts)
        reloadTask?.cancel()
        loading = true
        reloadTask = Task {
            do {
                let previous = noteIndex
                let fetched = try await DesktopQuery.read { query in
                    try Notes.changes(in: query.summaries, from: previous)
                }
                guard !Task.isCancelled else { return }
                let moves = fetched != nil && page == .summary && query.isEmpty
                if moves { keepPlace() }
                let retry = !failure.isEmpty || due.contains(.manual)
                if let fetched {
                    noteIndex = fetched
                    results.keepNotes(in: fetched)
                    composer.feed.keepSources(in: fetched)
                }
                if !failure.isEmpty { failure = "" }
                if fetched != nil || (due.contains(.others) && hasSavedMatch) { refreshVisits() }
                if moves { settle() }
                if let old = reader, fetched != nil || reading.unavailable { reader = noteIndex[old.id] }
                if fetched != nil || retry { versions.notes += 1 }
            } catch {
                guard !Task.isCancelled else { return }
                reading.invalidate()
                results.keepNotes(in: NoteIndex())
                composer.feed = SuggestionFeed()
                versions.notes += 1
                failure = L("无法读取摘要文件。请检查电脑历史的数据目录。","Couldn’t read summaries. Check your data folder.")
            }
            loading = false
            suggestionVersion += 1
            if due.contains(.others) { versions.records += 1; versions.statistics += 1 }
            due = []
        }
    }
    func refreshStatistics() {
        updateTime(); versions.statistics += 1
    }
    /// Records of this time are gone. Everything that could show one of them
    /// is emptied at once and read again. Summaries, drafts and the way back
    /// do not rest on them and stay.
    func forget(_ span: Erase.Span) {
        // A list also reads what was copied shortly before its time.
        func gone(_ shown: Range<Date>) -> Bool { shown.lowerBound.addingTimeInterval(-2) < span.upperBound && span.lowerBound < shown.upperBound }
        let list = source.forget(gone), found = results.forget(gone), figures = stats.forget(gone)
        if query.isEmpty ? (page == .stats ? figures : list && (page == .raw || page == .clips)) : found {
            keepPlace(); scrollID = ""
        }
        if found { search.selection = nil }
        records.match = nil
        if let quarter = snapshot().recordTime, gone(quarter) { target = nil; term = ""; records.deselect() }
        forgetTargets(gone)
        refreshStatistics(); versions.records += 1
    }
    func close() {
        reloadTask?.cancel()
        locateTask?.cancel()
        Notes.invalidate()
        source.invalidate()
        results.invalidate()
        stats.invalidate()
        composer.feed = SuggestionFeed()
        composer.proposal = nil
        composer.proposalDrafts = [:]
        noteIndex = NoteIndex()
        reader = nil
        savedPages.removeAll()
        history.removeAll()
        beforeSearch.removeAll()
        query = ""
        term = ""
        dialog = nil
        loading = false
    }

    var inTime: [Note] { noteIndex.overlapping(interval) }
    var shown: [Note] { fold(inTime) }
    func fold(_ all: [Note]) -> [Note] {
        if scale == .day && range != nil {
            let shorts = all.filter { !$0.long }
            if !shorts.isEmpty { return shorts }
        }
        return Notes.timeline(all)
    }
    func openNote(_ note:Note, section:String = "") {
        var place = snapshot()
        if query.isEmpty && page == .summary && reader == nil && !byTopic { place.anchor = note.id }
        history.append(place)
        restoring = true
        finding = false; term = query.isEmpty ? term : query; query = ""
        reader = note; readerSection = section; readerToggles = []; page = .summary; pointed.id = nil
        target = note.id; records = RecordsState(defaults); anchor = nil
        restoring = false; scrollTo(section.isEmpty ? "top" : section)
    }
    func evidence(_ n:Note,clips:Bool = false) {
        inspect(clips ? .clips:.raw,day:offset(n.start),range:nil)
        term = ""
        setSpan(n.start, n.end)
    }
    var length: Int { scale == .custom ? custom.distance + 1 : scale.days }
    var days: [Int] { Array(max(HistoryDay.oldest, day - length + 1) ... day) }
    var canForward: Bool { day < 0 }
    func step(_ by: Int) {
        day = max(HistoryDay.oldest + length - 1, min(0, day + by * length))
    }
    var rangeTitle: String {
        if scale == .custom {
            let a = HistoryDay.short(days.first!, relativeTo:today) + " " + HistoryDay.clockOrSeconds(custom.start)
            let b = HistoryDay.short(day, relativeTo:today) + " " + HistoryDay.clockOrSeconds(custom.end)
            return a + " – " + b
        }
        return scale == .day ? HistoryDay.full(day, relativeTo:today) : "\(HistoryDay.short(days.first!, relativeTo:today)) – \(HistoryDay.short(day, relativeTo:today))"
    }
    var selectedSeconds: Range<Int> {
        if let exact { return exact }
        let q = range ?? 0..<96
        return q.lowerBound * 900 ..< q.upperBound * 900
    }
    var rangeLabel: String {
        let r = selectedSeconds
        let clock = r.lowerBound % 60 == 0 && r.upperBound % 60 == 0 ? HistoryDay.clock : HistoryDay.clocks
        return clock(r.lowerBound) + "–" + clock(r.upperBound)
    }
    func seconds(_ d: Int) -> Range<Int> {
        guard scale == .custom else { return selectedSeconds }
        return (d == day - custom.distance ? custom.start : 0) ..< (d == day ? custom.end : 86400)
    }
    func minutesSpan(_ d: Int) -> Range<Int> {
        let r = seconds(d)
        return r.lowerBound / 60 * 60 ..< (r.upperBound + 59) / 60 * 60
    }
    func quarters(_ d: Int) -> Range<Int> {
        let r = seconds(d)
        return r.lowerBound / 900 ..< (r.upperBound + 899) / 900
    }
    func copy(_ text: String, _ note: String = L("已复制","Copied"), onSuccess: (() -> Void)? = nil) {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else {
            tell(L("未能复制，请重试","Couldn’t copy. Try again.")); return
        }
        if let onSuccess { onSuccess() } else { tell(note) }
    }
    @ObservationIgnored private var telling = 0
    func tell(_ text: String) {
        said = text; telling += 1
        let mine = telling
        Task { try? await Task.sleep(nanoseconds: 4_000_000_000); if telling == mine { said = "" } }
    }

}
