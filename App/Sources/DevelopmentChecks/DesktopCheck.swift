import AppKit
import RecorderCapture
import SwiftUI

let checkSources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

/// Real window host in a private home. No orderFront, user input, live capture,
/// installed AI, network, pasteboard, or permission dialogs.
/// Spec: interface.md 在哪里, 能有什么, 定制
/// Spec: runtime.md 安装, 常驻
@MainActor
func checkDesktop(in parent: URL) async throws {
    func require(_ ok: Bool, _ message: String) throws {
        print((ok ? "PASS " : "FAIL ") + message)
        if !ok { throw PrivateFile.invalid }
    }
    // Use the shipping bundle layout. Finder checks the unlocalized name
    // against the name of the installation folder.
    let appSource = checkSources.deletingLastPathComponent()
    let sample = parent.appendingPathComponent("Mac History.app")
    let contents = sample.appendingPathComponent("Contents")
    try FileManager.default.createDirectory(at:contents,withIntermediateDirectories:true)
    for item in ["Info.plist","Resources"] {
        try FileManager.default.copyItem(at:appSource.appendingPathComponent(item),to:contents.appendingPathComponent(item))
    }
    for locale in ["en","zh-Hans"] {
        let strings = contents.appendingPathComponent("Resources/\(locale).lproj/InfoPlist.strings")
        let info = try PropertyListSerialization.propertyList(from:Data(contentsOf:strings),format:nil) as? [String:String]
        try require(info?["CFBundleDisplayName"] == "Mac History" && info?["CFBundleName"] == "Mac History", "localized app name for \(locale)")
    }
    let display = try sample.resourceValues(forKeys:[.localizedNameKey]).localizedName
    try require(display == "Mac History" || display == "Mac History.app", "Finder shows the name of the app")
    let base = parent.appendingPathComponent("Mac History")
    let memory = base.appendingPathComponent(DataFolder.name + "/Memory")
    try FileManager.default.createDirectory(at:memory, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
    let live = Live(parent:parent)
    let defaults = DesktopOptions.defaults(for:live.root)
    defer { for key in DesktopOptions.keys.values { defaults.removeObject(forKey:key) } }
    defaults.set("chinese", forKey:"ui.language")
    live.agents = { nil }
    live.launch = ({ false }, { _ in false })
    live.keeper = { .works }
    live.access.read = { _ in CapturePermissions(accessibilityTrusted:false,secureInput:false,inputMonitoring:false) }
    live.selectDaily()
    (live.computer, live.clipboardEnabled) = (false,false)
    live.start()
    defer { live.finish() }
    let session = live.current
    let summaries = Summaries(live:live.root, memory:memory,
                              choice:(saved:{ false }, save:{ _ in }))
    live.summaries = summaries
    let window = NSWindow(contentRect:NSRect(x:0,y:0,width:480,height:600),styleMask:[.titled,.closable],backing:.buffered,defer:false)
    window.isReleasedWhenClosed = false
    window.isRestorable = false
    window.ignoresMouseEvents = true
    func layout(_ name:String) async throws {
        try await Task.sleep(nanoseconds:120_000_000)
        guard let view = window.contentView else { throw PrivateFile.invalid }
        view.layoutSubtreeIfNeeded()
        try require(view.bounds.width >= 440 && view.bounds.height >= 350 && !window.isVisible, name)
    }
    try FirstLaunch.begin(in:base)
    let setup = Shell(window, live:live, summaries:summaries)
    try await layout("a new installation starts on permissions")
    try require(window.contentView is NSHostingView<Welcome> && window.toolbar == nil &&
                NSApp.mainMenu?.items.contains(where: { $0.submenu?.items.contains { $0.keyEquivalent == "v" } == true }) == true,
                "a key can be pasted during setup")
    setup.close()
    try require(FirstLaunch.pending(in:base) && FirstLaunch.finish(in:base), "closing setup early keeps it available")
    let shell = Shell(window, live:live, summaries:summaries)
    let store = shell.store
    try await layout("the regular window opens even with no summaries")
    try require(window.toolbar != nil && store.pages == Page.standard && store.page == .summary, "default pages and toolbar")
    guard let tabs = window.toolbar?.items.compactMap({ $0.view as? PageTabs }).first else {
        print("FAIL toolbar has no page selector")
        throw PrivateFile.invalid
    }
    try require(tabs.selectedSegment == store.pages.firstIndex(of: .summary), "toolbar follows the starting page")
    store.byTopic = true
    store.locateTime(5)
    try require(store.byTopic && store.history.isEmpty && store.range == nil, "an empty time slot never navigates")
    store.day = -3
    store.visit(.clips)
    try await layout("clipboard")
    try require(store.scale == .week, "clipboard starts on the past week")
    try require(tabs.selectedSegment == store.pages.firstIndex(of: .clips), "toolbar follows a page change")
    store.query = "sample"
    try await layout("entering search")
    try require(tabs.selectedSegment == -1, "search has no selected tab")
    store.closeSearch()
    try await layout("leaving search")
    try require(tabs.selectedSegment == store.pages.firstIndex(of: .clips), "ending search restores the tab")
    store.visit(.raw)
    try await layout("a hidden page can be opened without changing the layout")
    store.records.apps = ["example.a","example.b"]
    store.day = -2
    try require(store.records.apps.count == 2 && !store.pages.contains(.raw), "changing day preserves multiple filters")
    store.visit(.summary)
    try require(store.day == -3 && store.byTopic, "returning keeps the summary date and view")
    // Compare the display cache with normal wall-clock navigation. Include
    // a clock change where the system time zone observes one.
    var calendarDays = [0, -3]
    if let change = HistoryDay.calendar.timeZone.nextDaylightSavingTimeTransition(after: Date(timeIntervalSince1970: 1_730_000_000)) {
        calendarDays.append(HistoryDay.offset(change))
        if let next = HistoryDay.calendar.timeZone.nextDaylightSavingTimeTransition(after: change.addingTimeInterval(86_400)) {
            calendarDays.append(HistoryDay.offset(next))
        }
    }
    for day in calendarDays + [0] {
        let grid = HistoryDay.grid(day)
        try require(grid.slots.count == 96 && grid.slots.indices.allSatisfy { i in
            grid.slots[i].span == HistoryDay.statRange(day, i * 900, (i + 1) * 900)
        } && grid.range(from: 3660, to: 7260) == HistoryDay.statRange(day, 3660, 7260),
                    "the shared clock grid and navigation use the same local day and partial hours")
    }
    let start = HistoryDay.start(-3, 9*3600)
    let resources = summaries.resources
    try FileManager.default.createDirectory(at:resources,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
    let file = resources.appendingPathComponent(SummaryFile.name(.short,start))
    try PrivateFile.create(Data("---\ntitle: 核对周报\ndescription: 你对照原始材料补全了本周的进度，并标注了仍需确认的内容。\napplications: [com.apple.finder, com.apple.Safari]\n---\n查阅报告原文。".utf8),at:file)
    store.reload()
    for _ in 0..<100 where store.loading { try await Task.sleep(nanoseconds:20_000_000) }
    store.locateTime(36)
    try require(store.anchor == file.lastPathComponent && !store.byTopic && store.range == nil && store.day == -3,
                "a matching time moves to the note without filtering other times")
    store.chooseScale(.week)
    store.locateDay(-3)
    try require(store.scale == .week && store.anchor == "day-3", "the weekly timeline stays in the week")
    store.visit(.stats)
    try await layout("statistics")
    store.setSpan(-6, 11*3600, -3, 0)
    try require(store.interval == HistoryDay.start(-6,11*3600)..<HistoryDay.date(-3) && store.days == [-6,-5,-4],
                "statistics end at the requested midnight, not the next evening")
    store.setSpan(-4, 3660, -4, 7260)
    try require(store.interval == HistoryDay.start(-4,3660)..<HistoryDay.start(-4,7260) && store.scale == .day,
                "the statistics range preserves both minute boundaries")
    store.visit(.ai)
    try await layout("ideas")
    store.composer.draft("")
    store.composer.message = "a personal prompt"
    store.composer.save()
    let prompts = try SavedPrompt.load(in:live.root.deletingLastPathComponent())
    try require(prompts.map(\.text) == ["a personal prompt"], "an inline edit is saved in this home")
    DesktopOptions.apply(["navigation":["ask","records"],"uiLanguage":"english","showTemporaryClipboardItems":true], to:defaults)
    try await layout("live changes to page order and language")
    try require(store.pages == [.ai,.raw] && store.language == .english && Page.summary.label == "Summary" && Words.appMenu.macHistory == "Mac History" && store.records.includeTemporary, "UI and connected assistants share display preferences")
    try require(tabs.segmentCount == 2 && tabs.selectedSegment == 0 && tabs.label(forSegment: 0) == Page.ai.label,
                "the tab order, selection and labels follow changed settings")
    store.movePage(.raw,-1)
    store.togglePage(.ai)
    store.togglePage(.raw)
    try require(store.pages == [.raw], "cannot hide the final page")
    shell.close()
    try require(live.active && live.current == session && live.summaries === summaries && window.toolbar == nil, "closing the window leaves recording and summaries running")
    let reopened = Shell(window, live:live, summaries:summaries)
    try await layout("reopened window")
    try require(reopened.store.page == .raw && reopened.store.composer.prompts == prompts, "page selection and prompts survive reopening")
    reopened.close()
    window.close()
}
