import AppKit
import Combine
import RecorderCapture
import SwiftUI

/// Spec: interface.md 能有什么, 在哪里
@MainActor
func denseDay(_ place: URL) async throws -> [String] {
    let folder = place.appendingPathComponent("Mac History/Data.noindex/Memory/resources")
    let compact = (1...6).map { "example.Compact\($0)" }
    let many = (1...28).map { "example.Application\($0)" }
    let at = try Reading(place) { _ in
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for index in 0..<48 {
            let start = HistoryDay.start(-2, 7 * 3600 + index * 900)
            let summary = String(repeating: "You compared both reports, checked the figures and marked the differences. ", count: index == 46 ? 7 : 1)
            let detail = index == 5 || index == 47 ? String(repeating: "\nCompare the two reports.", count: 72) : ""
            let names = index == 47 ? many : (index == 46 ? compact : ["com.apple.finder", "com.apple.Safari"])
            let apps = names.joined(separator: ", ")
            let text = "---\ntitle: Check \(index)\ndescription: \(summary)\napplications: [\(apps)]\n---\nSection \(index)\(detail)"
            try PrivateFile.create(Data(text.utf8), at: folder.appendingPathComponent(SummaryFile.name(.short, start)))
        }
    }
    defer { at.close() }
    let store = at.store
    store.day = -2
    fixtureAccessibility(true)
    defer { fixtureAccessibility(false) }
    guard let view = at.window.contentView else { throw PrivateFile.invalid }
    try await at.until { store.shown.count == 48 && words(view).contains(Words.summaries.showMore) }
    guard store.shown.count == 48 else { throw PrivateFile.invalid }
    let appNames = words(view)
    at.expect([compact, many].allSatisfy { list in
        appNames.contains(Words.summaries.viewCountApps(count: list.count)) &&
            appNames.contains(list.map(App.name).joined(separator: Words.catchup.separator))
    },
              "summaries: compact and scrolling icon lists name their apps even beyond the right edge")
    // Simulate a local day boundary with exactly the same files. The
    // heading list and the statistics strip must agree about the new day.
    let midnight = store.today
    let first = store.shown[0].id
    let before = store.versions.notes
    store.updateTime(HistoryDay.date(1, relativeTo:midnight))
    try await at.until { store.shown.isEmpty && at.depth(first) == nil }
    let moved = HistoryDay.grid(store.day, relativeTo:store.today)
    let newDate = HistoryDay.date(-1, relativeTo:midnight)
    let label = HistoryDay.short(-1, relativeTo:midnight)
    at.expect(store.shown.isEmpty && at.depth(first) == nil && StatsRequest(store).span == store.interval &&
              moved.slots.first?.span.lowerBound == newDate && moved.slots.last?.span.upperBound == midnight &&
              store.rangeTitle.contains(label) && words(view).contains(label),
              "summaries: at midnight an unchanged index follows the day shown on the strip")
    store.updateTime(midnight)
    try await at.until { store.shown.count == 48 && words(view).contains(Words.summaries.showMore) }
    guard store.shown.count == 48 else { throw PrivateFile.invalid }
    at.expect(store.versions.notes == before && store.shown.first?.id == first && at.depth(first) != nil,
              "summaries: moving across midnight requires no new files")
    store.updateTime()
    let intro = "intro/" + store.shown[1].id
    let small = at.height
    let controls = words(view).components(separatedBy: "\n").filter { $0 == Words.summaries.showMore }
    let opened = controls.count == 1 && press(view, Words.summaries.showMore)
    try await at.until { store.openParts.contains(intro) && at.height > small + 10 }
    at.expect(opened && store.openParts.contains(intro) && at.height > small + 10,
              "summaries: the long introduction expands, with no extra button on the short one")
    let closed = press(view, Words.summaries.showLess)
    try await at.until { !store.openParts.contains(intro) && abs(at.height - small) < 1 }
    at.expect(closed && !store.openParts.contains(intro) && abs(at.height - small) < 1,
              "summaries: collapsing the introduction restores the day height")
    for i in 0..<40 {
        at.y = CGFloat(i * 104)
        try await at.pass(0.02)
    }
    for i in 0..<40 {
        at.y = CGFloat(4200 - i * 104)
        try await at.pass(0.02)
    }
    try await at.pass(0.12)
    at.expect(abs(at.y - 144) < 1, "summaries: scrolling past variable heights lands at the requested offset (\(at.y))")
    let last = store.shown[42]
    store.locateTime(33)
    func reached() -> Bool {
        guard let y = at.depth(last.id), let scroll = store.pageMarker?.enclosingScrollView else { return false }
        return y >= -1 && y < scroll.contentSize.height - 8
    }
    try await at.until(reached)
    try await at.pass(0.24)
    let y = at.y, depth = at.depth(last.id)
    at.expect(store.anchor == last.id && reached(), "summaries: a time near the end lands on the exact note")
    func attachedRows() -> [NSView] { store.rowSpots.allObjects.filter { $0.window != nil } }
    // A rebuilt view can reuse a retired address. Follow live views without
    // extending their lifetime or relying on an address surviving a layout.
    let dayRows = NSHashTable<NSView>.weakObjects()
    for row in attachedRows() { dayRows.add(row) }
    store.openNote(last)
    try await at.until { store.reading.document != nil }
    at.expect(store.reading.document != nil, "summaries: a note near the end opens")
    try await at.until { at.depth(last.id) == nil && words(view).contains(last.title) }
    let spoken = words(view)
    let retained = NSHashTable<NSView>.weakObjects()
    for row in dayRows.allObjects where row.window != nil { retained.add(row) }
    at.expect(at.depth(last.id) == nil && spoken.contains(last.title) && !spoken.contains("Check 47") &&
              !spoken.contains(Words.summaries.byTime) && !press(view, Words.summaries.showMore),
              "summaries: the covered timeline exposes no row, picker or introduction action")
    store.back()
    try await at.until { reached() && abs(at.y - y) < 1 }
    try await at.pass(0.24)
    let returned = attachedRows()
    let reused = retained.allObjects.contains { row in returned.contains { $0 === row } }
    at.expect(reused, "summaries: returning reuses rows of the same day")
    at.expect(reached() && abs(at.y - y) < 1 && abs((at.depth(last.id) ?? -999) - (depth ?? 0)) < 1,
              "summaries: returning restores the exact row and reading position (\(at.y) of \(y))")

    store.openNote(last)
    try await searchWhileReading(at, note: last, overDay: true)
    let new = "---\ntitle: New\ndescription: It arrived while you were reading.\napplications: [com.apple.finder]\n---\nText"
    let addition = SummaryFile.name(.short, HistoryDay.start(-2, 20 * 3600))
    try PrivateFile.create(Data(new.utf8), at:folder.appendingPathComponent(addition))
    let plain = "---\ntitle: Plain\ndescription: No application icons.\napplications: []\n---\nText"
    let shorter = SummaryFile.name(.short, HistoryDay.start(-2, 19 * 3600 + 2700))
    try PrivateFile.create(Data(plain.utf8), at:folder.appendingPathComponent(shorter))
    store.reload(.notes)
    try await at.until { store.notes.count == 50 && !store.loading }
    store.back()
    try await at.until { reached() && abs((at.depth(last.id) ?? -999) - (depth ?? 0)) < 1 }
    try await at.pass(0.24)
    at.expect(store.notes.count == 50 && store.shown.prefix(2).map(\.title) == ["New", "Plain"] && reached() && at.y > y && abs((at.depth(last.id) ?? -999) - (depth ?? 0)) < 1,
              "summaries: new notes of different heights while reading preserve the row instead of the old distance from the top")
    store.locateTime(32)
    store.locateTime(72)
    let latest = store.shown.first { $0.start == HistoryDay.start(-2, 18 * 3600) }
    func latestVisible() -> Bool { (0..<400).contains(at.depth(latest?.id) ?? -1) }
    try await at.until(latestVisible)
    try await at.pass(0.16)
    at.expect(latestVisible() && store.anchor == latest?.id, "summaries: the latest of two rapid requests wins")
    store.query = "Check 47"
    func matching() -> Bool { !store.results.busy && store.results.notes.first?.note.title == "Check 47" }
    try await at.ready(matching)
    guard let hit = store.results.notes.first else { throw PrivateFile.invalid }
    store.openFound(hit)
    try await at.until { store.reading.document != nil && store.scroller != nil && words(view).contains(hit.note.title) }
    at.expect(store.reader?.id == hit.id && words(view).contains(hit.note.title) && store.pageMarker?.window == nil,
              "summaries: opening a search result does not build the day behind the reader")
    try await searchWhileReading(at, note: hit.note, overDay: false)
    store.back()
    try await at.ready { store.query == "Check 47" && matching() }
    store.closeSearch()
    try await at.until { store.reader == nil && store.query.isEmpty && latestVisible() }
    at.expect(latestVisible(), "summaries: closing the search returns to the day")
    try await narrowDay(at)
    try await longWeek(at, folder: folder)
    return at.problems
}

/// Spec: interface.md 在哪里
@MainActor
private func searchWhileReading(_ at: Reading, note: Note, overDay: Bool) async throws {
    let store = at.store
    let offset: CGFloat = 400
    try await at.ready { store.reading.document != nil && at.canScroll(to: offset) }
    at.y = offset
    try await at.ready { abs(at.y - offset) < 1 }
    let behind = store.pageMarker?.enclosingScrollView?.contentView.bounds.minY
    at.expect(overDay ? abs((behind ?? offset) - offset) > 100 : behind == nil,
              "summaries: the reader and the day have independent positions")
    store.query = "Check 12"
    try await at.ready { !store.results.busy && store.results.notes.contains { $0.note.title == "Check 12" } }
    store.back()
    try await at.ready { store.query.isEmpty && store.reader?.id == note.id && at.canScroll(to: offset) }
    at.expect(abs(at.y - offset) < 1,
              "summaries: closing search restores the reader at \(offset), got \(at.y) (day behind: \(overDay))")
}

/// Spec: interface.md 能有什么, 在哪里
@MainActor
private func narrowDay(_ at: Reading) async throws {
    let store = at.store
    // A long introduction far below the initial viewport. The reader
    // changes width before we return, so a fixed scroll offset won't work.
    guard let note = store.shown.first(where: { $0.start == HistoryDay.start(-2, 14 * 3600) })
        else { throw PrivateFile.invalid }
    let detail = String(repeating: "Revisit the report and compare both columns. ", count: 10)
    let text = "---\ntitle: A comparison\ndescription: \(detail)\napplications: [com.apple.finder]\n---\nBoth reports"
    try PrivateFile.replace(note.url, with:Data(text.utf8))
    at.window.setContentSize(NSSize(width:460, height:480))
    store.reload(.notes)
    try await at.ready { !store.loading && store.noteIndex[note.id]?.title == "A comparison" }
    guard let updated = store.noteIndex[note.id], updated.detail.count > 400 else { throw PrivateFile.invalid }
    store.locateTime(14 * 4)
    func visible() -> Bool { (0..<260).contains(at.depth(note.id) ?? -1) }
    try await at.ready(visible)
    let key = "intro/" + note.id
    let before = store.rowFrames[note.id]?.height ?? 0
    guard let view = at.window.contentView else { throw PrivateFile.invalid }
    let didOpen = press(view, Words.summaries.showMore)
    try await at.ready { store.openParts.contains(key) && (store.rowFrames[note.id]?.height ?? 0) > before + 30 }
    let expanded = store.rowFrames[note.id]?.height ?? 0
    let depth = at.depth(note.id) ?? -999
    at.expect(didOpen && visible() && before > 0 && expanded > before + 30,
              "summaries: expanding a later row keeps it in view in a narrow window")
    store.openNote(updated)
    try await at.ready { store.reading.document != nil && store.scroller != nil }
    at.window.setContentSize(NSSize(width:680, height:560))
    try await at.pass(0.12)
    store.back()
    try await at.until { abs((at.depth(note.id) ?? -999) - depth) < 1 }
    try await at.pass(0.16)
    let resized = store.rowFrames[note.id]?.height ?? 0
    at.expect(visible() && abs((at.depth(note.id) ?? -999) - depth) < 1 &&
              store.openParts.contains(key) && resized < expanded,
              "summaries: returning after resize keeps the expanded row in place")
    let didClose = press(view, Words.summaries.showLess)
    try await at.ready { !store.openParts.contains(key) }
    at.window.setContentSize(NSSize(width:460, height:480))
    func restored() -> Bool {
        abs((store.rowFrames[note.id]?.height ?? 0) - before) < 1 &&
            abs((at.depth(note.id) ?? -999) - depth) < 1
    }
    try await at.until(restored)
    try await at.pass(0.16)
    at.expect(didClose && restored(), "summaries: the next resize keeps the row in place at its narrow height")
    at.window.setContentSize(NSSize(width:480, height:600))
}

/// Spec: interface.md 能有什么, 在哪里
@MainActor
private func longWeek(_ at: Reading, folder: URL) async throws {
    let store = at.store
    // The same clock must drive grouping, the strip and its destination,
    // even when the index didn't need to change at midnight.
    let midnight = store.today
    store.chooseScale(.week)
    store.updateTime(HistoryDay.date(1, relativeTo:midnight))
    try await at.until { at.depth("day-3") != nil }
    store.locateDay(-3)
    try await at.until { (0..<40).contains(at.depth("day-3") ?? -1) }
    at.expect(store.anchor == "day-3" && (0..<40).contains(at.depth("day-3") ?? -1),
              "summaries: after midnight a week locates the date on its heading")
    store.chooseScale(.day)
    at.expect(store.day == -3, "summaries: narrowing the week uses the same calendar")
    store.updateTime()
    store.day = -2
    let days = [-3, -4, -5, -6, -7, -8], perDay = 22
    let expected = store.notes.count + days.count * perDay
    for day in days {
        for index in 0..<perDay {
            let start = HistoryDay.start(day, 8 * 3600 + index * 900)
            let text = "---\ntitle: Older \(day) \(index)\ndescription: An earlier note.\napplications: [com.apple.finder]\n---\nDetails"
            try PrivateFile.create(Data(text.utf8), at: folder.appendingPathComponent(SummaryFile.name(.short, start)))
        }
    }
    store.reload(.notes)
    try await at.ready { store.notes.count == expected && !store.loading }
    store.chooseScale(.week)
    try await at.until { at.depth("day-2") != nil }
    func located(_ d: Int) -> Bool { (-1..<40).contains(at.depth("day\(d)") ?? -999) }
    for d in [-8, -4, -7, -2, -6] {
        store.locateDay(d)
        try await at.until { located(d) }
        try await at.pass(0.20)
        at.expect(located(d), "summaries: week jump to \(d) reaches its header (\(at.depth("day\(d)") ?? -999))")
    }
    // Scroll into a section, so the saved place must be a note and
    // not the heading selected in the time strip.
    at.y += 630
    try await at.pass(0.24)
    guard let i = at.top, let entry = store.noteIndex[i], let prior = at.depth(i) else {
        at.expect(false, "summaries: a row is visible in the earlier week")
        return
    }
    store.openNote(entry)
    try await at.until { store.reading.document != nil }
    store.back()
    func atNote() -> Bool { abs((at.depth(i) ?? -999) - prior) < 1 }
    try await at.until(atNote)
    try await at.pass(0.24)
    at.expect(store.offset(entry.start) == -6 && atNote(), "summaries: returning in a long week keeps the same note (\(at.depth(i) ?? -999) of \(prior))")
    guard let scroll = store.pageMarker?.enclosingScrollView else { throw PrivateFile.invalid }
    store.locateDay(-8)
    NotificationQueue.default.enqueue(Notification(name: NSScrollView.willStartLiveScrollNotification, object: scroll), postingStyle: .now)
    at.y += 60
    try await at.pass(0.2)
    at.expect(abs((at.depth(i) ?? -999) - prior + 60) < 1, "summaries: scrolling by hand cancels a pending jump")

    // Reproduce two estimate corrections between layout passes, without
    // needing a particular frame rate. A real gesture takes priority.
    func disturbed(byHand: Bool) async throws -> Bool {
        let clip = scroll.contentView
        let posted = clip.postsBoundsChangedNotifications
        clip.postsBoundsChangedNotifications = true
        var remaining = byHand ? 1 : 2
        let target = prior + (byHand ? 36 : 0)
        let observer = NotificationCenter.default.publisher(for: NSView.boundsDidChangeNotification, object: clip).sink { _ in
            guard remaining > 0, abs((at.depth(i) ?? -999) - target) < 1 else { return }
            remaining -= 1
            DispatchQueue.main.async {
                if byHand {
                    NotificationQueue.default.enqueue(Notification(name: NSScrollView.willStartLiveScrollNotification, object: scroll), postingStyle: .now)
                }
                at.y += 28
            }
        }
        defer { observer.cancel(); clip.postsBoundsChangedNotifications = posted }
        store.scrollTo(i, position: ReadingPosition(y: at.y, row: (i, target)))
        let expected = target - (byHand ? 28 : 0)
        try await at.until { remaining == 0 && abs((at.depth(i) ?? -999) - expected) < 1 }
        try await at.pass(0.16)
        return remaining == 0 && abs((at.depth(i) ?? -999) - expected) < 1
    }
    at.expect(try await disturbed(byHand:false), "summaries: restoring a row survives repeated changes in estimated height")
    at.expect(try await disturbed(byHand:true), "summaries: a gesture after the first correction stops further scrolling")

    // A folded child is not itself a top-level lazy row.
    let start = HistoryDay.start(-6,6*3600), end = HistoryDay.start(-6,9*3600)
    let shorts = store.notes.filter { $0.start >= start && $0.end <= end }
    guard let child = shorts.last, shorts.count == 4 else { throw PrivateFile.invalid }
    let text = "---\ntitle: Overview\ndescription: Earlier\napplications: []\n---\nDetails"
    let name = SummaryFile.name(.long,start)
    let whole = SummaryFile.signed(text,by:"Example",until:end,from:shorts.map(\.file))
    try PrivateFile.create(Data(whole.utf8), at:folder.appendingPathComponent(name))
    store.reload(.notes)
    try await at.until { store.noteIndex[name] != nil && !store.loading }
    store.openParts.insert(name)
    store.anchor = child.id
    store.scrollTo(child.id, position:ReadingPosition(y:at.y, row:(child.id,76)))
    func atChild() -> Bool { abs((at.depth(child.id) ?? -999) - 76) < 1 }
    try await at.until(atChild)
    try await at.pass(0.16)
    at.expect(atChild(), "summaries: reach an expanded child in an earlier day (\(at.depth(child.id) ?? -999))")
    store.openNote(child)
    try await at.until { store.reading.document != nil }
    let added = SummaryFile.name(.short, HistoryDay.start(-2, 21 * 3600))
    try PrivateFile.create(Data(text.utf8), at:folder.appendingPathComponent(added))
    store.reload(.notes)
    try await at.until { store.noteIndex[added] != nil && !store.loading }
    store.back()
    try await at.until(atChild)
    try await at.pass(0.2)
    at.expect(store.noteIndex[added] != nil && store.openParts.contains(name) && atChild(),
              "summaries: the child stays in view after another day grows (\(at.depth(child.id) ?? -999))")
    store.switchPage(.clips)
    let top = store.scrollID == "top"
    try await at.until { at.y >= 0 && at.y < 1 }
    at.expect(top && store.scale == .week && at.y >= 0 && at.y < 1, "clipboard: first visit to the week resets to the top")
}

/// Spec: interface.md 能有什么
@MainActor
func summariesStay(_ place: URL) async throws -> [String] {
    let folder = place.appendingPathComponent("Mac History/Data.noindex/Memory/resources")
    func write(_ time: String, _ title: String) throws {
        let text = "---\ntitle: \(title)\ndescription: 你核对了周报，补上了缺的数字，又把两处说法改成一致。\napplications: [com.apple.finder]\n---\n## \(time)\n\(title) 的正文。"
        try PrivateFile.create(Data(text.utf8), at: folder.appendingPathComponent(SummaryFile.name(.short, Day.at(time))))
    }
    let at = try Reading(place) { _ in
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for index in 0..<16 { try write(String(format: "%02d:%02d", 8 + index / 4, index % 4 * 15), "核对周报 \(index)") }
    }
    defer { at.close() }
    let store = at.store
    store.day = HistoryDay.offset(Day.at("10:20"))
    try await at.ready { store.notes.count == 16 && !store.loading && at.top != nil }
    // Cross two rows without yielding to unrelated refreshes.
    do {
        guard let a = store.notes.first?.id, let b = store.notes.last?.id, a != b else {
            at.expect(false, "summaries: two rows to point at")
            return at.problems
        }
        store.pointed.id = nil
        @MainActor final class Changes { var total = 0 }
        let page = Changes()
        withObservationTracking {
            _ = store.shown
            _ = store.page
            _ = store.query
            _ = store.target
        } onChange: { MainActor.assumeIsolated { page.total += 1 } }
        var strip = 0
        let hover = store.pointed.objectWillChange.sink { strip += 1 }
        defer { hover.cancel() }
        let path: [String?] = [a, a, b, nil, nil]
        for id in path { store.pointed.id = id }
        store.said = "notice"
        store.said = ""
        at.expect(page.total == 0 && strip == 3 && store.pointed.id == nil,
                  "summaries: pointing and messages leave the page alone (page \(page.total), strip \(strip))")
        store.target = a
        at.expect(page.total == 1, "summaries: the same observer sees a change of selection")
        store.target = nil
    }
    let version = store.versions.notes, feed = store.suggestionVersion
    store.reload(.notes)
    try await at.until { !store.loading }
    at.expect(!store.loading && store.versions.notes == version && store.suggestionVersion > feed,
              "summaries: the clock can refresh suggestions without restarting a search")
    store.reload()
    try await at.until { !store.loading }
    at.expect(!store.loading && store.versions.notes > version, "summaries: an explicit refresh still retries a search")
    at.y = 600
    try await at.pass(0.3)
    let row = at.top, depth = at.depth(row)
    try write("12:00", "核对周报 16")
    try await at.comeBack()
    at.expect(store.notes.count == 17 && row != nil && abs((at.depth(row) ?? 9999) - (depth ?? 0)) < 1 && at.y > 600, "summaries: a new one moves none that is in view (\(at.y))")
    // One that is written anew while it is read.
    guard let note = store.notes.first(where: { $0.title == "核对周报 3" }) else { at.expect(false, "summaries: the one to read is there"); return at.problems }
    // Let an old read return after a different document has been shown.
    guard let other = store.notes.first, other != note else { throw PrivateFile.invalid }
    let reader = SummaryReader()
    var pending: CheckedContinuation<ReaderDocument?, Never>?
    await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
        reader.show(other, in: store) { _ in
            await withCheckedContinuation { waiting in
                pending = waiting
                started.resume()
            }
        }
    }
    let late = reader.task
    reader.show(note, in: store)
    await reader.task?.value
    pending?.resume(returning: ReaderDocument(other))
    await late?.value
    let section = reader.document?.sections.first
    at.expect(section?.title == "08:45" && section?.text == ["核对周报 3 的正文。"],
              "summaries: a late return cannot replace the later text or outline")
    store.openNote(note)
    try await at.pass(0.4)
    // A failed enumeration must hide the old text. Restoring the very same
    // directory and marks must still allow it to be opened on the next read.
    fixtureAccessibility(true)
    defer { fixtureAccessibility(false) }
    guard let view = at.window.contentView else { throw PrivateFile.invalid }
    let matches = store.results
    store.query = "核对周报"
    try await at.until { !matches.busy && !matches.notes.isEmpty }
    at.expect(!matches.notes.isEmpty && store.scroller != nil && store.scroller === store.pageMarker?.enclosingScrollView,
              "summaries: a search over the reader uses the results scroll view")
    let aside = place.appendingPathComponent("Aside")
    try FileManager.default.moveItem(at: folder, to: aside)
    try PrivateFile.create(Data("unavailable".utf8), at: folder)
    store.reload(.notes)
    try await at.until { !store.loading && !matches.issue.isEmpty && !matches.busy }
    at.expect(!store.failure.isEmpty && store.reading.unavailable && store.reading.document == nil,
              "summaries: an unreadable folder invalidates the text and outline")
    at.expect(matches.notes.isEmpty && matches.issue == store.failure, "summaries: unavailable previews cannot return via a search")
    try FileManager.default.removeItem(at: folder)
    try FileManager.default.moveItem(at: aside, to: folder)
    try await at.until { words(view).contains(Words.provider.retry) }
    let pressed = press(view, Words.provider.retry)
    try await at.until { !store.loading && !matches.busy && matches.issue.isEmpty && !matches.notes.isEmpty }
    at.expect(pressed && !matches.notes.isEmpty && matches.issue.isEmpty && store.query == "核对周报",
              "summaries: retry in the search results reopens the restored folder without changing the query")
    store.closeSearch()
    await store.reading.task?.value
    at.expect(store.reading.document?.sections.first?.title == "08:45" && !store.reading.unavailable,
              "summaries: retry with an unchanged file recovers the reader")
    try PrivateFile.replace(note.url, with: Data("---\ntitle: 改过的周报\ndescription: 你又核对了一次。\napplications: [com.apple.finder]\n---\n新的正文。".utf8))
    try await at.comeBack()
    at.expect(store.reader?.title == "改过的周报" && store.reading.document?.sections.first?.text == ["新的正文。"],
              "summaries: one that is written anew shows its new text")
    store.back()
    at.expect(store.reading.document == nil, "summaries: leaving the reader releases its contents")
    try await at.pass(0.4)
    // What a long one was written from leads to what is there now, by the name of the file alone or by a place from before.
    let sources = store.notes.filter { ["核对周报 4", "核对周报 5"].contains($0.title) }.sorted { $0.title < $1.title }, gone = "2026-01-05T07-00-00-abcd-15min-memory-summary.md"
    guard sources.count == 2 else { at.expect(false, "summaries: the ones to cite are there"); return at.problems }
    let old = "/Old Place/Memory/resources/"
    let whole = folder.appendingPathComponent(SummaryFile.name(.long, SummaryLevel.long.start(Day.at("09:00"))))
    try PrivateFile.create(Data("---\ntitle: 汇总\ndescription: 上午。\napplications: [com.apple.finder]\n---\n上午核对。\n\n## Citations\n\n- `\(sources[0].id)`\n- \(old + sources[1].id)\n- \(old + gone)\n".utf8), at: whole)
    try await at.comeBack()
    guard let long = store.notes.first(where: \.long), let part = Passage.read(long.body).first(where: { $0.kind == "sources" }) else { at.expect(false, "summaries: the long one is there"); return at.problems }
    let cited = part.text.map {
        let path = String($0.drop { "- ".contains($0) }).replacingOccurrences(of: "`", with: "")
        return ReaderView.cited(URL(fileURLWithPath: path), in: store.noteIndex)?.url
    }
    at.expect(cited == [sources[0].url, sources[1].url, nil], "summaries: a source is found by its name in the folder that is used, and only there")
    // Removing a summary through the writer must wake the open window.
    let removed = store.summaries.delete(.long, long.start)
    for _ in 0..<100 where store.noteIndex[long.id] != nil { try await at.pass(0.025) }
    at.expect(removed?.left.isEmpty == true && store.noteIndex[long.id] == nil,
              "summaries: a removed file leaves the open list without reactivation")
    store.byTopic = true
    try await at.pass()
    store.openedTopics = ["topic/核对周报"]
    try await at.pass(0.4)
    let height = at.height
    at.y = 600
    try await at.pass(0.3)
    try write("12:15", "核对周报 17")
    try await at.comeBack()
    at.expect(height > 1200 && at.lowest >= height - 1 && at.y >= 600, "summaries: nor does it close the topics (\(at.y), at least \(at.lowest) of \(height))")
    return at.problems
}
