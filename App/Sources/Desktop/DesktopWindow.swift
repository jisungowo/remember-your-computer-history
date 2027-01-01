import AppKit
import Combine
import SwiftUI

final class Item: NSMenuItem {
    private let run: @MainActor () -> Void
    init(_ title: String, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command, on: Bool = true, check: Bool = false, _ run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: on ? #selector(fire) : nil, keyEquivalent: key)
        keyEquivalentModifierMask = mods; target = self; isEnabled = on; state = check ? .on : .off
    }
    required init(coder: NSCoder) { fatalError() }
    @MainActor @objc private func fire() { run() }
}
extension NSMenu {
    @discardableResult func sub(_ title: String) -> NSMenu {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""), menu = NSMenu(title: title)
        menu.autoenablesItems = false; item.submenu = menu; addItem(item); return menu
    }
}
@MainActor
final class PageTabs:NSSegmentedControl {
    weak var model: DesktopStore?
    override func menu(for event:NSEvent) -> NSMenu? {
        guard let store = model else { return nil }
        let point = convert(event.locationInWindow,from:nil)
        let menu = NSMenu(); menu.autoenablesItems = false
        let widths = store.pages.map { ($0.label as NSString).size(withAttributes:[.font:font ?? NSFont.systemFont(ofSize:13)]).width }
        let pad = (bounds.width - widths.reduce(0,+)) / CGFloat(max(1,widths.count))
        var x:CGFloat = 0
        for (i,p) in store.pages.enumerated() {
            x += widths[i]+pad
            if point.x <= x {
                menu.addItem(Item(Words.appMenu.movePlabelLeft(pLabel: "\(p.label)"),on:i>0) { store.movePage(p,-1) })
                menu.addItem(Item(Words.appMenu.movePlabelRight(pLabel: "\(p.label)"),on:i+1 < store.pages.count) { store.movePage(p,1) })
                menu.addItem(Item(Words.appMenu.hidePlabel(pLabel: "\(p.label)"),on:store.pages.count>1) { store.togglePage(p) })
                menu.addItem(.separator()); break
            }
        }
        for p in store.otherPages { menu.addItem(Item(Words.appMenu.addPlabel(pLabel: "\(p.label)")) { store.togglePage(p) }) }
        menu.addItem(.separator())
        for p in store.otherPages {
            menu.addItem(Item(p.label) { store.visit(p) })
        }
        menu.addItem(Item(Words.appMenu.customizeTabs) { store.settings() })
        return menu
    }
}
/// Own only the visible window. The recorder belongs to the app delegate.
@MainActor
final class Shell: NSObject, NSToolbarDelegate, NSSearchFieldDelegate {
    let store: DesktopStore
    private var bag = Set<AnyCancellable>()
    private unowned let window: NSWindow
    private var monitor: Any?
    private var reading = false
    private var active = true

    init(_ window: NSWindow, live: Live, summaries: Summaries) {
        self.window = window
        DesktopQuery.use(Query(root:live.root, summaries:summaries.resources))
        store = DesktopStore(live:live,summaries:summaries)
        super.init()
        store.shell = self
        tabs.model = store
        window.tabbingMode = .disallowed
        window.styleMask.formUnion([.miniaturizable, .resizable])
        window.titleVisibility = .hidden
        observe()
        if FirstLaunch.pending(in:store.base) {
            buildMenus()
            window.contentView = NSHostingView(rootView: Welcome(live:live, summaries:summaries, fit: { [weak self] height in
                guard let self, self.active, !self.reading else { return }
                self.resize(height:max(height,300), animate:self.window.isVisible)
            }) { [weak self] in
                self?.openPages(fromWelcome:true)
            })
            resize(height:430, animate:false)
        } else {
            openPages(fromWelcome:false)
        }
    }

    func close() {
        active = false
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        bag.removeAll()
        viewMenu.removeAllItems()
        NSApp.mainMenu = nil
        window.toolbar = nil
        window.contentView = nil
        store.close()
    }

    private func resize(height: CGFloat, animate: Bool) {
        let top = window.frame.maxY
        var rect = window.frameRect(forContentRect:NSRect(x:0,y:0,width:max(480,window.frame.width),height:height))
        if let screen = window.screen {
            rect.size.height = min(rect.height,screen.visibleFrame.height)
        }
        rect.origin = NSPoint(x:window.frame.minX,y:top-rect.height)
        window.setFrame(window.constrainFrameRect(rect,to:window.screen), display:true,
                        animate:animate && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }
    private func observe() {
        let center = NotificationCenter.default
        DesktopOptions.changed.sink { [weak self] _ in
            self?.store.refreshOptions()
        }.store(in:&bag)
        center.publisher(for:NSApplication.didBecomeActiveNotification).sink { [weak self] _ in
            guard let self else { return }
            self.store.live.changedOutside()
            if self.reading { self.refresh() }
        }.store(in:&bag)
        center.publisher(for:.NSCalendarDayChanged).sink { [weak self] _ in
            self?.refresh()
        }.store(in:&bag)
        store.summaries.filesChanged
            .debounce(for:.milliseconds(350),scheduler:RunLoop.main)
            .sink { [weak self] _ in self?.refresh(.notes) }.store(in:&bag)
        store.live.desktopDataChanged.sink { [weak self] change in
            guard let self, self.active, self.reading else { return }
            switch change {
            case .records(let span): self.store.forget(span)
            case .statistics: self.store.refreshStatistics()
            case .statisticsRemoved(let span):
                _ = self.store.stats.forget { $0.overlaps(span) }
                self.store.refreshStatistics()
            }
        }.store(in:&bag)
        // Update the current interval while the window is open. Avoid refreshing
        // an inactive page or interrupting a search or an editor. A month
        // takes seconds to read, and is read when the user comes back to it.
        Timer.publish(every:60,on:.main,in:.common).autoconnect().sink { [weak self] _ in
            guard let self, self.window.isKeyWindow, self.store.day == 0, self.store.length <= 7,
                  self.store.reader == nil, self.store.query.isEmpty, self.store.dialog == nil,
                  self.store.page != .ai else { return }
            self.refresh()
        }.store(in:&bag)
    }

    private func refresh(_ parts:DesktopStore.Parts = [.notes, .others]) {
        guard active, reading else { return }
        store.reload(parts)
    }

    private let tabs = PageTabs()
    private let viewMenu = NSMenu(title:Words.appMenu.view)
    weak var search: NSSearchField?

    private func openPages(fromWelcome:Bool) {
        guard active, !reading else { return }
        reading = true
        buildWindow()
        if fromWelcome || (window.contentView?.bounds.height ?? 0) < 400 {
            resize(height:600,animate:fromWelcome)
        }
        monitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { [weak self] event in
            guard let self else { return event }
            return self.escape(event)
        }
        observeToolbar()
        store.reload()
    }
    /// Esc：先清搜索，再取消选中的时间和应用
    private func escape(_ e: NSEvent) -> NSEvent? {
        guard e.window === window, window.attachedSheet == nil, store.dialog == nil,
              (window.firstResponder as? NSTextView)?.hasMarkedText() != true else { return e }
        if e.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
            switch e.charactersIgnoringModifiers {
            case ",": store.settings(); return nil
            case "f": beginSearch(); return nil
            case "r": store.reload(); return nil
            case "q": store.live.quit(); return nil
            case "w": window.performClose(nil); return nil
            default:
                if let number = Int(e.charactersIgnoringModifiers ?? ""), store.pages.indices.contains(number-1) {
                    store.switchPage(store.pages[number-1]); return nil
                }
            }
        }
        if e.keyCode != 53 {
            if !store.query.isEmpty && store.searchKey(e) { return nil }
            if search?.currentEditor() == nil && store.recordKey(e) { return nil }
            return e
        }
        if !store.query.isEmpty || store.finding { store.closeSearch() }
        else if store.page == .ai && store.composer.editing { store.finishQuestion() }
        else if !store.history.isEmpty { store.back() }
        else if let id = store.records.selection { store.records.opened[id] = nil; store.records.selection = nil }
        else if store.range != nil || store.focus != nil { store.range = nil; store.focus = nil }
        else { return e }
        return nil
    }
    @objc func beginSearch() {
        guard window.attachedSheet == nil else { return }
        store.finding = true
        DispatchQueue.main.async { [weak self] in
            guard let self, let field = self.search, field.window != nil else { return }
            self.window.makeFirstResponder(field)
            field.selectText(nil)
        }
    }
    // A width change can wrap text on every row above the visible
    // summary. Take the position before SwiftUI remeasures the day.
    private final class PageHost: NSHostingView<MainView> {
        override func setFrameSize(_ size: NSSize) {
            guard window != nil, frame.width > 0, size.width != frame.width else {
                super.setFrameSize(size)
                return
            }
            let store = rootView.store
            let timeline = store.page == .summary && store.query.isEmpty && store.reader == nil && !store.byTopic
            if timeline { store.keepPlace() }
            super.setFrameSize(size)
            if timeline { store.settle() }
        }
    }

    private func buildWindow() {
        let host = PageHost(rootView:MainView(store:store))
        host.sceneBridgingOptions = []
        window.contentView = host
        window.contentMinSize = NSSize(width: 460, height: 405)
        // AppKit measures the control as soon as the item is attached.
        configureTabs()
        let bar = NSToolbar(identifier: "main")
        bar.delegate = self; bar.displayMode = .iconOnly; bar.allowsUserCustomization = false
        bar.centeredItemIdentifiers = [.init("tabs")]
        window.toolbarStyle = .unified
        window.toolbar = bar
    }
    // MARK: 工具栏

    func toolbarDefaultItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { [.flexibleSpace, .init("tabs"), .flexibleSpace, .init("search")] }
    func toolbarAllowedItemIdentifiers(_ t: NSToolbar) -> [NSToolbarItem.Identifier] { toolbarDefaultItemIdentifiers(t) }
    func toolbar(_ t: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool) -> NSToolbarItem? {
        switch id.rawValue {
        case "tabs":
            tabs.trackingMode = .selectOne; tabs.target = self; tabs.action = #selector(tabbed); tabs.segmentStyle = .automatic
            let item = NSToolbarItem(itemIdentifier: id); item.view = tabs; item.label = NativeText.tabsLabel; item.visibilityPriority = .high; return item
        case "search":
            let item = NSToolbarItem(itemIdentifier:id)
            item.image = NSImage(systemSymbolName:"magnifyingglass",accessibilityDescription:Words.common.search)
            item.target = self; item.action = #selector(beginSearch)
            item.label = Words.common.search; item.toolTip = Words.appMenu.searchF
            return item
        default: return nil
        }
    }
    @objc private func tabbed() { guard store.pages.indices.contains(tabs.selectedSegment) else { return }; store.switchPage(store.pages[tabs.selectedSegment]) }
    func controlTextDidChange(_ note: Notification) { if let f = note.object as? NSSearchField, (f.currentEditor() as? NSTextView)?.hasMarkedText() != true { store.query = f.stringValue.trimmingCharacters(in: .whitespaces) } }

    // 系统恢复上次的窗口宽度时，五个默认尺寸的标签可能整组退进溢出菜单。
    // 用真实标签宽度分配留白，保留原顺序、字号和搜索按钮。
    private func configureTabs() {
        tabs.segmentCount = store.pages.count
        let dense = store.pages.count == 5 || isEnglish
        let font = NSFont.systemFont(ofSize:13,weight:.medium)
        for (i,p) in store.pages.enumerated() {
            tabs.setLabel(p.label, forSegment:i)
            tabs.setToolTip(p.said + "  ⌘\(i+1)",forSegment:i)
            let measured = (p.label as NSString).size(withAttributes:[.font:font]).width.rounded(.up)
            let padding: CGFloat = i == 0 || i == store.pages.count - 1 ? 22 : 14
            tabs.setWidth(dense ? measured + padding : 0,forSegment:i)
        }
        tabs.invalidateIntrinsicContentSize()
        tabs.sizeToFit()
    }
    /// Unlike SwiftUI, AppKit needs an explicit subscription. Observe just
    /// the tab inputs. Changes during a navigation share one main-actor turn.
    private struct Toolbar: Equatable {
        let language: UILanguage
        let pages: [Page]
        let selected: Page?
    }
    private var lastToolbar: Toolbar?
    private func observeToolbar() {
        guard active, reading else { return }
        let next = withObservationTracking {
            Toolbar(language: store.language, pages: store.pages, selected: store.query.isEmpty ? store.page : nil)
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeToolbar() }
        }
        guard next != lastToolbar else { return }
        let first = lastToolbar == nil
        let languageChanged = lastToolbar?.language != next.language
        let orderChanged = lastToolbar?.pages != next.pages
        lastToolbar = next
        if languageChanged {
            for item in window.toolbar?.items ?? [] {
                switch item.itemIdentifier.rawValue {
                case "tabs":
                    item.label = NativeText.tabsLabel
                    tabs.setAccessibilityLabel(NativeText.tabsLabel)
                case "search":
                    item.label = NativeText.searchLabel
                    item.image = NSImage(systemSymbolName:"magnifyingglass",accessibilityDescription:NativeText.searchLabel)
                    item.toolTip = NativeText.searchLabel + "  ⌘F"
                default: break
                }
            }
            window.title = Words.appMenu.macHistory
            buildMenus()
        }
        if orderChanged || languageChanged {
            let w:CGFloat = isEnglish && store.pages.count == 5 ? 520 : 460
            window.contentMinSize = NSSize(width:w,height:405)
            if window.frame.width < w { window.setContentSize(NSSize(width:w,height:window.contentView?.bounds.height ?? 600)) }
            if !first { configureTabs() }
            updateMenu()
        }
        tabs.selectedSegment = next.selected.flatMap { next.pages.firstIndex(of: $0) } ?? -1
    }
    private func updateMenu() {
        let view = viewMenu
        view.title = Words.appMenu.view
        view.removeAllItems()
        for (i,p) in store.pages.enumerated() {
            view.addItem(Item(p.label,String(i+1)) { [self] in store.switchPage(p) })
        }
        if !store.otherPages.isEmpty {
            view.addItem(.separator())
            for p in store.otherPages { view.addItem(Item(p.label) { [self] in store.visit(p) }) }
        }
        view.addItem(.separator())
        view.addItem(Item(Words.appMenu.customizeTabs) { [self] in store.settings() })
        view.addItem(.separator())
        view.addItem(Item(Words.common.back,"[") { [self] in store.back() })
        view.addItem(Item(Words.appMenu.goToLatest,"t") { [self] in
            guard store.page != .ai, store.reader == nil, store.query.isEmpty else { return }
            store.returnToLatest()
        })
        view.addItem(Item(Words.appMenu.previousPeriod,"[",[.command,.shift]) { [self] in step(-1) })
        view.addItem(Item(Words.appMenu.nextPeriod,"]",[.command,.shift]) { [self] in step(1) })
        view.addItem(.separator())
        view.addItem(Item(Words.appMenu.refresh,"r") { [self] in store.reload() })
    }
    private func step(_ direction:Int) {
        guard store.reader == nil, store.query.isEmpty, store.page != .ai else { return }
        store.step(direction)
    }
    private func buildMenus() {
        viewMenu.supermenu?.items.first(where:{ $0.submenu === viewMenu })?.submenu = nil
        let bar = NSMenu()
        let app = bar.sub(Words.appMenu.macHistory)
        if reading {
            app.addItem(Item(NativeText.settings,",") { [self] in store.settings() })
            app.addItem(.separator())
        }
        app.addItem(NSMenuItem(title: Words.toolbar.hide, action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")); app.addItem(Item(Words.appMenu.quitMacHistory, "q") { [weak self] in self?.store.live.quit() })
        let edit = bar.sub(NativeText.edit); edit.autoenablesItems = true
        for (t, a, k) in [(NativeText.cut, #selector(NSText.cut(_:)), "x"), (NativeText.copy, #selector(NSText.copy(_:)), "c"), (NativeText.paste, #selector(NSText.paste(_:)), "v"), (NativeText.selectAll, #selector(NSText.selectAll(_:)), "a")] { edit.addItem(NSMenuItem(title: t, action: a, keyEquivalent: k)) }
        if reading {
            edit.addItem(.separator()); edit.addItem(Item(Words.common.search, "f") { [self] in beginSearch() })
            let menuItem = NSMenuItem(title:Words.appMenu.view,action:nil,keyEquivalent:"")
            viewMenu.autoenablesItems = false; menuItem.submenu = viewMenu; bar.addItem(menuItem)
        }
        let win = bar.sub(NativeText.window); win.autoenablesItems = true
        win.addItem(NSMenuItem(title: Words.appMenu.close, action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")); win.addItem(NSMenuItem(title: NativeText.minimize, action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m"))
        NSApp.mainMenu = bar
    }

}
