import AppKit
import Combine
import RecorderCapture
import SwiftUI

/// Helper
@MainActor
private func clip(_ time: String, _ text: String) -> String {
    #"{"kind":"clipboard.text","text":"\#(text)","digest":"\#(Records.digest(Data(text.utf8)))","foreground":"example.A","observed":{"at":"\#(Day.stamp(Day.second(time)))","tick":1},"timestamp":"\#(Day.stamp(Day.second(time)))"}"#
}
/// Helper
@MainActor
private func typed(_ time: String, _ app: String, _ text: String) -> String {
    Day.row(time, "keyboard.text_input", app, window: 1, #""keyboard":{"text":"\#(text)"}"#).replacingOccurrences(of: "2026-01-05T00:00:00Z", with: Day.stamp(Day.second(time)))
}
/// Helper
private func minute(_ hour: Int, _ index: Int) -> String { String(format: "%02d:%02d:%02d", hour, index / 60, index % 60) }

enum RefreshSubset { case all, lists, reader }

/// Spec: interface.md 能有什么
/// Spec: storage.md 删除
/// Spec: runtime.md 承诺和目标
@MainActor
func checkRefresh(in parent: URL, _ subset: RefreshSubset = .all) async throws {
    var checks = [@MainActor (URL) async throws -> [String]]()
    if subset != .reader {
        checks += [clipboardStays, chosenCopyIsShown, recordsStay, recordsStayUnmoved, searchStays, statisticsFollow]
    }
    if subset != .lists {
        checks += [summariesStay, denseDay, readingStays]
    }

    var problems = [String]()
    for check in checks {
        problems += try await check(parent.appendingPathComponent("Refresh \(problems.count) \(UUID().uuidString.prefix(4))"))
    }
    if subset != .reader { problems += try await quiet(parent.appendingPathComponent("Quiet")) }
    if !problems.isEmpty { throw PrivateFile.invalid }
}

private extension Reading {
    func canSee(_ id: String) -> Bool {
        guard let view = store.scroller, let frame = store.rowFrames[id] else { return false }
        let bounds = view.contentView.bounds
        return frame.minY >= bounds.minY && frame.maxY <= bounds.maxY
    }
}

/// Spec: interface.md 能有什么
/// Spec: storage.md 删除
@MainActor
private func clipboardStays(_ place: URL) async throws -> [String] {
    let long = String(repeating: "test 👩🏽‍💻　", count: 495)
    let at = try Reading(place) { day in
        try day.session("10:00", "10:30", clips: (0..<38).map { clip(minute(10, $0 * 10), $0 == 20 ? long : "copied \($0)") })
    }
    defer { at.close() }
    let store = at.store
    store.visit(.clips)
    store.scale = .day
    store.day = HistoryDay.offset(Day.at("10:20"))
    func groups() -> [RecordGroup] { store.source.clipGroups(RecordScope(store, true), store.records) }
    try await at.ready { groups().count == 38 }
    guard groups().count == 38, let open = groups().first(where: { ($0.hit.fields["clipboard"] ?? 0) > 1200 }) else { at.expect(false, "clipboard: the synthetic list is there"); return at.problems }
    store.selectRecord(open.id)
    store.scrollTo(open.id)
    try await at.ready { at.canSee(open.id) }
    guard at.canSee(open.id), let first = at.depth(open.id) else {
        at.expect(false, "clipboard: the preview is in view before opening")
        return at.problems
    }
    store.toggleCopy(open.id)
    guard let position = store.records.opened[open.id] else { throw PrivateFile.invalid }
    try await at.ready { position.visible == 0..<1200 }
    at.expect(position.visible == 0..<1200 && abs((at.depth(open.id) ?? 9999) - first) < 1,
              "clipboard: the beginning stays in place after loading a long copy (\(first), \(at.depth(open.id) ?? -1))")
    // Scroll to another copy before opening it. The first stays open,
    // and nothing moves from under the pointer.
    let order = groups().map(\.id)
    let lower = order[min(order.count - 1, (order.firstIndex(of: open.id) ?? 0) + 2)]
    store.selectRecord(lower)
    store.scrollTo(lower)
    try await at.ready { at.canSee(lower) }
    let stood = at.depth(lower)
    store.toggleCopy(lower)
    try await at.ready { store.records.opened[lower]?.visible != nil }
    at.expect(at.canSee(lower) && stood != nil && abs((at.depth(lower) ?? 9999) - (stood ?? 0)) < 1 && store.recordOpen(open.id) && store.recordOpen(lower), "clipboard: two are open at once, and the one that was opened stays where it was (\(stood ?? -1), \(at.depth(lower) ?? -1))")
    store.toggleCopy(lower)
    try await at.pass(0.3)
    at.expect(store.recordOpen(open.id) && !store.recordOpen(lower) && at.canSee(lower) &&
              abs((at.depth(lower) ?? 9999) - (stood ?? 0)) < 1, "clipboard: only the clicked copy closes and stays in place")
    at.y = 500
    try await at.until { position.visible == 0..<1200 }
    at.expect(position.visible == 0..<1200, "clipboard: the first part is visible")
    position.clipWindow = 0..<4800
    func opened() -> Bool { store.records.opened[open.id] === position && position.visible == 0..<4800 }
    try await at.until(opened)
    at.expect(opened(), "clipboard: more than one query page of Unicode scalars is visible")
    let full = try await store.source.detail(open.id, clipboard: true).values["clipboard"]
    let tail = full.map { Query.excerpt($0, at: 3999, 801).text }
    at.expect(full == long && tail == String(long.unicodeScalars.dropFirst(3999).prefix(801)),
              "clipboard: crossing a page boundary preserves the original scalars")
    let row = at.top, depth = at.depth(row), height = at.height
    func same() -> Bool { at.top == row && abs((at.depth(row) ?? 9999) - (depth ?? 0)) < 1 }

    try await at.comeBack()
    at.expect(same() && at.y == 500 && at.lowest >= height - 1, "clipboard: coming back from another app leaves the list where it was (\(at.y), at least \(at.lowest) of \(height))")
    at.expect(opened(), "clipboard: and the text that is open")
    store.reload()
    try await at.pass()
    at.expect(same() && at.lowest >= height - 1 && opened(), "clipboard: so does the refresh by time")

    try at.day.session("10:40", "10:50", clips: (0..<6).map { clip(minute(10, 2460 + $0 * 10), "newer \($0)") })
    try await at.comeBack()
    at.expect(groups().count == 44 && groups().first?.hit.previewText == "newer 5", "clipboard: what was copied meanwhile is there")
    at.expect(same() && at.y > 500 && at.lowest >= height - 1 && opened(), "clipboard: above the rows in view, which stay (\(at.y))")

    // The one that is open is copied once more, so it stands at the top.
    try at.day.session("10:51", "10:52", clips: [clip("10:51:10", long)])
    try await at.comeBack()
    at.expect(groups().count == 44 && groups()[0].rows.count == 2 && store.recordOpen(groups()[0].id), "clipboard: an open one that is copied again stays open")
    at.y = 0
    try await at.until { groups().first.flatMap { store.records.opened[$0.id] }?.visible == 0..<4800 }
    at.expect(groups().first.flatMap { store.records.opened[$0.id] }?.visible == 0..<4800, "clipboard: a regrouped row still shows the expanded text")
    try at.day.session("10:53", "10:54", clips: [clip("10:53:10", "newest")])
    try await at.comeBack()
    at.expect(at.y == 0 && groups().first?.hit.previewText == "newest", "clipboard: at the top the newest is in sight")

    // Deleted for good. It is gone in that moment, and the rest is where it was.
    store.records.deselect()
    at.y = 500
    try await at.pass(0.3)
    let left = at.top
    let result = at.live.erase(Day.at("10:51") ..< Day.at("10:52"))
    let shown = groups().flatMap(\.rows).map(\.date)
    at.expect((result?.rows ?? 0) > 0 && !shown.contains { $0 >= Day.at("10:51") && $0 < Day.at("10:52") }, "clipboard: what is deleted is not shown any longer, not even for a moment")
    try await at.pass()
    at.expect(groups().count == 45 && !groups().contains { $0.hit.date >= Day.at("10:51") && $0.hit.date < Day.at("10:52") }, "clipboard: the others are read again")
    at.expect(at.top == left && at.y > 100, "clipboard: and stand where they were (\(at.y))")
    return at.problems
}

/// Spec: interface.md 能有什么
@MainActor
private func chosenCopyIsShown(_ place: URL) async throws -> [String] {
    func copied(_ second: Int, _ text: String, _ change: Int) -> String {
        clip(minute(10, second), text).replacingOccurrences(of: #""kind":"#, with: #""change":\#(change),"kind":"#)
    }
    // Copied, then put back by a tool, with enough after it for another page.
    let at = try Reading(place) { day in
        try day.session("10:00", "10:30", clips: [copied(1, "A", 1), copied(10, "B", 2), copied(11, "A", 3)] + (0..<RecordsState.clipPage + 5).map { copied(20 + $0, "later\($0)", $0 + 10) })
    }
    defer { at.close() }
    let store = at.store, day = HistoryDay.offset(Day.at("10:20"))
    store.visit(.clips)
    store.scale = .day
    store.day = day
    try await at.ready { store.source.clipIndex(RecordScope(store, true), store.records) != nil }
    func groups(_ scope: RecordScope) -> [RecordGroup] { store.source.clipGroups(scope, store.records) }
    let pair = (store.source.batch(RecordScope(store, true), 0)?.hits ?? []).filter { $0.previewText == "A" }
    guard pair.map(\.possibleRestore) == [true, false] else { at.expect(false, "clipboard: the synthetic copies are there"); return at.problems }
    let original = RecordScope(store, true)
    let initial = RecordsState.clipPage + 7
    func counts(_ n: Int) -> Bool {
        groups(original).count == n && store.recordBins().values.reduce(0, +) == n
    }
    at.expect(counts(initial), "clipboard: the strip counts visible copies across pages")
    let page = store.source.groups(original, store.records)
    guard page.count == RecordsState.clipPage else {
        at.expect(false, "clipboard: the first page is full")
        return at.problems
    }
    for item in [page[page.count - 1], page[0], page[page.count / 2]] {
        store.selectRecord(item.id)
        store.scrollTo(item.id)
        try await at.until { at.canSee(item.id) }
        try await at.pass(0.1)
        at.expect(at.canSee(item.id), "clipboard: a selected row stays in view after a long jump")
    }
    store.records.includeTemporary = true
    store.records.combine = false
    try await at.until { counts(initial + 1) }
    at.expect(counts(initial + 1) && groups(original).contains { $0.hit.possibleRestore }, "clipboard: separate copies include the restored row on the strip and in the list")
    store.records.combine = true
    try await at.until { counts(initial) }
    at.expect(counts(initial) && groups(original).contains { $0.id == pair[1].id && $0.rows.count == 2 }, "clipboard: combining again chooses the actual copy")
    store.records.includeTemporary = false
    try await at.until { counts(initial) }
    at.expect(counts(initial) && groups(original).allSatisfy { $0.rows.count == 1 }, "clipboard: turning off automatic items removes them from the groups")
    for hit in pair {
        store.inspect(.clips, at:hit)
        let scope = RecordScope(store, true)
        try await at.ready { store.records.pageIndex == 1 && at.canSee(hit.id) }
        at.expect(groups(scope).contains { $0.id == hit.id && $0.rows.count == (hit.possibleRestore ? 2 : 1) } && store.recordOpen(hit.id), "clipboard: the copy that was chosen is the one that is open")
        at.expect(store.records.pageIndex == 1 && at.canSee(hit.id) &&
                  store.source.groups(scope, store.records).contains { $0.id == hit.id }, "clipboard: visible on the page where it is")
    }
    // During a clock change, opening the corresponding activity uses the
    // same date origin as the clipboard, even before the next disk read.
    store.updateTime(HistoryDay.date(1, relativeTo:store.today))
    store.inspect(.raw, at:pair[1])
    at.expect(store.interval.contains(pair[1].date) && store.target == pair[1].id,
              "clipboard: viewing activity around midnight keeps the time of the chosen copy")
    store.updateTime()
    return at.problems
}

/// Spec: interface.md 能有什么
/// Spec: storage.md 删除
@MainActor
private func recordsStay(_ place: URL) async throws -> [String] { try await recordsStay(place, moved: true) }
/// The same where nothing but the user has scrolled. Rows that go and come
/// back while the list is replaced have to be found again.
/// Spec: interface.md 能有什么
@MainActor
private func recordsStayUnmoved(_ place: URL) async throws -> [String] { try await recordsStay(place, moved: false) }
/// Helper
@MainActor
private func recordsStay(_ place: URL, moved: Bool) async throws -> [String] {
    let long = String(repeating: "typed at length ", count: 200)
    let apps = ["example.A", "example.B", "example.C"]
    let at = try Reading(place) { day in
        try day.session("10:00", "11:00", rows: (0..<60).flatMap { minute in
            apps.enumerated().map { typed(String(format: "10:%02d:%02d", minute, $0 * 10), $1, minute == 50 ? long : "\($1) \(minute)") }
        })
    }
    defer { at.close() }
    let store = at.store
    store.visit(.raw)
    store.day = HistoryDay.offset(Day.at("10:20"))
    var scope: RecordScope { RecordScope(store, false) }
    var list: [ActivityGroup] { store.source.activity[scope]?.activities ?? [] }
    try await at.ready { list.count == 12 }
    guard list.count == 12 else { at.expect(false, "records: the synthetic list is there (\(list.count))"); return at.problems }
    store.records.openGroups = Set(list.map(\.id))
    try await at.ready { at.canScroll(to: 700) && at.top != nil }
    at.y = 700
    try await at.pass(0.8)
    guard let open = list.lazy.filter({ $0.interval.contains(Day.at("10:50")) }).flatMap({ store.source.children($0, scope, store.records).groups }).first(where: { ($0.hit.fields["input"] ?? 0) > 1200 }) else { at.expect(false, "records: the long text is there"); return at.problems }
    store.selectRecord(open.id, toggle: true)
    if moved { store.scrollTo(open.id) } else { at.y = 200 }
    try await at.until { store.records.opened[open.id]?.visible == 0..<1200 }
    guard let position = store.records.opened[open.id], position.field == "input" else {
        at.expect(false, "records: the inspector loaded the original field")
        return at.problems
    }
    position.start = 1200
    func onSecondPage() -> Bool {
        position.field == "input" && position.visible == 1200..<2400
    }
    try await at.until(onSecondPage)
    at.expect(onSecondPage(), "records: the inspector loaded the second page")
    if !moved { at.y = 700 }
    try await at.pass(0.5)
    let row = at.top, depth = at.depth(row), y = at.y, groups = store.records.openGroups
    func same() -> Bool { abs((at.depth(row) ?? 9999) - (depth ?? 0)) < 1 }
    func opened() -> Bool {
        store.records.opened[open.id] === position && position.field == "input" && position.start == 1200 &&
            store.records.openGroups == groups && (!moved || onSecondPage())
    }
    at.expect(row != nil && y > 100, "records: a row in the middle is in view (\(y))")

    let height = at.height
    try await at.comeBack()
    at.expect(same() && at.lowest > height / 2, "records: coming back leaves the list where it was (\(at.y), was \(y), at least \(at.lowest) of \(height))")
    at.expect(opened(), "records: with the groups and the text that are open")

    try at.day.session("11:00", "11:40", rows: (0..<30).map { typed(String(format: "11:%02d:00", $0), "example.A", "later \($0)") })
    // A second session in the quarter of an hour that is open: further groups, and none of them opened.
    try await at.comeBack()
    at.expect(list.count > 12, "records: what was recorded meanwhile is there")
    at.expect(same() && opened(), "records: and moves nothing that is in view (\(at.y), row \(at.depth(row) ?? -1) was \(depth ?? -1))")
    if !moved {
        // Exercise a real disappearance and remount of the lazy row.
        store.records.openGroups = []
        try await at.pass(0.08)
        try await at.until { position.visible == nil }
        at.expect(position.visible == nil, "records: the hidden detail was released")
        store.records.openGroups = groups
        store.scrollTo(open.id)
        func visible() -> Bool { onSecondPage() && (0..<400).contains(at.depth(open.id) ?? -1) }
        try await at.until(visible)
        at.expect(visible() && opened(), "records: returning displays the same field and page")
        if let parent = store.recordParent(of:open.id) {
            store.selectRecord(parent.group)
            let place = store.snapshot()
            at.expect((at.depth(parent.group) ?? 0) < 0 && place.records.landing?.group == parent.group &&
                      place.position?.row?.id != parent.group,
                      "records: with the group heading above the window, save a child that is actually in view")
            store.selectRecord(open.id)
        } else { at.expect(false, "records: the open child has a group") }
        // A search result in another quarter evicts both the activity
        // index and this row's page. Returning cannot rely on either cache.
        let original = scope
        let last = list.first(where: { $0.interval.contains(Day.at("10:50")) && $0.app == open.hit.app })
            .flatMap { store.source.children($0, original, store.records).groups.last?.id }
        store.records.landing = nil
        store.query = "later"
        try await at.until { store.results.groups.first != nil }
        if let other = store.results.groups.first?.hit {
            store.openHit(other)
            try await at.until { store.source.activity[original] == nil && store.records.opened[other.id]?.visible != nil }
            at.expect(store.source.activity[original] == nil && store.records.opened[other.id]?.visible != nil, "records: inspecting a search result evicts the old list")
            let pinned = store.interval, prior = store.today
            let visit = store.snapshot()
            store.updateTime(HistoryDay.date(1, relativeTo:prior))
            try await at.pass(0.08)
            at.expect(store.target == other.id && pinned == store.interval && pinned.contains(other.date) &&
                      store.records.opened[other.id]?.visible != nil && visit.recordTime == pinned,
                      "records: a search result stays at the original time after midnight")
            store.restore(visit)
            at.expect(store.interval == pinned && store.target == other.id, "records: a saved result also uses the absolute date")
            store.updateTime()
            let file = try at.day.file("events.jsonl", of: "T10-50-00")
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            for i in 40...48 {
                let line = typed("10:59:\(i)", open.hit.app, "arrived meanwhile \(i)") + "\n"
                try handle.write(contentsOf: Data(line.utf8))
            }
            try handle.close()
            try await at.comeBack()
            store.back()
            store.closeSearch()
            at.expect(store.records.landingGroup != nil, "records: the parent was saved before eviction")
            try await at.until(visible)
            try await at.pass(0.32)
            let count = store.records.landingGroup.flatMap { store.records.counts[$0] } ?? 0
            let lastAfter = list.first(where: { $0.id == store.records.landingGroup })
                .flatMap { store.source.children($0, original, store.records).groups.last?.id }
            at.expect(count > RecordsState.rawStep && last != nil && lastAfter == last,
                      "records: newer entries pushed the destination and its tail past the old page boundary")
            at.expect(visible() && opened(), "records: returning from a cold range reveals the same page (\(at.depth(open.id) ?? -1))")
        } else { at.expect(false, "records: the search in the next hour succeeded") }
        // Scroll away from the selection, then leave and return. Keeping
        // the selection should not pull the reader back to that record.
        at.y = 140
        try await at.pass(0.25)
        let reading = at.top, offset = at.depth(reading)
        at.expect(reading != nil && offset != nil && !visible() && store.recordSelection == open.id,
                  "records: a different row is in view while the selection stays")
        store.query = "later"
        try await at.until { store.results.current == SearchKey(store) && !store.results.busy }
        store.closeSearch()
        func sameRow() -> Bool { abs((at.depth(reading) ?? -999) - (offset ?? 0)) < 1 }
        try await at.until(sameRow)
        try await at.pass(0.16)
        at.expect(sameRow() && store.recordSelection == open.id && !visible(),
                  "records: closing search returns to the reading row and keeps the selection (\(at.depth(reading) ?? -999) of \(offset ?? -1))")
        store.closeRecord(open.id)
        at.expect(!store.recordOpen(open.id), "records: closing the detail drops its reading position")
        return at.problems
    }

    // Only one application is looked at. What the others do meanwhile does not show.
    store.records.apps = ["example.C"]
    try await at.ready { !list.isEmpty && list.allSatisfy { $0.app == "example.C" } }
    try at.day.session("11:40", "11:44", rows: [typed("11:41:00", "example.C", "last"), typed("11:42:00", "example.B", "last")])
    try await at.comeBack()
    at.expect(store.records.apps == ["example.C"] && list.count == 5 && list.allSatisfy { $0.app == "example.C" }, "records: a filter stays and holds for what is new (\(list.count))")
    store.records.apps = []
    try await at.ready { list.contains { $0.app == "example.A" } && at.canScroll(to: 600) }

    // Switching filters may have put the list at the top. Begin this
    // assertion at an actual row outside the time that will be erased.
    at.y = 600
    try await at.pass(0.24)
    let edge = at.y
    let lower = edge + (store.pageMarker?.enclosingScrollView?.contentSize.height ?? 0)
    let visible = store.rowFrames.filter { $0.value.minY < lower && $0.value.maxY > edge }
    let retained = visible.filter { $0.value.minY >= edge }.min { $0.value.minY < $1.value.minY }?.key
        ?? visible.max { $0.value.minY < $1.value.minY }?.key
    let before = at.depth(retained)
    at.expect(at.y > 100 && before != nil, "records: a row is in view before the deletion")
    let gone = Day.at("10:20") ..< Day.at("10:40")
    let result = at.live.erase(gone)
    func rows() -> [Date] { store.source.pages.values.flatMap { $0 }.flatMap(\.hits).map(\.date) }
    at.expect((result?.rows ?? 0) >= 60 && result?.left.isEmpty == true && rows().isEmpty && list.isEmpty, "records: what is deleted is not shown any longer, not even for a moment")
    try await at.ready { !rows().isEmpty && !list.isEmpty && at.depth(retained) != nil }
    at.expect(list.filter { $0.interval.overlaps(gone) }.map(\.count) == Array(repeating: 5, count: 6) && !rows().isEmpty && !rows().contains(where: gone.contains), "records: the others are read again, with the groups that were open")
    at.expect(at.y > 100 && abs((at.depth(retained) ?? -999) - (before ?? 0)) < 1,
              "records: the retained row stays put after the deletion (\(at.y), \(at.depth(retained) ?? -999) of \(before ?? -1))")
    return at.problems
}

/// Spec: interface.md 能有什么
/// Spec: storage.md 删除
@MainActor
private func searchStays(_ place: URL) async throws -> [String] {
    let at = try Reading(place) { day in
        try day.session("10:00", "11:00", rows: (0..<250).map { typed(minute(10, $0 * 14), "example.A", "needle number \($0) \(String(UUID().uuidString.prefix(8)))") })
    }
    defer { at.close() }
    let store = at.store
    let line = "👩🏽‍💻 éE\u{301} 中 é"
    let marked = searchHighlight(line, "é")
    let matches = marked.map { text in
        text.runs.compactMap { run -> String? in
            guard run[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] != nil else { return nil }
            return String(text.characters[run.range])
        }
    }
    at.expect(marked.map { String($0.characters).utf8.elementsEqual(line.utf8) } == true &&
              matches == ["éE\u{301}", "é"] && searchHighlight(line, "absent") == nil,
              "search: highlight adjacent and separate matches without changing the original text")
    store.visit(.raw)
    store.day = HistoryDay.offset(Day.at("10:20"))
    try await at.ready { store.source.activity[RecordScope(store, false)] != nil }
    store.query = "no such text"
    try await at.pass(0.04)
    store.query = "needle"
    try await at.ready { store.results.hits.count == 100 }
    at.expect(store.results.hits.count == 100 && store.results.hasMore, "search: editing again discards the superseded request")
    store.search.more += 1
    try await at.ready { store.results.hits.count == 200 }
    let found = store.results
    guard found.hits.count == 200 else { at.expect(false, "search: two pages are there (\(found.hits.count))"); return at.problems }
    store.search.expanded = [found.groups[3].id]
    try await at.pass(0.3)
    at.y = 1500
    try await at.pass(0.3)
    let row = at.top, depth = at.depth(row), height = at.height, open = store.search.expanded
    try at.day.session("11:00", "11:10", rows: [typed("11:01:00", "example.B", "a newer needle")])
    try await at.comeBack()
    at.expect(found.hits.count >= 200 && found.hits.first?.app == "example.B", "search: new matches join the ones that were loaded (\(found.hits.count))")
    at.expect(abs((at.depth(row) ?? 9999) - (depth ?? 0)) < 1 && at.lowest >= height - 1 && store.search.expanded == open, "search: which stay where they were, and open (\(at.y), at least \(at.lowest) of \(height))")
    at.live.erase(Day.at("11:01") ..< Day.at("11:02"))
    at.expect(!found.hits.contains { $0.app == "example.B" }, "search: a match that is deleted is gone at once")
    try await at.ready { found.current == SearchKey(store) && !found.busy && !found.hits.isEmpty }
    at.expect(!found.hits.isEmpty && !found.hits.contains { $0.app == "example.B" }, "search: and the rest is found again")
    return at.problems
}

/// Spec: processing.md 承诺和目标, 统计
/// Spec: access.md 替你管理
@MainActor
private func statisticsFollow(_ place: URL) async throws -> [String] {
    let at = try Reading(place) { day in
        try day.session("10:00", "11:00", inputs: ["10:00", "10:10", "10:20", "10:30", "10:40", "10:50"], rows: [Day.row("10:00", "window.changed", "example.A")])
    }
    defer { at.close() }
    let store = at.store
    store.visit(.stats)
    store.day = HistoryDay.offset(Day.at("10:20"))
    try await at.ready { store.stats.shown(store) != nil }
    guard let first = store.stats.shown(store) else { at.expect(false, "statistics: they are there"); return at.problems }
    at.expect(first.rule == 3 && first.present > 0, "statistics: by the rule as it is (\(first.present) s)")
    store.focus = "app/example.A"
    let segment = Day.at("10:00")..<Day.at("10:15")
    func selected() -> Int? {
        guard let shown = store.stats.shown(store), let app = shown.use(store.focus) else { return nil }
        return shown.duration(segment, focus: app)
    }
    try await at.ready { selected() != nil }
    let height = at.height
    let column = selected()
    try await at.comeBack()
    at.expect(at.lowest >= height - 1, "statistics: coming back does not take them away meanwhile (at least \(at.lowest) of \(height))")
    at.expect(column == 360 && selected() == column && store.focus == "app/example.A", "statistics: the focused app still accounts for two three-minute stretches (\(selected() ?? -1) s)")

    fixtureAccessibility(true)
    defer { fixtureAccessibility(false) }
    let control = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 380, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
    control.isReleasedWhenClosed = false
    control.contentView = NSHostingView(rootView: AwayControl(store: store))
    defer { control.close() }
    // Nobody comes back to the window and nobody asks it to look again.
    let changed = try await at.ask("update_settings", ["awayAfterMinutes": 10])
    try await at.ready { store.stats.shown(store)?.rule == 10 }
    let second = store.stats.shown(store)
    at.expect(changed.contains("awayAfterMinutes") && second?.rule == 10 && (second?.present ?? 0) > first.present, "statistics: another rule, set by an AI, shows in the open window (\(second?.present ?? -1) s)")
    guard let second else { return at.problems }
    let request = StatsRequest(store)
    let source = StatsSource()
    var suspended: CheckedContinuation<StatPeriod, Never>?
    let late = Task {
        await source.load(request, version: 1, now: store.now) { _ in
            await withCheckedContinuation { suspended = $0 }
        }
    }
    try await at.until { suspended != nil }
    guard let suspended else {
        late.cancel()
        at.expect(false, "statistics: the controlled read started")
        return at.problems
    }
    // Erase and then open the very same range. Even the same request
    // and version must not let the old read restore a deleted result.
    let dropped = source.forget { $0.overlaps(segment) }
    await source.load(request, version: 1, now: store.now) { _ in second }
    suspended.resume(returning: first)
    await late.value
    var reads = 0
    await source.load(request, version: 1, now: store.now) { _ in reads += 1; return first }
    at.expect(dropped && reads == 0 && source.period?.rule == second.rule,
              "statistics: a late result cannot overwrite the replacement or its cache")
    await source.load(request, version: 2, now: store.now) { _ in throw DesktopQuery.Failure.invalid }
    at.expect(source.period == nil && source.issue != nil, "statistics: a failed refresh cannot expose stale data")
    await source.load(request, version: 2, now: store.now) { _ in first }
    at.expect(source.period?.rule == first.rule && source.issue == nil, "statistics: retry reads a fresh snapshot")
    let changedHere = try await at.ask("update_settings", ["awayAfterMinutes": 15])
    try await at.pass(0.4)
    let setting = words(control.contentView!)
    at.expect(changedHere.contains("15") && setting.contains("15 分钟"), "statistics: and the setting, where that is open")
    _ = try await at.ask("update_settings", ["awayAfterMinutes": 10])
    try await at.ready { store.stats.shown(store)?.rule == 10 }
    let span = ["from": "2026-01-05T10:00:00Z", "to": "2026-01-05T10:30:00Z"]
    // Observe the boundary before the window requests its next read.
    // Subscribers to the same notification have no guaranteed order.
    @MainActor final class Boundary { var removed = false }
    let boundary = Boundary()
    let shownBeforeDelete = store.stats.period != nil
    withObservationTracking {
        _ = store.versions.statistics
    } onChange: {
        MainActor.assumeIsolated { boundary.removed = store.stats.period == nil }
    }
    let deleted = try await at.ask("delete_statistics", span)
    at.expect(shownBeforeDelete && boundary.removed, "statistics: deletion removes the affected period before the next read")
    try await at.ready { store.stats.shown(store).map { $0.present < second.present } == true }
    let third = store.stats.shown(store)
    at.expect(deleted.contains("deletedQuarters") && (third?.present ?? .max) < second.present, "statistics: what an AI deletes is gone from the open window (\(third?.present ?? -1) s, \(deleted.prefix(80)))")
    let remade = try await at.ask("recompute_statistics", span.merging(["by": "records"]) { own, _ in own })
    try await at.ready { store.stats.shown(store)?.present == second.present }
    at.expect(remade.contains("remadeQuarters") && store.stats.shown(store)?.present == second.present, "statistics: and what it has made again is back (\(store.stats.shown(store)?.present ?? -1) s, \(remade.prefix(80)))")
    return at.problems
}

/// Spec: storage.md 保留多久, 删除
/// Spec: interface.md 能有什么
@MainActor
private func readingStays(_ place: URL) async throws -> [String] {
    let at = try Reading(place) { day in
        try day.session("10:00", "10:30", clips: (0..<10).map { clip(minute(10, $0 * 10), "early \($0)") })
        try day.session("12:00", "12:30", clips: (0..<38).map { clip(minute(12, $0 * 10), "late \($0)") })
        let folder = day.place.appendingPathComponent("Mac History/Data.noindex/Memory/resources")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let text = "---\ntitle: 核对周报\ndescription: 你核对了周报。\napplications: [com.apple.finder]\n---\n## Recording summary\n" + (0..<80).map { "第 \($0) 段，核对了原始材料。\n" }.joined()
        try PrivateFile.create(Data(text.utf8), at: folder.appendingPathComponent(SummaryFile.name(.short, Day.at("10:00"))))
    }
    defer { at.close() }
    let store = at.store
    store.day = HistoryDay.offset(Day.at("10:20"))
    try await at.ready { !store.notes.isEmpty && !store.loading }
    guard let note = store.notes.first else { at.expect(false, "reading: the summary is there"); return at.problems }
    // A suggestion whose text is being rewritten, and then the summary it comes from.
    let card = Suggestion(["type": "skill", "name": "周报", "description": "核对周报"])!
    store.visit(.ai)
    try await at.pass(0.4)
    store.composer.proposal = Idea(origin: note, suggestion: card, sources: [note])
    store.composer.proposalDrafts[note.id] = (card, "改到一半的话")
    let draft = { store.composer.proposal?.id == note.id && store.composer.proposalDrafts[note.id]?.text == "改到一半的话" }
    let live = at.live
    try live.keep(days: 90)
    /// Everything before this moment is too old. Each time counts as another day.
    var days = 0
    func expire(before time: Date) async throws {
        days += 2
        try live.keep(days: 90 + days)
        live.expire(now: time.addingTimeInterval(Double(90 + days) * 86400))
        try await at.pass(0.6)
    }
    try await expire(before: Day.at("09:00"))
    at.expect(draft(), "reading: a cleanup without a record that is too old leaves the draft of a suggestion")
    try await expire(before: Day.at("10:00:05"))
    let kept = draft()
    at.expect(kept && live.preview(Day.at("10:00") ..< Day.at("10:00:05")).rows == 0, "reading: so does one that deletes")
    store.composer.proposal = nil
    store.visit(.summary)
    store.openNote(note)
    try await at.pass(0.6)
    at.y = 400
    try await at.pass(0.3)
    store.updateTime(HistoryDay.date(1, relativeTo:store.today))
    try await at.pass(0.1)
    at.expect(store.reader?.id == note.id && at.y == 400, "reading: midnight leaves the open document at the same offset")
    store.updateTime()
    try await expire(before: Day.at("09:30"))
    at.expect(store.reader?.id == note.id && at.y == 400 && !store.history.isEmpty, "reading: a cleanup without a record that is too old leaves the summary that is open (\(at.y))")
    try await expire(before: Day.at("10:00:15"))
    at.expect(store.reader?.id == note.id && at.y == 400 && !store.history.isEmpty && store.composer.proposalDrafts[note.id] != nil, "reading: so does one that deletes")
    at.live.erase(Day.at("10:00:20") ..< Day.at("10:00:40"))
    try await at.pass(0.6)
    at.expect(store.reader?.id == note.id && at.y == 400, "reading: and so does what the user clears")

    // A list of another time has nothing to do with it.
    store.back()
    store.visit(.clips)
    store.scale = .day
    store.day = HistoryDay.offset(Day.at("12:10"))
    let noon = HistoryDay.seconds(Day.at("12:00"))
    store.setTime(store.day, seconds: noon ..< noon + 1800)
    try await at.ready { store.source.clipGroups(RecordScope(store, true), store.records).count == 38 }
    at.y = 400
    try await at.pass(0.3)
    let height = at.height
    try await expire(before: Day.at("10:05"))
    at.expect(height > 1000 && at.y == 400 && at.lowest >= height - 1, "reading: the cleanup of old records does not touch a newer list (\(at.y), at least \(at.lowest) of \(height))")

    // A record that was found, and is deleted while it is looked at.
    let scope = RecordScope(store, true)
    guard let hit = store.source.clipGroups(scope, store.records).first(where: { $0.hit.previewText == "late 12" })?.hit else { at.expect(false, "reading: the record is there"); return at.problems }
    store.openHit(hit)
    try await at.ready { store.target == hit.id && at.depth(hit.id) != nil }
    let shown = store.target == hit.id
    at.live.erase(hit.date ..< hit.date.addingTimeInterval(1))
    at.expect(shown && store.target == nil && store.records.match == nil, "reading: one that was found is not kept once it is deleted")
    try await at.ready { store.source.clipGroups(RecordScope(store, true), store.records).count == 37 }
    at.expect(store.source.message.isEmpty && store.source.clipGroups(RecordScope(store, true), store.records).count == 37, "reading: and the page shows what is left of that time")
    return at.problems
}

/// Spec: runtime.md 承诺和目标, 状态, 常驻
/// Spec: interface.md 能有什么
@MainActor
private func quiet(_ place: URL) async throws -> [String] {
    let at = try Reading(place, recording: true) { day in
        try day.session("10:00", "10:30", rows: [typed("10:20:00", "example.A", "three")], clips: [clip("10:05:00", "one"), clip("10:15:00", "two")])
    }
    defer { at.close() }
    let live = at.live
    var bar = try await at.bar()
    at.expect(!live.warns && live.updateMessage.isEmpty && bar == (false, true), "status: all is well, and the bar is green")
    // A change to the detail should not notify the entire settings view.
    do {
        fixtureAccessibility(true)
        defer { fixtureAccessibility(false) }
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 285, height: 230), styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        let view = NSHostingView(rootView: RecordingDetails(store: at.store, live: live, details: .constant(true)))
        panel.contentView = view
        defer { panel.contentView = nil; panel.close() }
        func desired() -> String {
            let events = live.counts.events, clips = live.counts.clips
            return L("本次记录 \(events) 条 · 剪贴板 \(clips) 条", "This session · \(events) events · \(clips) clipboard entries")
        }
        var expected = desired()
        func matches() -> Bool {
            view.layoutSubtreeIfNeeded()
            return words(view).contains(expected)
        }
        try await at.until(matches)
        at.expect(matches(), "status: the detail shows both counters")
        var broad = 0
        let notice = live.objectWillChange.sink { broad += 1 }
        live.counts.events += 1
        expected = desired()
        let eventsOnly = broad == 0
        try await at.until(matches)
        at.expect(eventsOnly && matches(), "status: the detail alone observes the event counter")
        broad = 0
        live.counts.clips += 1
        expected = desired()
        let clipsOnly = broad == 0
        try await at.until(matches)
        notice.cancel()
        at.expect(clipsOnly && matches(), "status: the detail alone observes the clipboard counter")
    }
    live.erase(Day.at("10:05") ..< Day.at("10:06"))
    bar = try await at.bar()
    at.expect(live.updateMessage.hasPrefix("已删除") && !live.warns && bar == (false, true), "status: what was cleared is said, and is no warning")
    live.messageSeen()
    at.expect(live.updateMessage.isEmpty, "status: it goes once it was seen")
    // One that cannot be cleared.
    let file = try at.day.file("clipboard.jsonl")
    chflags(file.path, UInt32(UF_IMMUTABLE))
    live.erase(Day.at("10:15") ..< Day.at("10:16"))
    chflags(file.path, 0)
    live.messageSeen()
    bar = try await at.bar()
    at.expect(live.warns && live.updateMessage.hasPrefix("没有删干净") && bar == (true, false), "status: what was not cleared is a warning, and stays")
    live.erase(Day.at("10:15") ..< Day.at("10:16"))
    at.expect(!live.warns, "status: until it has gone")
    chmod(live.root.path, 0o500)
    live.edit { $0.excludedApps.insert("example.Z") }
    chmod(live.root.path, 0o700)
    at.expect(live.warns, "status: a choice that was not saved is a warning")
    live.edit { $0.excludedApps.insert("example.Z") }
    at.expect(!live.warns, "status: and none after it was")
    // Everything else that somebody has to know. Each by itself, and gone with its reason.
    let allowed = live.access.read
    live.access.read = { _ in CapturePermissions(accessibilityTrusted: false, secureInput: false, inputMonitoring: false) }
    bar = try await at.bar()
    at.expect(live.limited && live.warns && bar == (true, false), "status: a permission that is missing is a warning")
    live.access.read = allowed
    bar = try await at.bar()
    at.expect(!live.warns && bar == (false, true), "status: until it is there")
    let events = try at.day.file("events.jsonl", of: "10-20"), keeper = StatisticsKeeper(live: live.root, folder: live.statistics)
    live.keepsStatistics = keeper
    chmod(events.path, 0)
    keeper.tick()
    await keeper.task?.value
    bar = try await at.bar()
    at.expect(keeper.isStuck && live.warns && bar == (true, false), "status: so is a cleanup that waits for statistics")
    chmod(events.path, 0o600)
    keeper.tick()
    await keeper.task?.value
    bar = try await at.bar()
    at.expect(!keeper.isStuck && !live.warns && bar == (false, true), "status: until they are kept")
    live.keepsStatistics = nil
    live.countsAtOnce = true
    try live.keep(days: 3000)
    let hold = live.root.appendingPathComponent(Live.hold)
    try PrivateFile.replace(hold, with: Data("asks first\n".utf8))
    live.expire(now: Day.at("11:00").addingTimeInterval(3000 * 86400))
    at.expect((live.heldBack ?? 0) > 0 && live.warns, "status: and records that wait for the user (\(live.heldBack ?? 0))")
    live.releaseHold()
    at.expect(!live.warns, "status: until they have decided")
    chmod(live.root.path, 0o500)
    live.pause()
    chmod(live.root.path, 0o700)
    at.expect(live.forgetful && live.warns, "status: and a pause that a restart would forget")
    live.resume()
    at.expect(!live.warns && live.phase == .recording, "status: until it goes on")
    let damaged = Live(parent: place.appendingPathComponent("Damaged"))
    try FileManager.default.createDirectory(at: damaged.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try PrivateFile.replace(damaged.root.appendingPathComponent(DailyPreferences.filename), with: Data("damaged".utf8))
    damaged.selectDaily()
    at.expect(!damaged.readable && damaged.warns, "status: and settings that cannot be read")

    // The user has closed the setup. The next login opens nothing, and opening the app goes on with it.
    let base = place.appendingPathComponent("Mac History")
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    try FirstLaunch.begin(in: base)
    at.expect(live.phase == .recording && !AppDelegate.showsWindow("--background", live), "status: a setup that was left does not open a window at login")
    at.expect(AppDelegate.showsWindow("", live) && FirstLaunch.pending(in: base), "status: it goes on when the user opens the app")
    // The very way that the start at login takes.
    let login = AppDelegate(parent: place.appendingPathComponent("Login")), other = login.live.base
    for folder in [login.live.root, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
    try DailyPreferences(apps: [], computer: false, clipboard: false, sites: DailySites(), everyApp: false, excludedApps: []).save(login.live.root)
    try FirstLaunch.begin(in: other)
    login.live.access.read = { _ in CapturePermissions(accessibilityTrusted: false, secureInput: false, inputMonitoring: false) }
    login.openInBackground()
    try await at.pass(0.3)
    at.expect(login.live.phase == .recording && FirstLaunch.pending(in: other) && !NSApp.windows.contains(where: \.isVisible) && !NSApp.isActive, "status: it records from the login on, without a window and without the focus")
    login.live.finish()
    live.stop()
    at.expect(AppDelegate.showsWindow("--background", live), "status: without a recording the window says why")

    // One name in each language.
    let files = try FileManager.default.contentsOfDirectory(at: checkSources.appendingPathComponent("Desktop"), includingPropertiesForKeys: nil)
    let texts = try files.filter { $0.pathExtension == "swift" }.map { try String(contentsOf: $0, encoding: .utf8) }
    let mixed = texts.contains { $0.range(of: #"L\("[^"]*Mac History|Text\("Mac History"#, options: .regularExpression) != nil }
    let guide = try String(contentsOf: checkSources.appendingPathComponent("../../docs/installed-zh.md"), encoding: .utf8)
    at.expect(!mixed && !guide.contains("Mac History"), "names: the Chinese interface and instructions say 电脑历史")
    return at.problems
}
