import AppKit
import Combine
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let live: Live
    private let test: String?
    init(parent: URL, test: String? = nil) {
        self.live = Live(parent: parent)
        self.test = test
    }
    private var observation: AnyCancellable?
    private var status: NSStatusItem?
    private var control: Control.Server?
    private var updating = false
    private var desktop: Shell?
    private var optionObservation: AnyCancellable?
    private lazy var menu = DailyMenu(live, show: { [weak self] in self?.show() })
    private lazy var window: NSWindow = {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = "Mac History"
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        if Live.tools {
            window.contentView = NSHostingView(rootView: MainPanel(live:live))
            window.setContentSize(MainPanel.size)
        } else { window.setContentSize(NSSize(width:480,height:600)) }
        window.delegate = self
        return window
    }()

    func windowShouldClose(_ sender: NSWindow) -> Bool { confirmDiscard() }

    private func confirmDiscard() -> Bool {
        guard let draft = desktop?.store.composer, draft.changed else { return true }
        let alert = NSAlert()
        alert.messageText = L("放弃未保存的提示词？","Discard unsaved prompt changes?")
        alert.addButton(withTitle:L("继续编辑","Keep Editing"))
        alert.addButton(withTitle:L("放弃更改","Discard Changes")).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        desktop?.close()
        desktop = nil
        if !live.daily { live.finish() }
        live.clear()
    }

    @objc private func systemChange(_ event: Notification) { live.workspace(event.name) }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let test {
            Task {
                do {
                    try await sessionCheck(test)
                    exit(0)
                } catch { exit(1) }
            }
            return
        }
        let update = mode == "--continue-update" || mode == "--update-idle"
        // Another one runs, or is about to end.
        if !update, Resident.installed, case .taken = claim(2) {
            if mode != "--background" { _ = Control.ask("show") }
            exit(0)
        }
        // An update does it itself, once the version before has gone.
        if !update, held != nil { live.moveRecords() }
        live.canQuit = { [weak self] in
            guard let self else { return true }
            return !self.updating && !self.live.transferring && self.confirmDiscard()
        }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.imagePosition = .imageLeading
        if Live.tools {
            item.button?.target = self
            item.button?.action = #selector(toggle)
        } else { item.menu = menu.menu }
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                     NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification,
                     NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(systemChange), name: name, object: nil)
        }
        for name in [SystemState.lock, SystemState.unlock] {
            DistributedNotificationCenter.default().addObserver(self, selector: #selector(systemChange), name: name, object: nil)
        }
        observation = live.$phase.combineLatest(live.$trouble).sink { [weak item] phase, trouble in
            let shown = Live.badge(phase, trouble)
            item?.button?.image = NSImage(systemSymbolName: shown.symbol, accessibilityDescription: Words.appMenu.macHistory)
            let label = Self.statusText(phase, trouble, shown.title)
            item?.button?.title = label.isEmpty ? "" : " " + (Live.tools && phase == .idle ? "CH" : label)
            item?.button?.toolTip = Words.appMenu.macHistory + " · " + (isEnglish ? label.isEmpty ? "Recording" : label : phase.rawValue + (trouble.isEmpty ? "" : "，" + trouble))
        }
        status = item
        if !Live.tools {
            updateVisibility()
            optionObservation = DesktopOptions.changed
                .sink { [weak self] _ in self?.updateVisibility() }
        }
        window.center()
        // The version before answers and writes summaries until it has gone,
        // and goes on with both if this one does not take over.
        if !update { connect() }
        if update {
            updating = true
            Task { @MainActor in
                let args = Array(CommandLine.arguments.dropFirst(2))
                let idle = mode == "--update-idle"
                guard let request = DailyUpdate.Request(args, idle: idle), let build = DailyUpdate.appBuild,
                      let receipt = try? request.receiptURL(parent: .applicationSupportDirectory)
                else { updating = false; NSApp.terminate(nil); return }
                let state = await live.succeed(request, idle: idle) { connect() }
                updating = false
                do { try request.acknowledge(to: receipt, state: state, build: build) }
                catch {
                    if live.active { show() } else { NSApp.terminate(nil) }
                    return
                }
                if state == "error" { NSApp.terminate(nil); return }
                if !idle { live.requestAccess() }
                Resident.sync()
                if live.needsAccessibility { show() }
            }
        } else if mode == "--start-mvp" {
            live.open()
            window.orderFrontRegardless()
        } else if mode == "--background" {
            openInBackground()
        } else {
            Resident.sync()
            live.open()
            show()
        }
    }

    /// At login and after an unexpected end nobody asked for it. A setup that
    /// was left goes on when the user opens the app.
    static func showsWindow(_ mode: String, _ live: Live) -> Bool { mode != "--background" || live.phase == .idle }
    func openInBackground() {
        Resident.sync()
        live.open()
        if Self.showsWindow("--background", live) { show() }
    }

    private var held: Int32?
    @discardableResult
    private func claim(_ seconds: Double) -> Resident.Claim {
        let claim = Resident.claim(URL.applicationSupportDirectory.appendingPathComponent("Mac History"), waiting: seconds)
        if case .mine(let lock) = claim { held = lock }
        return claim
    }

    /// Summaries and the local Agent connection, for the installed app only.
    private func connect() {
        guard Resident.installed else { return }
        // After an update the version before has gone by now.
        if held == nil { claim(5) }
        let memory = live.root.deletingLastPathComponent().appendingPathComponent("Memory")
        let summaries = Summaries(live: live.root, memory: memory)
        try? FileManager.default.createDirectory(at: memory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        live.keepsStatistics = StatisticsKeeper(live: live.root, folder: live.statistics)
        live.keepsStatistics?.begin()
        live.summaries = summaries
        summaries.begin()
        control = Control.Server(Control.path, log: live.requests) { [weak self] method, body in
            if method == "show", let self { show(); return .ok(Data("{}".utf8)) }
            return self?.live.answer(method, body) ?? .failed("Mac History is closing.")
        }
    }

    private static func statusText(_ phase: Live.Phase, _ trouble: String, _ title: String) -> String {
        guard isEnglish else { return title }
        switch phase {
        case .idle: return "Off"
        case .paused: return "Paused"
        case .recording, .stopping: return trouble.isEmpty ? "" : "Limited"
        }
    }

    private func updateVisibility() {
        UILanguage.current = UILanguage(rawValue: UserDefaults.standard.string(forKey:"ui.language") ?? "") ?? .system
        let shown = Live.badge(live.phase,live.trouble)
        let label = Self.statusText(live.phase,live.trouble,shown.title)
        status?.button?.title = label.isEmpty ? "" : " " + label
        status?.button?.toolTip = Words.appMenu.macHistory + " · " + live.recordingTitle
        status?.isVisible = !UserDefaults.standard.bool(forKey:"desktop.hideMenuIcon")
    }

    private func show() {
        guard !updating else { return }
        if !Live.tools, desktop == nil {
            if let summaries = live.summaries {
                desktop = Shell(window,live:live,summaries:summaries)
            } else {
                window.contentView = NSHostingView(rootView: MainPanel(live:live))
                window.setContentSize(MainPanel.size)
            }
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func toggle() {
        if !live.active && window.isVisible && window.isKeyWindow && window.attachedSheet == nil {
            window.orderOut(nil)
        } else {
            show()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if updating || live.transferring { return .terminateCancel }
        live.finish()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        live.finish()
    }
}

let mode = CommandLine.arguments.dropFirst().first ?? ""
switch mode {
case "--check-session":
    MainActor.assumeIsolated {
        let parent = URL.currentDirectory()
        guard CommandLine.arguments.count == 3, parent.deletingLastPathComponent().path == "/private/tmp",
              parent.lastPathComponent.hasPrefix("ch-trial-") else { exit(2) }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let delegate = AppDelegate(parent: parent, test: CommandLine.arguments[2])
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
case "--mcp":
    Assistant.serve()
case "--query":
    exit(QueryCommand.run(Array(CommandLine.arguments.dropFirst(2))))
case "--agents":
    exit(Agents.command(Array(CommandLine.arguments.dropFirst(2))))
case "--sign":
    exit(Installer.sign(Array(CommandLine.arguments.dropFirst(2))))
case "--install":
    exit(Installer.command(Array(CommandLine.arguments.dropFirst(2))))
case "--uninstall":
    exit(MainActor.assumeIsolated { Uninstaller.command(Array(CommandLine.arguments.dropFirst(2))) })
case "--stand-in":
    StandIn.run(Array(CommandLine.arguments.dropFirst(2)))
case "--ensure":
    MainActor.assumeIsolated { Resident.ensure() }
case "--check-window":
    MainActor.assumeIsolated { windowCheck(CommandLine.arguments.dropFirst(2).first ?? "") }
case "--check-keys":
    MainActor.assumeIsolated { keyCheck(CommandLine.arguments.dropFirst(2).first ?? "") }
case "--check-hits":
    MainActor.assumeIsolated { hitCheck(CommandLine.arguments.dropFirst(2).first ?? "") }
case "--check-taps":
    MainActor.assumeIsolated { tapCheck(Double(CommandLine.arguments.dropFirst(2).first ?? "") ?? 60) }
default:
    if let refusal = Resident.refusal(mode) {
        (refusal.status == 0 ? FileHandle.standardOutput : .standardError).write(Data((refusal.text + "\n").utf8))
        exit(refusal.status)
    }
    if Download.opened { MainActor.assumeIsolated { Download.run() } }
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = AppDelegate(parent: URL.applicationSupportDirectory)
        app.setActivationPolicy(.accessory)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
