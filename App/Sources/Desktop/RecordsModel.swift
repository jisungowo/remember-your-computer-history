import AppKit
import SwiftUI

// Queries pass short redacted snippets to the list. Open a record to read its fields.
struct Hit: Identifiable {
    let ref: String, date: Date, app: String, action: String, kind: String
    let title: String, url: String, excerpt: String, field: String, offset: Int
    let fields: [String:Int], marks: [String], digest: String, truncated: Bool
    let mode: String, direction: String, events: Int, button: String, count: Int
    let route: String, change: Int?, missed: Int, until: Date?, precision: TimeInterval
    var id: String { ref }
    var day: Int { HistoryDay.offset(date) }
    var sec: Int { HistoryDay.seconds(date) }
    let origin:String
    private(set) var previewText: String?
    var possibleRestore = false
    var masked = false
    var temporary: Bool { origin == "temporary" || marks.contains("org.nspasteboard.TransientType") }
    var restored: Bool { origin == "restored" || possibleRestore }
    var automatic: Bool { temporary || restored }
    var secondaryLabel: String {
        if temporary { return Words.events.temporary }
        if restored { return origin == "restored" ? Words.events.restored : Words.events.likelyRestored }
        if origin == "after_temporary" { return Words.events.afterTemporary }
        if origin == "other_device" || marks.contains("com.apple.is-remote-clipboard") { return Words.events.otherDevice }
        return ""
    }
    var hidden: Bool { masked || marks.contains("org.nspasteboard.ConcealedType") }
    var isClipboard: Bool { action == "clipboard" }
    var file: Bool { kind == "clipboard.files" }
    var reusable: Bool { isClipboard && !hidden && (fields["clipboard"] ?? 0) > 0 }
    var copyLabel: String { truncated ? Words.events.copySavedPart : file ? Words.events.copyPath : Words.events.copy }
    /// Previews travel with the redacted hit. Never share a snippet with
    /// another row solely because their clipboard digests are the same.
    var listPreview: String? {
        guard !hidden, previewKey != nil else { return nil }
        guard let previewText else { return Words.events.openToRetryPreview }
        return RecordDetail.redacted(previewText) ? Words.events.partiallyHidden : previewText
    }

    init?(_ row:[String:Any]) {
        guard let ref = row["ref"] as? String, let date = row["time"] as? Date ?? DesktopQuery.date(row["time"] as? String ?? "") else { return nil }
        self.ref = ref; self.date = date
        precision = row["tick"] == nil ? 1 : 0.001
        app = row["app"] as? String ?? ""
        action = row["action"] as? String ?? "other"
        kind = row["kind"] as? String ?? ""
        let text = row["untrusted"] as? [String:Any] ?? [:]
        title = text["title"] as? String ?? ""
        url = text["url"] as? String ?? ""
        excerpt = text["excerpt"] as? String ?? ""
        let start = row["excerpt_from"] as? [String:Any]
        field = start?["field"] as? String ?? ""
        offset = start?["offset"] as? Int ?? 0
        fields = row["fields"] as? [String:Int] ?? [:]
        origin = row["origin"] as? String ?? ""
        marks = row["marks"] as? [String] ?? []
        if action == "clipboard" {
            masked = row["masked"] as? Bool == true || ["clipboard","url","excerpt"].contains { field in
                (text[field] as? String).map(RecordDetail.redacted) == true
            }
        }
        digest = row["digest"] as? String ?? ""
        let missing = row["missing"] as? [[String:Any]] ?? []
        truncated = row["truncated"] as? Bool == true || missing.contains { $0["part"] as? String == "paths" }
        mode = row["screen_mode"] as? String ?? ""
        let scroll = row["scroll"] as? [String:Any]
        direction = scroll?["direction"] as? String ?? ""
        events = scroll?["events"] as? Int ?? 0
        button = row["mouse_button"] as? String ?? ""
        count = row["count"] as? Int ?? 0
        route = row["route"] as? String ?? ""
        change = row["change"] as? Int
        missed = row["missed"] as? Int ?? 0
        until = row["until"] as? Date ?? (row["until"] as? String).flatMap(DesktopQuery.date)
        if !hidden, let key = previewKey, let fields = text["preview"] as? [String:String], let snippet = fields[key] {
            previewText = preview(snippet, field: key)
        }
    }

    static var actions: [(String,String)] { [
        ("snapshot",Words.history.snapshot), ("editor",Words.events.textField), ("input",Words.events.typing), ("selection",Words.events.selection), ("clipboard",Words.common.clipboard),
        ("copy",Words.events.copyKey), ("paste",Words.events.pasteKey), ("cut",Words.events.cutKey), ("shortcut",Words.events.shortcut), ("return",Words.events.returnLabel),
        ("submit",Words.events.submit), ("escape",Words.events.escape), ("click",Words.events.click), ("context_menu",Words.events.contextMenu), ("scroll",Words.history.scroll),
        ("drag",Words.events.drag), ("window",Words.events.window), ("activate",Words.events.switchIn), ("deactivate",Words.events.switchOut), ("system",Words.events.system), ("other",Words.events.other)
    ] }
    var label: String {
        switch action {
        case "editor":
            if kind == "local.editor_edit" { return NativeText.edit }
            return kind == "local.editor_value_changed" ? Words.events.valueChange : Words.events.textField
        case "snapshot": return mode == "rowEdits" ? Words.events.screenChange : Words.history.snapshot
        case "scroll": return ["up":Words.events.scrollUp,"down":Words.events.scrollDown,"left":Words.events.scrollLeft,"right":Words.events.scrollRight][direction] ?? Words.history.scroll
        case "click": return button == "right" ? Words.events.rightClick : Words.events.click
        case "clipboard": return automatic ? secondaryLabel : file ? Words.events.filePath : Words.common.clipboard
        default: return Self.actions.first(where: { $0.0 == action })?.1 ?? Words.events.other
        }
    }
    var placeholder: String {
        if hidden { return Words.history.hiddenContent }
        if kind == "clipboard.empty" { return Words.events.clipboardCleared }
        if !reusable { return Words.events.noTextSaved }
        return file ? Words.events.filePath : Words.events.clipboardText
    }
    var text: String {
        if isClipboard && hidden { return placeholder }
        return [excerpt, title, url].first(where: { !$0.isEmpty }) ?? (isClipboard ? placeholder : label)
    }
    var countText: String {
        if action == "scroll", events > 1 { return Words.events.events(events: "\(events)") }
        if file && count > 0 { return Words.history.countItems(count: count) }
        if fields["command"] != nil { return "" }
        let keys = ["edit","editor","input","selected","clipboard","click_selected","button"] + (action == "snapshot" ? ["screen"] : [])
        for key in keys {
            if let n = fields[key] {
                if n == 0 { return key == "editor" ? Words.events.cleared : Words.events.chars }
                return Words.details.countChars(count: n)
            }
        }
        return ""
    }
    var fieldOrder: [String] {
        let keys = ["edit","editor","input","committed","command","selected","selected_items","selection_target","button","click_selected","click_value","clipboard","origin_title","origin_control","destination_title","destination_control","screen","on_screen","full_screen","document","title","url","app","window_identifier"]
        return keys.filter { fields[$0] != nil } + fields.keys.filter { !keys.contains($0) }.sorted()
    }
    static var names: [String:String] { [
        "screen":Words.events.capturedText, "on_screen":Words.events.visibleText, "full_screen":Words.events.fullScreen, "edit":Words.events.thisEdit, "editor":Words.events.fullText,
        "input":Words.events.keystrokes, "committed":Words.events.committedText, "command":Words.events.keys, "selected":Words.events.selectedText, "selected_items":Words.events.selectedItems,
        "selection_target":Words.events.selectionTarget, "button":Words.events.controlName, "click_selected":Words.events.selectedOnClick, "click_value":Words.events.controlValue,
        "clipboard":Words.events.clipboard, "origin_title":Words.events.sourceWindow, "origin_control":Words.events.dragSource, "destination_title":Words.events.targetWindow,
        "destination_control":Words.events.dropTarget, "document":Words.events.document, "title":Words.events.windowTitle, "url":Words.provider.url, "app":Words.events.appName,"window_identifier":Words.events.windowId
    ] }
}

/// A lazy list can discard an offscreen row during a refresh. Keep only
/// the reading controls with the open record, never a second copy of its text.
@MainActor @Observable final class RecordPosition {
    var field = ""
    var start = 0
    var compact = true
    var sourceOpen = false
    /// The requested range survives a remount. Only the view holds the text.
    var clipWindow: Range<Int>?
    @ObservationIgnored var visible: Range<Int>?
    /// Reserve the previous height during a new, verified read. Storing
    /// geometry must never require retaining a copy of the record.
    @ObservationIgnored var inspectorHeight: CGFloat?
}

struct RecordsState {
    // 时间条只提出定位请求，不改变范围、分组和可见性筛选。
    var pendingQuarter: Int?
    var selection: String?
    /// Those that are open, each until it is closed itself.
    var opened = [String: RecordPosition]()
    var kinds = Set<String>(), apps = Set<String>()
    var kind:String {
        get { kinds.count == 1 ? kinds.first! : "" }
        set { kinds = newValue.isEmpty ? [] : [newValue] }
    }
    var app:String {
        get { apps.count == 1 ? apps.first! : "" }
        set { apps = newValue.isEmpty ? [] : [newValue] }
    }
    var combine = true, includeTemporary = false, includeUnavailable = false
    var openGroups = Set<String>()
    /// Save the tail of the displayed page by length. A collapsed run
    /// needs its following rows too, or it ceases to be a run on return.
    struct Landing {
        let group: String, ref: String, length: Int
    }
    var landing: Landing?
    var landingGroup: String? { landing?.group }
    var counts = [String:Int]()
    static let clipPage = 40
    static let rawStep = 16
    var match: Hit?
    var pageIndex = 0
    var unfolded = Set<String>()
    @MainActor init(_ pref:UserDefaults = .standard) {
        includeTemporary = pref.bool(forKey:"clips.automatic")
        includeUnavailable = pref.bool(forKey:"clips.unavailable")
        combine = !pref.bool(forKey:"clips.separate")
    }
    mutating func deselect() { landing = nil; pendingQuarter = nil; selection = nil; opened.removeAll() }
    mutating func resetRaw() { deselect(); match = nil; pageIndex = 0; unfolded.removeAll(); openGroups.removeAll(); counts.removeAll() }
}

struct RecordScope: Hashable {
    let interval: Range<Date>, clips: Bool, apps: Set<String>, kinds: Set<String>, target: String?
    let session:String?
    var filtered:Bool { !apps.isEmpty || !kinds.isEmpty }
    init(_ scope:RecordScope,activity:ActivityGroup) {
        interval = activity.interval; clips = false
        session = activity.session; apps = [activity.app]
        kinds = activity.kinds; target = nil
    }
    @MainActor init(_ store: DesktopStore, _ clips: Bool) {
        session = nil
        interval = store.interval; self.clips = clips
        apps = clips || store.target != nil ? [] : store.records.apps
        kinds = clips ? ["clipboard"] : store.target == nil ? store.records.kinds : []
        target = store.target
    }
}

struct RecordBatch {
    var hits: [Hit] = []
    var omitted = 0
    var issues = false
    var focused = false
    var total = 0
    var next: DesktopRows.Cursor?
}

struct RecordGroup: Identifiable {
    var hit: Hit
    var rows: [Hit]
    /// The newest one at the time it was opened. It is still the same run after it has grown.
    var opened: String?
    var isRun: Bool { !hit.isClipboard && rows.count > 1 }
    var id: String { isRun ? "run-" + (opened ?? hit.id) : hit.id }
    var heading: String?
}

struct RecordDetail {
    let hit: Hit, values: [String:String], writer: String
    struct Session {
        let id: String, started: Date, version: String?, build: Int?, previous: String?, breakSeconds: Double?
        init(_ run: Live.Run) {
            id = run.id.uuidString
            started = run.started
            version = run.appVersion
            build = run.appBuild
            previous = run.previousRunID?.uuidString
            breakSeconds = run.updateBreakSeconds
        }
    }
    let session: Session?
    let missing: [String]
    var lostFrame: Bool { hit.mode == "rowEdits" && hit.fields["full_screen"] == nil }
    init(_ json: [String:Any], session: Session? = nil) throws {
        self.session = session
        missing = (json["missing"] as? [[String:Any]] ?? []).compactMap { item in
            guard let part = item["part"] as? String else { return nil }
            return [part, item["reason"] as? String].compactMap { $0 }.joined(separator: " · ")
        }
        guard let hit = Hit(json) else { throw DesktopQuery.Failure.invalid }
        self.hit = hit
        let raw = json["untrusted"] as? [String:Any] ?? [:]
        values = hit.hidden ? [:] : raw.compactMapValues { $0 as? String }
        let source = raw["writer"] as? String ?? ""
        writer = hit.hidden || RecordDetail.redacted(source) ? "" : source
    }
    static func read(_ query: Query, _ ref: String, field: String? = nil, offset: Int = 0, entireField: Bool = false) throws -> RecordDetail {
        var session: Session?
        let answer = try query.show(ref, field: field, offset: offset, entireField: entireField) { session = Session($0) }
        return try RecordDetail(answer, session: session)
    }
    static func read(_ ref: String, field: String? = nil, offset: Int = 0) async throws -> RecordDetail {
        try await DesktopQuery.read { query in try read(query, ref, field: field, offset: offset) }
    }
    static func full(_ ref: String, _ field: String) async throws -> String {
        try await DesktopQuery.read { query in
            let data = try RecordDetail(query.show(ref, field: field, entireField: true))
            guard let text = data.values[field], text.unicodeScalars.count == data.hit.fields[field] else {
                throw DesktopQuery.Failure.invalid
            }
            return text
        }
    }
    static func redacted(_ value: String) -> Bool {
        guard value.contains("[REDACTED_") else { return false }
        return ["SECRET","API_KEY","AWS_ACCESS_KEY","BEARER_TOKEN","CREDIT_CARD","PRIVATE_KEY"].contains { value.contains("[REDACTED_" + $0 + "]") }
    }
}

@Observable @MainActor final class RecordSource {
    private(set) var activity = [RecordScope:ActivityIndex]()
    private var snapshot: (interval: Range<Date>, version: Int, rows: DesktopRows, apps: Set<String>)?
    @ObservationIgnored private var version = -1
    /// What was read since the version last went up. The rest is still shown.
    @ObservationIgnored private var current = Set<RecordScope>()
    /// Opened groups whose rows were taken away, to be read with the list.
    @ObservationIgnored private var reopen = Set<RecordScope>()
    /// Goes up with every new list of groups.
    private(set) var edition = 0
    @ObservationIgnored private var generation = UUID()
    func availableApps(_ scope: RecordScope) -> Set<String> {
        guard let snapshot, snapshot.interval == scope.interval else { return scope.apps }
        return snapshot.apps.union(scope.apps)
    }
    private(set) var pages = [RecordScope:[RecordBatch]]()
    private(set) var loading: RecordScope?
    private(set) var message = ""
    @ObservationIgnored private var order = [RecordScope]()
    @ObservationIgnored private var stamp = UUID()
    private var grouped: ClipIndex?
    @ObservationIgnored private var detailCache = [String:RecordDetail]()
    @ObservationIgnored private var copyTask: Task<Void,Never>?

    func batch(_ scope: RecordScope, _ page: Int) -> RecordBatch? {
        guard let list = pages[scope], list.indices.contains(page) else { return nil }
        return list[page]
    }
    func clipIndex(_ scope: RecordScope, _ state: RecordsState) -> ClipIndex? {
        grouped?.options == ClipIndex.Options(scope, state) ? grouped : nil
    }

    func clipGroups(_ scope: RecordScope, _ state: RecordsState) -> [RecordGroup] {
        clipIndex(scope, state)?.groups ?? []
    }

    func groups(_ scope:RecordScope, _ state:RecordsState) -> [RecordGroup] {
        if scope.clips {
            let all = clipGroups(scope,state)
            return Array(all.dropFirst(state.pageIndex * RecordsState.clipPage).prefix(RecordsState.clipPage))
        }
        if scope.target != nil {
            return rawGroups(batch(scope,state.pageIndex)?.hits ?? [],scope:scope,state:state)
        }
        return (activity[scope]?.activities ?? []).filter { state.openGroups.contains($0.id) }
            .flatMap { children($0,scope,state).groups }
    }
    func children(_ group:ActivityGroup,_ scope:RecordScope,_ state:RecordsState) -> (groups:[RecordGroup],more:Bool) {
        let key = group.scope(scope), count = state.counts[group.id] ?? RecordsState.rawStep
        let all = pages[key] ?? []
        let hits = Array(all.lazy.flatMap(\.hits).prefix(count))
        var rows = rawGroups(hits,scope:key,state:state)
        for i in rows.indices where rows[i].heading == group.title { rows[i].heading = nil }
        return (rows, all.reduce(0) { $0 + $1.hits.count } > count || (all.last?.omitted ?? 0) > 0)
    }
    private func rawGroups(_ hits:[Hit], scope:RecordScope, state:RecordsState) -> [RecordGroup] {
        // 只合并同一窗口短时间内连续的快照或滚动。筛选单一操作、核对某条命中时保留逐条阅读。
        var groups = [RecordGroup](), i = 0
        while i < hits.count {
            let hit = hits[i]
            var j = i+1
            if scope.kinds.isEmpty && ["snapshot","scroll"].contains(hit.action) {
                while j < hits.count && hits[j].app == hit.app && hits[j].title == hit.title &&
                      hits[j].action == hit.action && abs(hit.date.timeIntervalSince(hits[j].date)) <= 75 { j += 1 }
            } else if hit.action == "shortcut", hit.previewText != nil {
                while j < hits.count && hits[j].app == hit.app && hits[j].title == hit.title && hits[j].action == hit.action &&
                      hits[j].previewText == hit.previewText && abs(hits[j-1].date.timeIntervalSince(hits[j].date)) <= 2 { j += 1 }
            }
            let span = Array(hits[i..<j])
            let run = RecordGroup(hit:hit,rows:span,opened:span.first { state.unfolded.contains("run-" + $0.id) }?.id)
            if span.count >= 3 && !span.contains(where:{ $0.id == scope.target }) {
                groups.append(run)
                if state.unfolded.contains(run.id) {
                    groups += span.map { RecordGroup(hit:$0,rows:[$0]) }
                }
            } else {
                groups += span.map { RecordGroup(hit:$0,rows:[$0]) }
            }
            i = j
        }
        // 先找同一次切入应用里的第一个窗口名。剪贴板项只有前台应用，不另起小标题。
        var owner:String?, title = ""
        for i in groups.indices {
            let h = groups[i].hit
            if h.app != owner {
                owner = h.app
                title = groups[i...].prefix(while:{ $0.hit.app == owner }).first(where:{ !$0.hit.title.isEmpty })?.hit.title ?? ""
                groups[i].heading = title
            } else if !h.title.isEmpty && h.title != title {
                title = h.title
                groups[i].heading = title
            }
        }
        return groups
    }
    func detail(_ ref: String, clipboard: Bool = false) async throws -> RecordDetail {
        if let value = detailCache[ref],
           !clipboard || value.values["clipboard"]?.unicodeScalars.count == value.hit.fields["clipboard"] {
            return value
        }
        let ticket = generation, list = stamp
        // The recorder already bounds clipboard entries. Verify the row
        // once for the expanded view instead of replaying on every click.
        let result = try await DesktopQuery.read { query in
            try RecordDetail.read(query, ref, field: clipboard ? "clipboard" : nil, entireField: clipboard)
        }
        try Task.checkCancellation()
        guard ticket == generation else { throw CancellationError() }
        // An unrelated expiry may have invalidated cached references.
        // Finish the visible read without repopulating that old cache.
        guard list == stamp else { return result }
        if detailCache.count >= 72 { detailCache.removeAll() }
        detailCache[ref] = result
        return result
    }
    private func fetch(_ scope: RecordScope, previous: RecordBatch?) async throws -> RecordBatch {
        try await DesktopQuery.read { query in
            if let next = previous?.next { return try next.next() }
            guard previous == nil else { return RecordBatch() }
            let result = try DesktopRows(query, interval: scope.interval, session: scope.session)
            return try result.page(target: scope.target)
        }
    }
    func invalidate() {
        stamp = UUID()
        copyTask?.cancel()
        copyTask = nil
        loading = nil
        message = ""
        generation = UUID()
        pages = [:]; activity = [:]; snapshot = nil; order = []; detailCache = [:]; grouped = nil
        current = []; reopen = []
    }
    /// True if something was shown of that time.
    func forget(_ gone: (Range<Date>) -> Bool) -> Bool {
        // What is being read may still hold it.
        stamp = UUID(); loading = nil
        copyTask?.cancel()
        detailCache = [:]
        // A linked row may lie just outside the selected interval.
        guard snapshot.map({ gone($0.interval) }) == true ||
                (order + Array(pages.keys)).contains(where: { $0.target != nil || gone($0.interval) }) else { return false }
        let opened = Set(pages.keys.filter { $0.session != nil }).union(reopen)
        invalidate()
        reopen = opened
        return true
    }
    /// Puts what was read in the place of what is shown, all at once.
    private func show(_ scope: RecordScope, in store: DesktopStore, _ change: () -> Void) {
        let again = !current.contains(scope) && (pages[scope] != nil || activity[scope] != nil)
        if again { store.keepPlace() }
        change()
        current.insert(scope)
        if again, scope.clips { follow(scope, in: store) }
        store.settle()
    }
    /// New entries move the others to the next page, and one that was copied
    /// again goes to the top with its newer copies.
    private func follow(_ scope: RecordScope, in store: DesktopStore) {
        let all = clipGroups(scope, store.records)
        if let row = store.place?.rows.lazy.compactMap({ row in all.firstIndex { $0.id == row.id } }).first { store.records.pageIndex = row / RecordsState.clipPage }
        for id in Set(store.records.opened.keys).union([store.records.selection].compactMap { $0 }) where !all.contains(where: { $0.id == id }) {
            guard let group = all.first(where: { $0.rows.contains { $0.id == id } }) else { continue }
            if let position = store.records.opened.removeValue(forKey: id) { store.records.opened[group.id] = position }
            if store.records.selection == id { store.records.selection = group.id }
        }
    }
    private func activate(_ scope: RecordScope, _ version: Int) {
        if version != self.version {
            self.version = version
            detailCache = [:]; current = []; order = []
            if grouped?.options.scope != scope { grouped = nil }
            activity = activity.filter { $0.key == scope }
            pages = pages.filter { $0.key == scope || (!scope.clips && $0.key.session != nil) }
        }
        order.removeAll { $0 == scope }; order.append(scope)
        if order.count > 10 {
            let expired = order.removeFirst()
            activity[expired] = nil; pages[expired] = nil
            if grouped?.options.scope == expired { grouped = nil }
        }
        // Holding an old record page also holds its file maps. Keep those
        // only for the current raw-record request and its expanded children.
        if !scope.clips {
            activity = activity.filter { $0.key == scope }
            pages = pages.filter { $0.key.clips || $0.key == scope ||
                ($0.key.session != nil && scope.interval.overlaps($0.key.interval) && $0.key.kinds == scope.kinds) }
        }
        current = current.filter { pages[$0] != nil || activity[$0] != nil }
    }
    func load(_ scope:RecordScope, version:Int, state:RecordsState, store:DesktopStore) async {
        let ticket = UUID(); stamp = ticket
        loading = scope; message = ""
        defer { if stamp == ticket { loading = nil } }
        activate(scope, version)
        do {
            if scope.clips {
                let options = ClipIndex.Options(scope, state)
                if !current.contains(scope) || grouped?.options != options {
                    let cached = current.contains(scope) ? batch(scope, 0) : nil
                    let (page, index) = try await ClipIndex.load(options, existing: cached)
                    try Task.checkCancellation()
                    guard ticket == stamp, options == ClipIndex.Options(scope, store.records) else { return }
                    show(scope, in:store) {
                        if cached == nil { pages[scope] = [page] }
                        grouped = index
                    }
                    store.revealRecordIfReady()
                    if state.pageIndex != store.records.pageIndex { return }
                }
                let all = clipGroups(scope,state)
                let last = max(0,all.count - 1) / RecordsState.clipPage
                if state.pageIndex > last {
                    store.records.pageIndex = last
                    return
                }
                if let target = scope.target, state.selection == nil, let n = all.firstIndex(where: { $0.id == target }),
                   n / RecordsState.clipPage != state.pageIndex {
                    store.records.pageIndex = n / RecordsState.clipPage
                    return
                }
            } else if scope.target == nil {
                try await loadPeriods(scope,store:store,ticket:ticket)
            } else {
                var list = current.contains(scope) ? pages[scope] ?? [] : []
                if list.count <= state.pageIndex {
                    while list.count <= state.pageIndex {
                        list.append(try await fetch(scope,previous:list.last))
                        try Task.checkCancellation()
                        guard ticket == stamp else { return }
                    }
                    show(scope, in:store) { pages[scope] = list }
                }
            }
        } catch {
            if !Task.isCancelled && ticket == stamp { message = error.localizedDescription; store.records.pendingQuarter = nil }
        }
    }
    private func loadPeriods(_ scope:RecordScope,store:DesktopStore,ticket:UUID) async throws {
        if !current.contains(scope) {
            let reuse = snapshot?.interval == scope.interval && snapshot?.version == version
            let (rows, next) = try await ActivityIndex.load(scope, snapshot: reuse ? snapshot?.rows : nil)
            guard stamp == ticket, !Task.isCancelled else { return }
            // The groups that are open come with it.
            let counts = store.records.counts, before = Dictionary((activity[scope]?.activities ?? []).map { ($0.id, $0.count) }) { $1 }
            let opened = next.activities.compactMap { group -> (group: ActivityGroup, key: RecordScope, count: Int)? in
                let key = group.scope(scope)
                guard store.records.openGroups.contains(group.id),
                      pages[key] != nil || reopen.contains(key) || store.records.landingGroup == group.id else { return nil }
                // The same rows as before stay in sight below the new ones.
                let grown = before[group.id].map { group.count - $0 } ?? 0
                return (group, key, (counts[group.id] ?? RecordsState.rawStep) + ((1...160).contains(grown) ? grown : 0))
            }
            // With an evicted index there is no earlier count. Find the
            // saved row itself if newer records can push it onto another page.
            let landing = store.records.landing
            let children: [RecordBatch] = try await opened.isEmpty ? [] : DesktopQuery.read { _ in
                try opened.map { group, _, count in
                    try Task.checkCancellation()
                    var limit = count
                    if let landing, group.id == landing.group, group.count > count,
                       let index = group.rows.index(of: landing.ref) {
                        limit = max(limit, min(group.count, index + landing.length))
                    }
                    return try group.rows.page(limit: limit)
                }
            }
            guard stamp == ticket, !Task.isCancelled else { return }
            show(scope, in:store) {
                if !reuse { snapshot = (scope.interval, version, rows, next.available) }
                activity[scope] = next
                pages = pages.filter { $0.key.session == nil }
                for (open, page) in zip(opened, children) {
                    pages[open.key] = [page]
                    let limit = max(open.count, page.hits.count)
                    if limit > RecordsState.rawStep { store.records.counts[open.group.id] = limit }
                }
                reopen = []
                edition += 1
            }
        }
        store.revealRecordIfReady()
    }
    func loadChildren(_ group: ActivityGroup, scope: RecordScope, count: Int) async throws {
        let key = group.scope(scope), began = edition
        let read = generation
        try Task.checkCancellation()
        while (pages[key] ?? []).reduce(0, { $0 + $1.hits.count }) < count {
            let previous = pages[key]?.last
            if let previous, previous.omitted == 0 { break }
            let value = try await DesktopQuery.read { _ in
                if let next = previous?.next { return try next.next() }
                return try group.rows.page(limit: max(RecordsState.rawStep, count))
            }
            try Task.checkCancellation()
            guard generation == read, order.last == scope, edition == began else { throw CancellationError() }
            pages[key, default: []].append(value)
        }
    }
    func copyField(_ hit:Hit, _ field:String, store:DesktopStore) {
        copyTask?.cancel()
        copyTask = Task {
            do {
                let text = try await RecordDetail.full(hit.ref,field)
                try Task.checkCancellation()
                if RecordDetail.redacted(text) { store.tell(Words.events.hiddenContentCanTBeCopied); return }
                store.copy(text, hit.truncated ? Words.events.savedPartCopied : hit.file ? Words.events.pathCopied : Words.mainUI.copied)
            } catch { if !Task.isCancelled { store.tell(Words.events.couldnTCopyReopenThisRecord) } }
        }
    }
}

extension Hit {
    var previewKey: String? {
        if isClipboard { return reusable ? "clipboard" : nil }
        return ["edit","editor","committed","input","command","selected","selected_items","button","click_selected","screen"].first { (fields[$0] ?? 0) > 0 }
    }
}

extension DesktopStore {
    func locateRecord(quarter: Int) {
        guard (0..<96).contains(quarter), page == .clips || page == .raw else { return }
        records.pendingQuarter = quarter
        revealRecordIfReady()
    }
    // 只看点击的那一格，按列表上实际显示的时间定位。无内容时保持当前位置。
    func revealRecordIfReady() {
        guard let q = records.pendingQuarter, query.isEmpty, page == .clips || (page == .raw && target == nil) else { return }
        let key = RecordScope(self,page == .clips)
        let span = HistoryDay.statRange(day,q * 900,(q+1)*900, relativeTo:today)
        let id: String?
        if key.clips {
            guard let groups = source.clipIndex(key, records)?.groups else { return }
            let first = groups.firstIndex { span.contains($0.hit.date) }
            if let first { records.pageIndex = first / RecordsState.clipPage }
            id = first.map { groups[$0].id }
        } else {
            guard let index = source.activity[key] else { return }
            id = index.activities.first { $0.interval.overlaps(span) }?.id
        }
        records.pendingQuarter = nil
        guard let id else { return }
        selectRecord(id)
        scrollTo(id)
    }
    /// An offscreen child has no scroll destination until its lazy group
    /// is on screen. Only look through already loaded, expanded groups.
    func recordParent(of id: String) -> RecordsState.Landing? {
        guard page == .raw, target == nil, id != "top", !id.hasPrefix("activity-"),
              !records.openGroups.isEmpty else { return nil }
        let scope = RecordScope(self, false)
        let ref = id.hasPrefix("run-") ? String(id.dropFirst(4)) : id
        for group in source.activity[scope]?.activities ?? [] where records.openGroups.contains(group.id) {
            guard let pages = source.pages[group.scope(scope)] else { continue }
            let limit = records.counts[group.id] ?? RecordsState.rawStep
            let count = min(limit, pages.reduce(0) { $0 + $1.hits.count })
            let shown = pages.lazy.flatMap(\.hits).prefix(count)
            if let row = shown.enumerated().first(where: { $0.element.id == ref }) {
                return .init(group: group.id, ref: ref, length: count - row.offset)
            }
        }
        return nil
    }

    var recordSelection: String? { records.selection ?? target }
    func recordOpen(_ ref:String) -> Bool { records.opened[ref] != nil }
    func selectRecord(_ ref:String, toggle:Bool = false) {
        records.pendingQuarter = nil
        records.selection = ref
        if toggle { records.opened[ref] = recordOpen(ref) ? nil : RecordPosition() }
    }
    /// Keep the clicked copy under the pointer when the lazy list
    /// revises its estimate. Keyboard navigation has its own destination.
    func toggleCopy(_ id: String) {
        let saved = readingPosition(track: true, preferring: id)
        selectRecord(id, toggle:true)
        if saved?.row?.id == id { scrollTo(id, position:saved) }
    }
    /// From the end of a long text back to where it begins.
    func closeRecord(_ ref:String) {
        records.selection = ref
        records.opened[ref] = nil
        scrollTo(ref)
    }
    func toggleRun(_ group:RecordGroup) {
        if !records.unfolded.insert(group.id).inserted { records.unfolded.remove(group.id) }
        selectRecord(group.id)
    }
    func copyClip(_ hit:Hit) {
        if hit.reusable { source.copyField(hit, "clipboard", store:self) }
    }
    func recordKey(_ event:NSEvent) -> Bool {
        guard query.isEmpty, page == .raw || page == .clips else { return false }
        let mods = event.modifierFlags.intersection([.command,.control,.shift,.option])
        let copying = mods == .command && event.charactersIgnoringModifiers == "c"
        let step = event.keyCode == 125 ? 1 : event.keyCode == 126 ? -1 : 0
        let enter = event.keyCode == 36 || event.keyCode == 76
        guard copying || (mods.isEmpty && (step != 0 || enter)) else { return false }
        if copying, let text = event.window?.firstResponder as? NSTextView, text.selectedRange().length > 0 { return false }
        let scope = RecordScope(self,page == .clips)
        var lines = [(String,RecordGroup?)]()
        if !scope.clips && target == nil {
            for section in source.activity[scope]?.activities ?? [] {
                lines.append((section.id,nil))
                if records.openGroups.contains(section.id) {
                    lines += source.children(section,scope,records).groups.map { ($0.id,$0) }
                }
            }
        } else { lines = source.groups(scope,records).map { ($0.id,$0) } }
        guard !lines.isEmpty else { return false }
        let row = lines.firstIndex { $0.0 == recordSelection }
        let index = min(lines.count - 1,max(0,row.map { $0 + step } ?? (step < 0 ? lines.count - 1 : 0)))
        let id = lines[index].0
        guard let group = lines[index].1 else {
            guard !copying else { return false }
            if enter && !records.openGroups.insert(id).inserted { records.openGroups.remove(id) }
            selectRecord(id); scrollTo(id)
            return true
        }
        let hit = group.hit
        if group.isRun {
            if copying { return false }
            if enter { toggleRun(group) } else { selectRecord(group.id) }
            scrollTo(group.id)
        } else if copying {
            guard row != nil else { return false }
            if !scope.clips, let position = records.opened[hit.id] {
                guard !hit.hidden, !position.field.isEmpty else { return false }
                source.copyField(hit, position.field, store:self)
            } else if hit.reusable { copyClip(hit) }
            else if let field = hit.previewKey { source.copyField(hit,field,store:self) }
            else { return false }
        } else { selectRecord(hit.id, toggle:enter); scrollTo(hit.id) }
        return true
    }
}

extension Hit {
    // 列表根据字段取原文片段，按键用 Mac 的符号表示。保留 show 里的原始行供详情和复制。
    func preview(_ text:String, field:String) -> String {
        if field == "command" {
            let symbols = ["command":"⌘","control":"⌃","option":"⌥","shift":"⇧","escape":"⎋","return":"↩",
                           "tab":"⇥","space":Words.events.space,"delete":"⌫","left":"←","right":"→","up":"↑","down":"↓"]
            return text.split(separator:"+").map { symbols[$0.lowercased()] ?? String($0).uppercased() }.joined()
        }
        if field == "screen" {
            let rows = text.split(whereSeparator:\.isNewline).map { $0.trimmingCharacters(in:.whitespaces) }
            var short = "", control = ""
            for row in rows where !row.isEmpty {
                if let r = row.range(of:", Value: ") {
                    let value = row[r.upperBound...].components(separatedBy:", Placeholder: ").first ?? ""
                    let label = row[..<r.lowerBound]
                    if label.hasPrefix("文本") || label.hasPrefix("AXStaticText") || label.hasPrefix("text") {
                        if value.count > 12 { return String(value.prefix(220)) }
                        if value.count > short.count { short = value }
                    }
                }
                if control.isEmpty && !row.hasPrefix("组") && !row.hasPrefix("工具栏") {
                    control = row.components(separatedBy:", Help: ").first ?? row
                }
            }
            return String((!short.isEmpty ? short : !control.isEmpty ? control : rows.first ?? "").prefix(220))
        }
        if field == "clipboard" {
            let start = String(text.prefix(320)).drop(while:\.isNewline)
            if start.contains(where: { !$0.isWhitespace }) { return String(start) }
        }
        let compact = String(text.prefix(320)).split(whereSeparator:\.isWhitespace).joined(separator:" ")
        if compact.isEmpty {
            if text == "\n" || text == "\r" { return Words.events.lineBreak }
            return text.isEmpty ? Words.events.empty : Words.events.whitespace
        }
        return compact
    }
    var rawFallback:String {
        if isClipboard { return placeholder }
        if let key = previewKey {
            return key == "screen" ? Words.events.loadingScreenText : Words.events.loading
        }
        switch action {
        case "click": return button == "left" ? Words.events.leftClick : ""
        case "editor" where fields["editor"] == 0: return Words.details.textFieldCleared
        case "snapshot": return mode == "rowEdits" ? Words.events.noNewText : Words.events.noScreenTextSaved
        case "window","activate": return URL(string:url)?.host ?? ""
        case "selection": return fields["selection_target"] == nil ? "" : Words.events.selectionChanged
        default: return ""
        }
    }
}
