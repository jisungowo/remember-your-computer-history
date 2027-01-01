import AppKit
import SwiftUI

/// The menu bar is where a recorder that is always on gets controlled.
@MainActor
final class DailyMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()
    private let live: Live
    private let show: () -> Void

    init(_ live: Live, show: @escaping () -> Void) {
        self.live = live
        self.show = show
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
    }

    private func add(_ title: String, to menu: NSMenu, on: Bool = true, _ action: @escaping @MainActor () -> Void) {
        let item = ActionItem(title: title, run: action)
        item.isEnabled = on
        menu.addItem(item)
    }

    private func submenu(_ title: String) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let child = NSMenu()
        child.autoenablesItems = false
        item.submenu = child
        menu.addItem(item)
        return child
    }

    /// What one comes here for. Everything else is in the window.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        // The icon says that something is missing. This is what to do about it.
        if live.needsAccessibility || live.keyboardStatus == .inputMonitoringDenied {
            add(L("开启系统权限…","Turn On Permissions…"), to: menu) { [live] in
                if live.needsAccessibility { live.requestPermission() } else { live.requestKeyboard() }
            }
            menu.addItem(.separator())
        }
        switch live.phase {
        case .paused: add(L("继续记录","Resume Recording"), to: menu) { [live] in live.resume() }
        case .recording:
            let pause = submenu(L("暂停","Pause"))
            for choice in PauseChoice.allCases { add(choice.displayName, to: pause) { [live] in live.pause(choice.pause()) } }
        default: add(L("开始记录","Start Recording"), to: menu) { [live] in live.begin() }
        }
        add(L("打开电脑历史","Open Mac History"), to: menu, show)
        menu.addItem(.separator())
        add(L("隐藏菜单栏图标","Hide Menu Bar Icon"), to: menu) { [live] in Self.hide(live) }
        add(L("退出","Quit"), to: menu) { [live] in live.quit() }
    }

    /// Said before, since afterwards there is no icon to ask.
    static func hide(_ live: Live, agreed: @MainActor () -> Bool = asksToHide) {
        guard agreed() else { return }
        DesktopOptions.apply(["hideMenuIcon": true], to: DesktopOptions.defaults(for: live.root))
    }
    private static func asksToHide() -> Bool {
        let alert = NSAlert()
        alert.messageText = L("隐藏菜单栏图标？","Hide the menu bar icon?")
        alert.addButton(withTitle: L("隐藏","Hide"))
        alert.addButton(withTitle: L("取消","Cancel"))
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
}

extension Live {
    /// The time and the rows are the ones the question is about, however long
    /// it stays open.
    func clearRecent(_ title: String, _ seconds: TimeInterval, agreed: ((String) -> Bool)? = nil) {
        let span = Live.recent(seconds)
        while true {
            guard let extent = deletionExtent(for: span) else { return }
            let turn = previews.turn("delete_records")
            guard (agreed ?? Self.asksToClear)(title) else { return }
            // Something else was deleted meanwhile, and the files are not the ones that were asked about.
            guard previews.turn("delete_records") == turn else { continue }
            erase(span, within: extent)
            return
        }
    }
    private static func asksToClear(_ title: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = L("清除最近 \(title)的原始记录？","Clear records from the last \(title)?")
        alert.informativeText = L("删除后无法恢复。摘要和统计会保留。","This can’t be undone. Summaries and statistics are kept.")
        alert.addButton(withTitle: L("清除","Clear")).hasDestructiveAction = true
        alert.addButton(withTitle: L("取消","Cancel"))
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }
}

extension Live {
    /// The icon alone while all is well. Another one, with a word, whenever
    /// something that should be recorded is not.
    static func badge(_ phase: Phase, _ trouble: String) -> (symbol: String, title: String) {
        switch phase {
        case .recording, .stopping: return trouble.isEmpty ? ("clock.arrow.circlepath", "") : ("clock.badge.exclamationmark", trouble)
        case .paused: return ("pause.circle", phase.rawValue)
        case .idle: return ("clock.badge.xmark", phase.rawValue)
        }
    }
}

enum PauseChoice: String, CaseIterable {
    case short = "10 分钟", hour = "1 小时", tomorrow = "到明天早上 8 点", open = "直到我继续"

    /// So long, or until then.
    func pause() -> PauseEnd? {
        switch self {
        case .short: return .after(600)
        case .hour: return .after(3600)
        case .tomorrow: return end().map(PauseEnd.at)
        case .open: return nil
        }
    }

    func end(_ now: Date = Date()) -> Date? {
        switch self {
        case .short: return now.addingTimeInterval(600)
        case .hour: return now.addingTimeInterval(3600)
        case .tomorrow:
            return Calendar.current.nextDate(after: Calendar.current.startOfDay(for: now).addingTimeInterval(86399),
                                             matching: DateComponents(hour: 8), matchingPolicy: .nextTime)
        case .open: return nil
        }
    }
}

private final class ActionItem: NSMenuItem {
    private let run: @MainActor () -> Void
    init(title: String, run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @MainActor @objc private func fire() { run() }
}

extension Live {
    func quit() {
        guard canQuit() else { return }
        Resident.quitByUser()
        Quit.now()
    }
}

/// Before the app goes. What is deleted for good is asked about twice.
struct UninstallSheet: View {
    let live: Live
    @Environment(\.dismiss) private var dismiss
    @State private var stock: Uninstaller.Stock?
    @State private var withRecords = false
    @State private var asking = false

    init(live: Live, stock: Uninstaller.Stock? = nil) {
        self.live = live
        _stock = State(initialValue: stock)
    }

    private var uninstaller: Uninstaller { .real { [live] in live.finish(); return !live.active } }
    private func go() {
        let result = uninstaller.run(withRecords: withRecords), alert = NSAlert()
        if let result {
            alert.messageText = result.gone ? L("已卸载","Mac History was removed") : L("没有卸载","Mac History was not removed")
            // What is still there, and why where it did not go. All the rest is in what `--uninstall` says.
            let left = result.left.isEmpty ? [] : [L("这些没有删掉：","Still there:")] + result.left
            alert.informativeText = (left + (result.gone ? [] : result.said)).joined(separator:"\n")
        } else {
            alert.messageText = L("没有卸载","Mac History was not removed")
            alert.informativeText = L("请先从菜单栏退出，再试一次。","Quit it from the menu bar, then try again.")
        }
        alert.runModal()
        // It has ended, also where something was left.
        if result == nil { dismiss() } else { exit(0) }
    }

    /// What each file is called is in what `--uninstall` lists, and what was
    /// left behind is told at the end.
    private func fate(_ stock: Uninstaller.Stock, deleting: Bool) -> String {
        let rows = stock.rows.formatted(), summaries = stock.summaries.formatted()
        return deleting ? L("\(rows) 条记录、\(summaries) 份摘要，以及统计、设置和我的提示词会永久删除。",
                            "\(rows) records, \(summaries) summaries, statistics, settings and your prompts will be permanently deleted.")
            : L("\(rows) 条记录和 \(summaries) 份摘要会留在这台 Mac 上。", "\(rows) records and \(summaries) summaries will stay on this Mac.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(L("卸载电脑历史？","Uninstall Mac History?")).font(.headline)
            Text(L("会移除应用，并断开已接入的 AI。","This removes the app and disconnects your assistants.")).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let stock {
                Toggle(L("同时删除全部记录","Also delete everything it recorded"), isOn: $withRecords)
                Text(fate(stock, deleting: withRecords)).foregroundStyle(withRecords ? Color.red : .secondary).fixedSize(horizontal: false, vertical: true)
            } else { ProgressView().controlSize(.small) }
            HStack {
                Spacer()
                Button(L("取消","Cancel")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("卸载","Uninstall"), role: .destructive) { if withRecords { asking = true } else { go() } }.disabled(stock == nil)
            }
        }.padding(20).frame(width: 380).task { if stock == nil { stock = await Task.detached { Uninstaller.stock(.real) }.value } }
            .alert(L("永久删除全部记录？","Permanently delete everything?"), isPresented: $asking) {
                Button(L("卸载并删除","Uninstall and Delete"), role: .destructive, action: go)
                Button(L("取消","Cancel"), role: .cancel) {}
            } message: { Text(stock.map { fate($0, deleting: true) } ?? "") }
    }
}

extension Set {
    /// With what was added and without what was taken away between these two.
    func taking(from old: Self, to new: Self) -> Self { union(new.subtracting(old)).subtracting(old.subtracting(new)) }
}
