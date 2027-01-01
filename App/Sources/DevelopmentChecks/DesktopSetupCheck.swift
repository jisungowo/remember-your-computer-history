import AppKit
import RecorderCapture
import SwiftUI

private extension Live.AssistantEdits.Listings {
    // An already running synchronous listing must finish before this.
    func waitForCurrentRead() {}
}

private final class AssistantProbes: @unchecked Sendable {
    private let lock = NSLock()
    private var onMain = false, probes = 0, inquiries = 0
    private var hold: DispatchSemaphore?
    func holdNextListing(until gate: DispatchSemaphore) {
        lock.withLock { hold = gate }
    }
    func askKeeper() -> Resident.Keeper {
        lock.withLock {
            inquiries += 1
            onMain = onMain || Thread.isMainThread
        }
        return .works
    }
    var asked: Int { lock.withLock { inquiries } }
    func record(_ bundle: String? = nil) {
        let gate = lock.withLock { () -> DispatchSemaphore? in
            onMain = onMain || Thread.isMainThread
            guard bundle == "com.anthropic.claudefordesktop" else { return nil }
            probes += 1
            defer { hold = nil }
            return hold
        }
        if let gate, !Thread.isMainThread { _ = gate.wait(timeout: .now() + 10) }
    }
    var listings: Int { lock.withLock { probes } }
    var usedMain: Bool { lock.withLock { onMain } }
    var onlyBackground: Bool { lock.withLock { probes > 0 && !onMain } }
}

/// What somebody meets on the first day: the steps of the setup, the menu and
/// the settings, in windows that are never shown.
/// Spec: runtime.md 安装, 权限
/// Spec: access.md 来查记录的 AI
/// Spec: privacy.md 承诺和目标
/// Spec: interface.md 在哪里, 能有什么
@MainActor
func checkSetup(in parent: URL) async throws {
    var failed = false
    func expect(_ ok: Bool, _ about: String) {
        print((ok ? "PASS " : "FAIL ") + "setup: " + about)
        failed = failed || !ok
    }
    func wait(_ line: Int = #line, until ready: () -> Bool) async throws {
        let limit = ContinuousClock.now + .seconds(5)
        while !ready() {
            guard ContinuousClock.now < limit else {
                expect(false, "setup transition at line \(line) did not finish")
                throw PrivateFile.invalid
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
    func see(_ text: String, in view: NSView, line: Int = #line) async throws {
        try await wait(line) {
            view.layoutSubtreeIfNeeded()
            return words(view).contains(text)
        }
    }
    let was = UILanguage.current
    fixtureAccessibility(true)
    defer { fixtureAccessibility(false); UILanguage.current = was }

    func scroller(_ view: NSView) -> NSScrollView? { (view as? NSScrollView) ?? view.subviews.lazy.compactMap(scroller).first }
    /// Nothing is below the edge.
    func fits(_ window: NSWindow) -> Bool {
        guard let view = window.contentView else { return false }
        view.layoutSubtreeIfNeeded()
        guard let area = scroller(view), let document = area.documentView else { return false }
        return document.frame.height <= area.contentView.bounds.height + 1
    }
    func window(_ height: CGFloat = 600) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: height), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    for english in [false, true] {
        let place = parent.appendingPathComponent(english ? "English" : "Chinese"), home = place.appendingPathComponent("Home"), live = Live(parent: place)
        for folder in [".codex", ".copilot", ".grok", ".config/opencode", ".kimi-code", ".qwen"] { try FileManager.default.createDirectory(at: home.appendingPathComponent(folder), withIntermediateDirectories: true) }
        try FileManager.default.createDirectory(at: live.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try Data("{}".utf8).write(to: home.appendingPathComponent(".claude.json"))
        // One whose files cannot be written.
        chmod(home.appendingPathComponent(".kimi-code").path, 0o500)
        defer { chmod(home.appendingPathComponent(".kimi-code").path, 0o700) }
        let agents = Agents(home: home, executable: "/Example/MacHistory", skill: "skill", shared: home, located: { ["com.todesktop.230313mzl4w4u92", "com.google.antigravity"].contains($0) }, program: { _ in nil }, run: { _, _ in false })
        let setup = AssistantProbes()
        live.agents = { setup.record(); return agents }
        live.launch = ({ true }, { _ in true })
        live.keeper = { .works }
        var allowed = CapturePermissions(accessibilityTrusted: false, secureInput: false, inputMonitoring: false)
        live.access = .init(source: .inProcess(bundleIdentifier: "example.none", permissionProvider: { allowed }), read: { _ in allowed }, askForInterface: {}, askForKeys: { true })
        live.selectDaily()
        (live.computer, live.clipboardEnabled, live.everyApp, live.selectedApps) = (true, false, false, ["example.none"])
        live.start()
        defer { live.finish() }
        let summaries = Summaries(live: live.root, memory: place.appendingPathComponent("Mac History/Data.noindex/Memory"), choice: (saved: { false }, save: { _ in }))
        live.summaries = summaries
        let defaults = DesktopOptions.defaults(for: live.root)
        defer { for key in DesktopOptions.keys.values { defaults.removeObject(forKey: key) } }
        defaults.set(english ? "english" : "chinese", forKey: "ui.language")
        let language = english ? "English" : "Chinese"

        // Step by step, with everything that can be there.
        try FirstLaunch.begin(in: place.appendingPathComponent("Mac History"))
        let first = window(), shell = Shell(first, live: live, summaries: summaries)
        try await see(L("请开启两项系统权限", "Two permissions to turn on"), in:first.contentView!)
        expect(fits(first), "the permissions fit the window in \(language)")
        allowed = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
        try await see(L("权限都开好了", "You’re all set"), in:first.contentView!)
        expect(fits(first) && words(first.contentView!).contains(L("权限都开好了", "You’re all set")), "and say when they are given")
        guard press(first.contentView!, Words.common.continue) else { print(words(first.contentView!)); expect(false, "there is a way on"); throw PrivateFile.invalid }
        try await see("Kimi Code", in:first.contentView!)
        expect(fits(first), "the assistants fit, all of them")
        guard press(first.contentView!, Words.common.continue) else { expect(false, "there is a way on from the assistants"); throw PrivateFile.invalid }
        try await see(L("没设好", "couldn’t be set up"), in:first.contentView!)
        // One of them cannot be connected here, so the step stays and says so. In few words.
        let said = words(first.contentView!)
        expect(!["~/", ".md", ".json", ".toml", "MCP"].contains(where: said.contains), "what was written where is not told")
        expect(said.contains(L("没设好", "couldn’t be set up")) && fits(first), "what went wrong is, in one line")
        expect(agents.catalog.contains { $0.agent == .copilot && $0.state == .on } && (try? String(contentsOf: home.appendingPathComponent(".copilot/copilot-instructions.md"), encoding: .utf8))?.contains(Agents.sentences[0]) == true, "the reminder is written all the same")
        guard press(first.contentView!, Words.common.continue) else { expect(false, "there is a way on from there"); throw PrivateFile.invalid }
        try await see(L("由哪个 AI 写摘要？", "Which AI should write summaries?"), in:first.contentView!)
        try await see("Cursor", in:first.contentView!)
        let last = words(first.contentView!)
        expect(fits(first) && last.contains(L("由哪个 AI 写摘要？", "Which AI should write summaries?")) && last.contains("Cursor"), "the last step fits, and names those that have to be opened again")
        expect(!setup.usedMain, "setup discovers the installed assistant files off the main thread")
        shell.close()
        first.close()
        _ = FirstLaunch.finish(in: place.appendingPathComponent("Mac History"))

        // Who gets it, and no more than that.
        var draft = WriterDraft(summaries)
        for option in [WriterDraft.Option(.codex, from: summaries), .init(.assistant(.cursor), from: summaries), .init(service: ModelService(name: "A", url: "https://a.invalid/v1", model: "m"), key: "k")] {
            draft.set(option, spare: false)
            expect(draft.enable && draft.notices.count == 1 && draft.notices[0].contains(option.writer.company) && draft.notices[0].contains(option.model), "one sentence says who gets the records: \(option.writer.name)")
        }

        // The settings of a usual setup are seen at once.
        let second = window(), regular = Shell(second, live: live, summaries: summaries)
        var inquiries: [(PrefTab, AssistantProbes)] = []
        for tab in [PrefTab.pages, .recording, .ai] {
            regular.store.prefTab = tab
            let sheet = window(700)
            defer { sheet.contentView = nil; sheet.close() }
            let probes = AssistantProbes()
            live.keeper = { probes.askKeeper() }
            if tab == .ai {
                // Only watch this tab's own lookup, with no result left from setup.
                var checked = agents
                checked.located = { id in
                    probes.record(id)
                    return agents.located(id)
                }
                live.assistantEdits.last = nil
                live.agents = { [checked] in probes.record(); return checked }
            }
            let view = NSHostingView(rootView: PreferencesView(store: regular.store))
            sheet.contentView = view
            sheet.setContentSize(view.fittingSize)
            if tab == .ai {
                defer { live.agents = { agents } }
                // Claude Desktop is absent from this synthetic home.
                let title = english ? Agent.desktop.receiptName : Agent.desktop.name
                let button = Words.aiPrefs.otherSupportedAssistants
                func showsOthers(_ expanded: Bool) async throws -> Bool {
                    for _ in 0..<100 {
                        view.layoutSubtreeIfNeeded()
                        let text = words(view)
                        if text.contains(button) && text.contains(title) == expanded { return true }
                        try await Task.sleep(for:.milliseconds(20))
                    }
                    return false
                }
                let folded = try await showsOthers(false)
                expect(probes.onlyBackground, "settings look for assistants off the main thread in \(language)")
                guard folded, press(view, button), try await showsOthers(true) else {
                    expect(false, "the other assistants start folded and open on press in \(language)")
                    continue
                }
                let before = probes.listings
                var broad = 0
                let notice = live.objectWillChange.sink { broad += 1 }
                NotificationQueue.default.enqueue(Notification(name: NSApplication.didBecomeActiveNotification, object: NSApp), postingStyle: .now)
                notice.cancel()
                expect(broad == 0, "checking outside settings does not invalidate every recording control in \(language)")
                try await wait { probes.listings > before }
                // Watch for a second listing triggered by the same notification.
                try await Task.sleep(for:.milliseconds(160))
                let stillOpen = try await showsOthers(true)
                expect(before == 1 && probes.listings == before + 1 && stillOpen && probes.onlyBackground && probes.asked == 0,
                       "a single background listing on activation leaves the other assistants open in \(language) (\(before) to \(probes.listings))")
                let pressed = press(view, button)
                let closed = try await showsOthers(false)
                expect(pressed && closed, "the other assistants open and close on successive presses in \(language)")

                // Several activations while one filesystem lookup is still
                // outstanding must leave only the latest refresh to run.
                let prior = probes.listings
                expect(checkbox(view, Agent.pi.name) == nil, "Pi starts outside the detected list")
                do {
                    let gate = DispatchSemaphore(value: 0)
                    probes.holdNextListing(until: gate)
                    defer { gate.signal() }
                    live.changedOutside()
                    try await wait { probes.listings > prior }
                    try FileManager.default.createDirectory(at: home.appendingPathComponent(".pi/agent"), withIntermediateDirectories: true)
                    for _ in 0..<3 {
                        live.changedOutside()
                        view.layoutSubtreeIfNeeded()
                        try await Task.sleep(for: .milliseconds(30))
                    }
                    expect(probes.listings == prior + 1,
                           "activation does not overlap a pending assistant lookup in \(language) (\(probes.listings - prior))")
                }
                try await wait {
                    view.layoutSubtreeIfNeeded()
                    return probes.listings >= prior + 2 && checkbox(view, Agent.pi.name) != nil
                }
                let stillClosed = try await showsOthers(false)
                expect(probes.listings == prior + 2 && stillClosed,
                       "only the latest pending lookup runs in \(language) (\(probes.listings - prior))")

                // Pause the readback of an edit. Its controls must stay locked,
                // but reading the names of other assistants is independent.
                // One edit succeeds, the other hits the unwritable test directory.
                let edit = english ? Agent.kimi : .codex
                // In one language, a previous activation has already read
                // the old Codex state and is still blocked on the next app.
                // Saving should not wait for that obsolete lookup to finish.
                let stale = DispatchSemaphore(value: 0)
                defer { stale.signal() }
                if !english {
                    let before = probes.listings
                    probes.holdNextListing(until: stale)
                    live.changedOutside()
                    try await wait { probes.listings > before }
                }
                let revision = live.outside, previous = probes.listings
                let gate = DispatchSemaphore(value: 0)
                do {
                    defer { gate.signal() }
                    probes.holdNextListing(until: gate)
                    guard press(view, edit.name) else {
                        expect(false, "can edit the assistant in the test home")
                        continue
                    }
                    try await wait { probes.listings > previous }
                    view.layoutSubtreeIfNeeded()
                    let locked = checkbox(view, edit.name)?.enabled == false
                    expect(!words(view).contains(L("详情", "Details")),
                           "the result waits until the updated controls are ready")
                    let opened = press(view, button)
                    let displayed = try await showsOthers(true)
                    expect(locked && opened && displayed && live.outside == revision && probes.onlyBackground,
                           "can inspect other assistants during an edit in \(language) (locked \(locked), opened \(opened), visible \(displayed))")
                    if english {
                        regular.store.prefTab = .pages
                        try await see(Words.prefs.language, in: view)
                        regular.store.prefTab = .ai
                        try await see(button, in: view)
                        expect(checkbox(view, edit.name)?.enabled == false,
                               "returning to the tab still prevents a second edit")
                        let reopened = press(view, button)
                        let readable = try await showsOthers(true)
                        expect(reopened && readable, "the returning tab can still see the list")
                    } else {
                        // The readback has passed Claude Code and Codex. A
                        // different client now changes the first connection.
                        expect(checkbox(view, Agent.claude.name)?.checked == true, "a second connection starts checked")
                        _ = await live.editAssistants { agents.disconnect(.claude) }
                        expect(!agents.connected(.claude), "the other client changed the test home")
                        live.changedOutside()
                    }
                }
                try await wait {
                    view.layoutSubtreeIfNeeded()
                    return live.outside != revision && checkbox(view, edit.name)?.enabled == true
                }
                if !english {
                    expect(checkbox(view, Agent.claude.name)?.checked == false,
                           "controls unlock with the second client's change reflected, even while the old activation is blocked")
                    stale.signal()
                    // Queue a barrier behind the released lookup before checking
                    // that it did not bring the old checked value back.
                    await live.assistantEdits.listings.waitForCurrentRead()
                    await Task.yield()
                    view.layoutSubtreeIfNeeded()
                }
                let feedback = words(view)
                expect(checkbox(view, edit.name)?.checked == false && !agents.connected(edit) &&
                       feedback.contains(Words.provider.retry) == english && feedback.contains(L("详情", "Details")) == english,
                       "the current tab shows the final checkbox and any retry in \(language)")
                let retained = try await showsOthers(true)
                expect(retained && probes.listings == previous + (english ? 1 : 2), "edit completion preserves the open list in \(language)")

                if !english {
                    // A failed disconnect leaves the assistant connected, but
                    // the user did not ask to reopen it to start searching.
                    let path = home.appendingPathComponent(".cursor").path
                    let before = live.outside
                    guard agents.connected(.cursor), chmod(path, 0o500) == 0 else { throw PrivateFile.invalid }
                    defer { chmod(path, 0o700) }
                    guard press(view, Agent.cursor.name) else { throw PrivateFile.invalid }
                    try await wait {
                        view.layoutSubtreeIfNeeded()
                        return live.outside != before && checkbox(view, Agent.cursor.name)?.enabled == true
                    }
                    let text = words(view)
                    expect(checkbox(view, Agent.cursor.name)?.checked == true && text.contains(Words.provider.retry)
                           && !text.contains(ReopenNote(agents: [.cursor]).message),
                           "an unsuccessful disconnect offers retry without telling the user to reopen the assistant")
                    guard chmod(path, 0o700) == 0, press(view, Words.provider.retry) else { throw PrivateFile.invalid }
                    try await wait {
                        view.layoutSubtreeIfNeeded()
                        return checkbox(view, Agent.cursor.name)?.checked == false && !live.assistantEdits.busy
                    }
                    expect(!agents.connected(.cursor) && !words(view).contains(Words.provider.retry),
                           "retrying a failed disconnect removes the connection and its retry action")
                }
                continue
            }
            if tab == .recording {
                try await wait { probes.asked > 0 }
                expect(probes.asked == 1, "startup checked once while opening the tab in \(language)")
                var launchRead = false
                live.launch = ({ launchRead = true; return false }, { _ in true })
                live.changedOutside()
                try await wait { launchRead && probes.asked == 2 }
                expect(launchRead && probes.asked == 2, "an outside change refreshes both startup settings in \(language)")
                try await see(L("清除最近的记录", "Clear recent records"), in:view)
            } else {
                try await see(Words.prefs.language, in:view)
            }
            let there = words(view)
            inquiries.append((tab, probes))
            // A small screen has less room, and scrolls.
            let small = (NSScreen.main?.visibleFrame.height ?? 800) < 700
            expect(small || fits(sheet), "the settings fit in \(language): \(tab.label)")
            if tab == .recording {
                expect([L("清除最近的记录", "Clear recent records"), L("只记录指定应用", "Only Listed Apps")].allSatisfy(there.contains), "what the menu no longer has is in the settings")
            }
        }

        // Check again after switching tabs so a late duplicate is counted.
        for (tab, probes) in inquiries {
            expect(!probes.usedMain && probes.asked == (tab == .recording ? 2 : 0), "only recording checks background startup once per change: \(tab.label)")
        }

        // The menu.
        let menu = DailyMenu(live, show: {})
        func titles() -> [String] { menu.menuNeedsUpdate(menu.menu); return menu.menu.items.filter { !$0.isSeparatorItem }.map(\.title) }
        let hide = L("隐藏菜单栏图标", "Hide Menu Bar Icon"), open = L("打开电脑历史", "Open Mac History"), quit = L("退出", "Quit")
        expect(titles() == [L("暂停", "Pause"), open, hide, quit], "the menu has four things in \(language)")
        live.pause()
        expect(titles() == [L("继续记录", "Resume Recording"), open, hide, quit], "and the first goes on while it is paused")
        live.resume()
        allowed = CapturePermissions(accessibilityTrusted: false, secureInput: false, inputMonitoring: false)
        let permissionTitle = L("开启系统权限…", "Turn On Permissions…")
        try await wait { titles().first == permissionTitle }
        expect(titles() == [permissionTitle, L("暂停", "Pause"), open, hide, quit], "a missing permission comes first")
        DailyMenu.hide(live) { false }
        expect(!defaults.bool(forKey: "desktop.hideMenuIcon"), "the icon stays unless that is agreed to")
        DailyMenu.hide(live) { true }
        expect(defaults.bool(forKey: "desktop.hideMenuIcon"), "and goes when it is")
        regular.store.prefTab = .pages
        let back = window(700), view = NSHostingView(rootView: PreferencesView(store: regular.store))
        back.contentView = view
        try await see(L("显示菜单栏图标", "Show menu bar icon"), in:view)
        expect(words(view).contains(L("显示菜单栏图标", "Show menu bar icon")), "the settings bring it back")
        back.close()
        regular.close()
        second.close()
    }
    if failed { throw PrivateFile.invalid }
}
