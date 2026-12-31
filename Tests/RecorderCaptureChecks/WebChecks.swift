import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

/// Model the attributes observed in an offline WebKit tree. The URLs
/// are inert AX values. No web process or external navigation is started.
@MainActor
final class Page {
    let host = NSView(frame: NSRect(x: 8, y: 140, width: 360, height: 45))
    let attachment = NSAccessibilityElement()
    let scroll = NSAccessibilityElement()
    let area = NSAccessibilityElement()
    let first = NSAccessibilityElement(), second = NSAccessibilityElement()
    let button = NSAccessibilityElement()
    let lines = (0..<18).map { _ in NSAccessibilityElement() }
    let links = ["https://links.invalid/one", "https://links.invalid/two"]
    let routes = ["https://books.invalid/desk?id=river#west", "https://books.invalid/desk?id=field#east"]
    var children: [NSAccessibilityElement] { [button, first, second] + lines }

    init(_ window: NSWindow) {
        host.setAccessibilityElement(true)
        host.setAccessibilityRole(.group)
        window.contentView!.addSubview(host)
        func configure(_ node: NSAccessibilityElement, _ role: String, _ parent: AnyObject) {
            node.setAccessibilityParent(parent)
            node.setAccessibilityWindow(window)
            node.setAccessibilityTopLevelUIElement(window)
            node.setAccessibilityRole(.init(rawValue: role))
        }
        configure(attachment, kAXGroupRole, host)
        configure(scroll, kAXScrollAreaRole, attachment)
        configure(area, "AXWebArea", scroll)
        configure(button, kAXButtonRole, area)
        area.setAccessibilityLabel("Offline gallery")
        for item in [first, second] {
            configure(item, "AXLink", area)
            item.setAccessibilityTitle("Details")
        }
        for item in lines { configure(item, kAXStaticTextRole, area) }
        area.setAccessibilityChildren(children)
        scroll.setAccessibilityChildren([area])
        attachment.setAccessibilityChildren([scroll])
        show(0)
    }

    func show(_ version: Int) {
        let n = min(1, version)
        area.setAccessibilityURL(URL(string: routes[n]))
        button.setAccessibilityTitle("Open\(n)")
        button.setAccessibilityHelp("OnlyHint\(n)")
        for (index, line) in lines.enumerated() {
            line.setAccessibilityValue("Article\(n)-\(index)-end")
        }
        first.setAccessibilityURL(URL(string: links[version == 2 ? 1 : 0]))
        second.setAccessibilityURL(URL(string: links[version == 2 ? 0 : 1]))
        host.setAccessibilityChildren([attachment])
    }

    /// Independent walk, limited to this hidden window, to partition its
    /// own AX handles into host and modelled WebContent elements.
    func renderer() throws -> Set<AXUIElement> {
        var result = Set<AXUIElement>()
        func walk(_ node: AXUIElement, parentGroup: Bool) throws {
            var owner: pid_t = 0, raw: CFTypeRef?
            guard AXUIElementGetPid(node, &owner) == .success, owner == getpid(),
                  AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &raw) == .success else {
                throw Failed(label: "own synthetic AX node expected")
            }
            let isGroup = raw as? String == kAXGroupRole
            if parentGroup && isGroup { result.insert(node) }
            if AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &raw) == .success {
                for child in raw as? [AXUIElement] ?? [] { try walk(child, parentGroup: isGroup) }
            }
        }
        try walk(ownElement(kAXFocusedWindowAttribute), parentGroup: false)
        guard result.count == 1 else { throw Failed(label: "incomplete page fixture") }
        return result
    }
}

/// Helper
@MainActor
private func click(_ session: CaptureSession, _ window: NSWindow) throws {
    let tap = try session.watchOwnMouse(window: window)
    for type: CGEventType in [.leftMouseDown, .leftMouseUp] {
        tap.event(type, try mouseValue(type))
    }
    RunLoop.main.run(until: Date().addingTimeInterval(0.07))
}

/// Spec: capture.md 记录项
/// Mechanism: a renderer that owns the page of a browser.
@MainActor
func rendererChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, page = Page(fixture.window)
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil }
        let renderer = try page.renderer()
        let simulatedPID = pid_t.max
        let granted = CapturePermissions(accessibilityTrusted: true, secureInput: false)
        page.attachment.setAccessibilityTitle("RendererOnly")
        page.attachment.setAccessibilityHelp("RendererOnly")
        var accepted = 0
        for early in [true, false] {
            page.show(0)
            if early { page.host.setAccessibilityChildren([]) }
            let sink = Sink(), session = local(sink, permissions: { granted })
            session.ownRenderer = { renderer.contains($0) ? (simulatedPID, true) : nil }
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            if sink.last?.kind == "local.interface_snapshot" {
                for step in 0...2 {
                    page.show(step)
                    try click(session, window)
                }
            }
            try session.stop()
            let clicks = sink.events.filter { $0.kind == "mouse.click" }
            let counts = session.mouseRegistration.counts
            print("RENDERER early=\(early) received=\(counts[.received, default: 0]) cancelled=\(counts[.cancelled, default: 0]) suppressed=\(sink.suppressed.count) clicks=\(clicks.count)")
            let leaked = try sink.contains("RendererOnly")
            if clicks.count == 3 && counts[.written] == 3 && sink.suppressed.isEmpty && !leaked &&
                clicks.allSatisfy({ $0.body["app"]?["processIdentifier"] == .int(Int64(getpid())) &&
                                    $0.body["mouse"]?["target"]?["role"] == .string("AXButton") }) {
                accepted += 1
            }
        }
        try check("a verified renderer keeps three host clicks in both launch orders", accepted == 2)
        let root = try ownElement(kAXFocusedWindowAttribute)
        for fault in ["unsigned", "second PID", "other parent", "other window", "other top level", "broken return", "role",
                      "secure", "removed", "signature change", "different focus"] {
            let sink = Sink(), session = local(sink, permissions: { granted })
            var sampled = false
            session.ownRenderer = { element in
                guard renderer.contains(element) else { return nil }
                return (simulatedPID, fault != "unsigned" && !(sampled && fault == "signature change"))
            }
            session.ownAXBatch = { names, values in
                if names.contains(kAXHelpAttribute) && !sampled {
                    sampled = true
                    if fault == "removed" { page.host.setAccessibilityChildren([]) }
                    if fault == "different focus" { app.fixtureFocus = fixture.text }
                }
                var slots = values
                if fault == "broken return", let i = names.firstIndex(of: kAXParentAttribute),
                   let r = names.firstIndex(of: kAXRoleAttribute), values[r] as? String == kAXScrollAreaRole {
                    slots[i] = root
                }
                if names.contains(kAXTopLevelUIElementAttribute) {
                    switch fault {
                    case "second PID":
                        slots[names.firstIndex(of: kAXChildrenAttribute)!] = Array(renderer) as NSArray
                    case "other parent": slots[names.firstIndex(of: kAXParentAttribute)!] = root
                    case "other window": slots[names.firstIndex(of: kAXWindowAttribute)!] = NSNull()
                    case "other top level": slots[names.firstIndex(of: kAXTopLevelUIElementAttribute)!] = NSNull()
                    case "role": slots[names.firstIndex(of: kAXRoleAttribute)!] = kAXButtonRole as NSString
                    case "secure": slots[names.firstIndex(of: kAXSubroleAttribute)!] = kAXSecureTextFieldSubrole as NSString
                    default: break
                    }
                }
                return slots
            }
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window, action: .click())
            try session.stop()
            let final = ["removed", "signature change", "different focus"].contains(fault)
            try check("bridge rejects \(fault) \(final ? "before append" : "before values")",
                      sampled == final && sink.events.map(\.kind) == ["session.started", "session.ended"] &&
                      sink.suppressed.count == 1)
            app.fixtureFocus = fixture.button.cell
            page.show(0)
        }

        // Keep both inactive-window hit proofs. Only the window tree
        // behind the host button contains a structural renderer bridge.
        app.fixtureWindow = nil
        app.fixtureFocus = nil
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 210)
        let match: NSDictionary = [kCGWindowOwnerPID as String: getpid(), kCGWindowNumber as String: 72,
                                   kCGWindowBounds as String: bounds.dictionaryRepresentation]
        for fault in ["none", "unsigned", "secure", "site", "detached"] {
            page.show(0)
            if fault == "site" { page.area.setAccessibilityURL(URL(string: "https://outside.invalid/")) }
            page.first.setAccessibilitySubrole(fault == "secure" ? .secureTextField : nil)
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                              allowedWebsiteHosts: ["books.invalid"])
            let sink = Sink(), session = CaptureSession(configuration: config, sink: sink,
                source: .inProcess(bundleIdentifier: bundle, permissionProvider: { granted }))
            session.ownWindowGeometry = ({ bounds }, { [match] })
            session.ownRenderer = { renderer.contains($0) ? (simulatedPID, fault != "unsigned") : nil }
            session.ownAXBatch = { names, slots in
                if fault == "detached", names.contains(kAXHelpAttribute) { page.host.setAccessibilityChildren([]) }
                return slots
            }
            try session.start(pollingInterval: nil)
            try click(session, window)
            try session.stop()
            let actions = sink.events.filter { $0.kind == "mouse.click" }
            let leak = try sink.contains("RendererOnly")
            try check("inactive verified recipient with renderer fault \(fault)",
                      session.mouseRegistration.counts[.received] == 2 && !leak &&
                      (fault == "none" ? actions.count == 1 && actions.first?.text?.contains("OnlyHint0") == true &&
                          actions.first?.body["window"]?["url"] == .string(page.routes[0]) :
                          actions.isEmpty && sink.suppressed.count == 1))
        }
    }
}

/// Spec: capture.md 能找回源头的线索, 记录项
@MainActor
func pageChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil }
        let page = Page(window)
        for system in [true, false] {
            page.host.setAccessibilityChildren([])
            let rows = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
                let recorder = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle) {
                    CapturePermissions(accessibilityTrusted: true, secureInput: false)
                })
                try recorder.start(at: epoch, pollingInterval: nil)
                if system { try recorder.captureOwnAX(window: window, at: epoch) }
                else { try recorder.capture(window: window, target: fixture.button, at: epoch) }
                for step in 0...2 {
                    page.show(step)
                    if system { try recorder.captureOwnAX(window: window, action: .click(), at: epoch) }
                    else { try recorder.capture(window: window, target: fixture.button, action: .click(), at: epoch) }
                }
                try recorder.stop(at: epoch)
                return epoch
            }.flatMap(\.events)
            let clicks = rows.filter { $0["kind"] as? String == "mouse.click" }
            let addresses = clicks.compactMap { ($0["window"] as? [String: Any])?["url"] as? String }
            let last = clicks.last?["ax"] as? [String: String]
            let changes = last?["text"]?.split(separator: "\n").filter { $0.first == "~" }.count ?? 0
            print("PAGE system=\(system) clicks=\(clicks.count) URLs=\(addresses.count) changedLinks=\(changes)")
            try check("one shell followed by three real stored actions without a fake window switch",
                      rows.count == 6 && clicks.count == 3 && rows[1]["kind"] as? String == "local.interface_snapshot")
            try check("the unique web area supplies each query and fragment on the receiving window",
                      addresses == page.routes + [page.routes[1]])
            try check("only the two links change when equal labels exchange destinations", changes == 2)
            try checkReplay("each page, paragraph, hint and ordered link target replays on its own node",
                            data: ["rows": rows, "links": page.links, "count": page.lines.count], script: #"""
            import sys, json
            sys.path.insert(0,sys.argv[1])
            from ax_decode import Replay
            d=json.load(sys.stdin)
            rep=Replay()
            for i,e in enumerate(d['rows'][1:-1],-1):
                nodes=rep.feed((e['app']['processIdentifier'],e['window']['windowID']),e['ax'])
                lines=[node.body for node in nodes.values()]
                text='\n'.join(lines)
                if i==-1:
                    assert 'Offline gallery' not in text
                    continue
                n=min(1,i)
                assert e['mouse']['target']['role']=='AXButton'
                assert 'url' not in e['mouse']['target']
                assert sum(e['window']['url'] in l and 'Offline gallery' in l for l in lines)==1
                assert sum('Open'+str(n) in l and 'OnlyHint'+str(n) in l for l in lines)==1
                assert 'Article'+str(1-n)+'-' not in text and 'OnlyHint'+str(1-n) not in text
                parts=['Article%d-%d-end'%(n,j) for j in range(d['count'])]
                assert all(text.count(p)==1 for p in parts)
                assert [text.index(p) for p in parts]==sorted(text.index(p) for p in parts)
                urls=d['links'][::-1] if i==2 else d['links']
                names=[line for line in lines if 'Details' in line]
                assert len(names)==2 and all(link in line and text.count(link)==1 for link,line in zip(urls,names))
                if i==2: assert all(l.startswith('~') and 'Details' in l for l in e['ax']['text'].splitlines())
            """#)
        }
    }
}

/// Spec: capture.md 排除, 能找回源头的线索, 不记什么
/// Mechanism: the lists of hosts of the command line, which insist on a page.
@MainActor
func siteChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, page = Page(window)
        app.fixtureFocus = fixture.button.cell
        let host = "books.invalid"
        let base = "https://" + host + "/catalog"
        let safe = "https://other.invalid/chapter#first"
        let permitted = Set(["BOOKS.invalid"])

        @MainActor func observe(_ allowed: Set<String>? = nil, content: Bool = true, selected: Bool = true,
                                policy: WebsitePolicy? = nil,
                                batch: (([String], [AnyObject]) -> [AnyObject])? = nil) throws -> Sink {
            let sink = Sink()
            let config = CaptureConfiguration(bundleIdentifiers: [selected ? bundle : "example.unselected"],
                                              recordContent: content, recordActions: true,
                                              excludedWindowTitlePatterns: ["^Blocked"], allowedWebsiteHosts: allowed,
                                              websitePolicy: policy)
            let session = CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: bundle) {
                CapturePermissions(accessibilityTrusted: true, secureInput: false)
            })
            session.ownAXBatch = batch
            try session.start(at: epoch, pollingInterval: nil)
            try session.captureOwnAX(window: window, action: .click(), at: epoch)
            try session.stop(at: epoch)
            return sink
        }
        func withheld(_ sink: Sink) -> Bool {
            sink.events.map(\.kind) == ["session.started", "session.ended"] && sink.suppressed.count == 1
        }
        let expected = try observe(permitted)
        let reference = expected.events.first { $0.kind == "local.interface_snapshot" }
        try check("an allowed page can describe off-site links without treating them as documents",
                  reference?.body["window"]?["url"] == .string(page.routes[0]) &&
                  page.links.allSatisfy { reference?.text?.contains($0) == true })
        page.area.setAccessibilityLabel(nil)
        let anonymous = try observe(permitted)
        try check("a missing document label does not suppress a titled window with a verified site",
                  anonymous.events.count == 4 && anonymous.events[1].body["window"]?["url"] == .string(page.routes[0]))
        page.area.setAccessibilityLabel("Offline gallery")
        let notSelected = try observe(permitted, selected: false)
        try check("host permission never selects an application", notSelected.events.count == 2 && notSelected.suppressed.isEmpty)
        let before = fixture.text.reads
        let metadata = try observe(permitted, content: false)
        let emitted = try ["Offline gallery", "books.invalid", "links.invalid", "OnlyHint", "Article"].contains {
            try metadata.contains($0)
        }
        try check("metadata mode stores no page title, address, target or body values",
                  metadata.events.count == 4 && !emitted && fixture.text.reads == before)
        for address in [nil, "about:blank", safe, "https://sub.books.invalid/", "https://books.invalid.other.invalid/",
                        "https://books.invalid@other.invalid/", "https://other.invalid@books.invalid/"] {
            page.area.setAccessibilityURL(address.flatMap(URL.init(string:)))
            let sample = try observe(permitted)
            try check("site verification before values rejects \(address ?? "an absent address")", withheld(sample))
        }
        page.show(0)
        let empty = try observe([])
        page.host.setAccessibilityChildren([])
        let shell = try observe(permitted)
        try check("neither an empty allowlist nor a native shell authorizes a page", withheld(empty) && withheld(shell))
        page.show(0)
        for title in ["Private Browsing", "Incognito", "Blocked tab", "News — Private", "Work [Private]",
                      "Privates Fenster", "隐私浏览"] {
            page.area.setAccessibilityLabel(title)
            let veto = try observe()
            try check("page title veto before controls \(title)", withheld(veto))
        }
        page.area.setAccessibilityLabel("Offline gallery")
        page.first.setAccessibilitySubrole(.secureTextField)
        let secret = try observe(permitted)
        page.first.setAccessibilitySubrole(nil)
        try check("secure descendant and site/title vetoes all precede control reads",
                  withheld(secret) && fixture.text.reads == before)
        let originalTitle = window.title
        for title in ["Regional private markets", "Economic privatization overview", "Introduction to private equity", "One private tab",
                      "Guide to private tabs", "Private Document", "隐私政策"] {
            page.area.setAccessibilityLabel(title)
            let record = try observe(permitted)
            try check("ordinary page prose survives \(title)",
                      record.events.count == 4 && record.events[1].text?.contains(title) == true)
            window.title = title
            let mirrored = try observe()
            try check("a matching ordinary document and window title survives \(title)",
                      mirrored.events.map(\.kind) == ["session.started", "local.interface_snapshot", "mouse.click", "session.ended"] &&
                      mirrored.events[1].body["window"]?["title"] == .string(title) &&
                      mirrored.events[1].text?.contains("Article") == true && mirrored.suppressed.isEmpty)
            page.area.setAccessibilityLabel("Another heading")
            let unrelated = try observe()
            try check("the word in a window title needs no explanation by the page",
                      !withheld(unrelated) && unrelated.events[1].body["window"]?["title"] == .string(title))
            window.title = originalTitle
        }
        for marker in ["Private Browsing", "Report [Private]", "Blocked private label"] {
            page.area.setAccessibilityLabel(marker)
            window.title = marker
            let denied = try observe()
            try check("matching titles never clear a private or excluded window \(marker)", withheld(denied))
        }
        window.title = originalTitle
        page.area.setAccessibilityLabel("Offline gallery")

        page.host.setAccessibilityChildren([])
        let other = "example.fixture.native"
        let scoped = CaptureConfiguration(bundleIdentifiers: [bundle, other], recordContent: true, recordActions: true,
                                          websiteHostsByBundle: [bundle: permitted])
        @MainActor func sample(_ id: String, allowed: Bool = true, config: CaptureConfiguration) throws -> Sink {
            let sink = Sink()
            let recorder = CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: id) {
                CapturePermissions(accessibilityTrusted: allowed, secureInput: false)
            })
            try recorder.start(at: epoch, pollingInterval: nil)
            try recorder.captureOwnAX(window: window, action: .click(), at: epoch)
            try recorder.capture(window: window, isFrontmost: false, at: epoch)
            try recorder.stop(at: epoch)
            return sink
        }
        let native = try sample(other, config: scoped)
        let deniedShell = try sample(bundle, config: scoped)
        let deniedSite = try sample(bundle, allowed: false, config: scoped)
        let appOnly = try sample(other, allowed: false, config: scoped)
        try check("a site restriction on one selected app leaves another selected native app alone",
                  withheld(deniedShell) && native.events.contains { $0.kind == "mouse.click" })
        try check("no unverified foreground fallback for a site-restricted app without AX",
                  deniedSite.events.count == 2 && appOnly.events.contains { $0.kind == "app.activated" })
        let browserPolicy = try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["blocked.invalid"])
        let browsers = CaptureConfiguration(bundleIdentifiers: [bundle, other], recordContent: true,
                                             recordActions: true, websitePolicy: browserPolicy)
        let missingURL = try sample(bundle, config: browsers)
        let ordinaryApp = try sample(other, config: browsers)
        try check("a page without a readable address is left to the application rule, in a browser as elsewhere",
                  missingURL.events.contains { $0.kind == "mouse.click" } && ordinaryApp.events.contains { $0.kind == "mouse.click" })
        let policy = try WebsitePolicy(defaultBehavior: .deny, allowedDomains: permitted)
        let restricted = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                              websitePolicy: policy)
        let deniedAX = try sample(bundle, allowed: false, config: restricted)
        let fallback = try sample(bundle, config: restricted)
        try check("without the permission no address can be read, and the application rule decides",
                  deniedAX.events.contains { $0.kind == "app.activated" } && fallback.events.contains { $0.kind == "mouse.click" })
        for mode in ["mixed", "unread", "unread and excluded", "changed"] {
            var calls = 0
            let frame = try observe(policy: policy) { names, raw in
                guard names == [kAXURLAttribute, kAXDocumentAttribute] else { return raw }
                calls += 1
                let first: AnyObject = mode.hasPrefix("unread") ? NSNumber(value: 7) : base as NSString
                let second = mode == "mixed" || mode == "unread and excluded" || (mode == "changed" && calls > 1) ? safe : base
                return [first, second as NSString]
            }
            if mode == "unread" {
                try check("an address that cannot be read withholds nothing", calls > 0 && !withheld(frame))
            } else { try check("\(mode) native address cannot bypass a site exclusion", calls > 0 && withheld(frame)) }
        }
        page.show(0)
        let malformed = try observe(policy: policy) { names, raw in
            var fields = raw
            if let role = names.firstIndex(of: kAXRoleAttribute), raw[role] as? String == "AXWebArea",
               let i = names.firstIndex(of: kAXURLAttribute) { fields[i] = NSNumber(value: 7) }
            return fields
        }
        try check("a page with an address that cannot be read is recorded, without an address",
                  !withheld(malformed) && malformed.events.allSatisfy { $0.body["window"]?["url"] == nil })
        fixture.text.onRead = { page.area.setAccessibilityURL(URL(string: safe)) }
        let moved = try observe(policy: policy)
        fixture.text.onRead = nil
        page.show(0)
        try check("an excluded navigation during a policy read cancels the frame", withheld(moved))
        let ordinary = try sample(bundle, config: scoped)
        page.area.setAccessibilityURL(URL(string: safe))
        let offsite = try sample(bundle, config: scoped)
        let narrowed = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                            allowedWebsiteHosts: permitted, websiteHostsByBundle: [bundle: ["other.invalid"]])
        let both = try sample(bundle, config: narrowed)
        try check("per-app scope validates the actual host and cannot widen a common limit",
                  ordinary.events.count == 4 && withheld(offsite) && withheld(both))
        do {
            let misconfigured = CaptureConfiguration(bundleIdentifiers: [bundle], websiteHostsByBundle: [other: permitted])
            _ = try sample(bundle, config: misconfigured)
            throw Failed(label: "site rule with no selected app silently ignored")
        } catch CaptureError.invalidWebsiteScope {
            try check("an unknown app in site configuration blocks start", true)
        }
        page.show(0)

        let second = Page(window)
        second.area.setAccessibilityURL(URL(string: safe))
        let multi = try observe()
        let tree = multi.events.first { $0.kind == "local.interface_snapshot" }
        try check("two primary pages have distinct tree addresses and no guessed window address",
                  tree?.body["window"]?["url"] == nil && tree?.text?.contains(safe) == true &&
                  tree?.text?.contains(page.routes[0]) == true)
        let mixed = try observe(permitted)
        second.host.removeFromSuperview()
        second.area.setAccessibilityParent(page.area)
        page.area.setAccessibilityChildren(page.children + [second.area])
        let framed = try observe(permitted)
        let allowedFrames = try observe([host, "other.invalid"])
        try check("a nested document cannot enlarge or replace the top-level site",
                  withheld(mixed) && withheld(framed) &&
                  allowedFrames.events[1].body["window"]?["url"] == .string(page.routes[0]))
        page.area.setAccessibilityChildren(page.children)

        for change in ["site", "query", "fragment", "title"] {
            page.show(0)
            var changed = false
            fixture.text.onRead = {
                changed = true
                if change == "title" { page.area.setAccessibilityLabel("Blocked tab"); return }
                let next = change == "site" ? safe : page.routes[0].replacingOccurrences(
                    of: change == "query" ? "river" : "west", with: "moved")
                page.area.setAccessibilityURL(URL(string: next))
            }
            let torn = try observe(permitted)
            fixture.text.onRead = nil
            page.area.setAccessibilityLabel("Offline gallery")
            try check("a mid-read \(change) change discards every field of the mixed frame", changed && withheld(torn))
        }

        let marker = "SecretSentinel"
        for raw in ["https://user:" + marker + "@" + host, base + "?api_key=" + marker,
                    base + "?userPassword=" + marker, base + "#access_token=" + marker, base + "?page=2&token=" + marker] {
            page.area.setAccessibilityURL(URL(string: raw))
            page.first.setAccessibilityURL(URL(string: raw))
            let record = try observe()
            let leak = try record.contains(marker)
            try check("no secret from page or link address reaches a field", !leak && record.events.count == 4)
        }
        let cases = ["?id=red#first", "?page=3&sort=name#two", "?id=1&id=%32#three",
                     "?chapter=two#top", "?book=red#side", "?thread=102#msg-4", "?product=wash",
                     "?language=en&part=3", "?section=green#page/2", "#/read/42",
                     "?id=0508c5c6-f7b2-4a70-b0b4-59bbf388aa93", "?city=%E5%8D%97&color=rose",
                     "?view=my%20inbox&page=4#one", "?page=4#/filter?sort=date",
                     "?next=https%3A%2F%2Fbooks.invalid%2Fa", "?code=abcdefghijklmnopqrstuvwxyz0123456789ABCDEF"]
        var kept = 0, distinct = Set<String>()
        for route in cases {
            page.area.setAccessibilityURL(URL(string: base + route))
            let record = try observe()
            guard let row = record.events.first(where: { $0.kind == "local.interface_snapshot" }),
                  let url = row.body["window"]?["url"]?.text else { throw Failed(label: "missing safe page") }
            if url == base + route && row.text?.contains(url) == true { kept += 1 }
            distinct.insert(url)
        }
        print("NAVIGATION ordinary=\(cases.count) exact=\(kept) distinguishable=\(distinct.count)")
        try check("ordinary coordinates keep their encoding in both window and tree", kept == cases.count)
        for raw in ["?page=3&token=MASK", "?id=%31&id=%32#access_token=MASK", "#/items?token=MASK&sort=asc"] {
            let clean = raw.replacingOccurrences(of: "MASK", with: "[REDACTED_SECRET]")
            let unsafe = base + raw.replacingOccurrences(of: "MASK", with: marker)
            page.area.setAccessibilityURL(URL(string: unsafe))
            page.first.setAccessibilityURL(URL(string: unsafe))
            let sample = try observe()
            let row = sample.events.first { $0.kind == "local.interface_snapshot" }
            let leaked = try sample.contains(marker)
            try check("only the credential leaves the address of both page and link \(clean)",
                      !leaked && row?.body["window"]?["url"] == .string(base + clean) &&
                      row?.text?.components(separatedBy: base + clean).count == 3)
        }
        let protected = base + "?token=" + marker
        let unsafe = "https://person:" + marker + "@" + host + "/example"
        page.area.setAccessibilityURL(URL(string: protected))
        page.first.setAccessibilityURL(URL(string: unsafe))
        page.first.setAccessibilityTitle(unsafe)
        page.first.setAccessibilityHelp("Open " + unsafe)
        fixture.text.string = protected
        let echoed = try observe()
        let echoedSecret = try echoed.contains(marker)
        try check("a repeated address in labels, help and controls cannot bypass URL protection",
                  !echoedSecret && echoed.events.count == 4)
        app.fixtureFocus = fixture.text
        fixture.text.setSelectedRange(NSRange(location: 0, length: 0))
        let selected = Sink(), selection = local(selected)
        try selection.start(at: epoch)
        try selection.captureOwnAX(window: window, at: epoch)
        fixture.text.setSelectedRange((protected as NSString).range(of: marker))
        try selection.captureOwnAX(window: window, at: epoch)
        try selection.stop(at: epoch)
        let selectedSecret = try selected.contains(marker)
        let change = selected.events.first { $0.kind == "selection.changed" }?.body["selection"]
        try check("a selection inside a protected URL retains range but never echoes the credential",
                  !selectedSecret && change?["selectedRange"]?["length"] == .int(Int64(marker.utf16.count)) &&
                  change?["selectedText"] == .string("[REDACTED_SECRET]"))
        app.fixtureFocus = fixture.button.cell
        page.first.setAccessibilityTitle("Details")
        page.first.setAccessibilityHelp(nil)
        fixture.text.string = "Body"
        page.show(0)
        let stale = page.area
        fixture.text.onRead = { page.scroll.setAccessibilityChildren([]) }
        let torn = try observe(permitted)
        fixture.text.onRead = nil
        page.scroll.setAccessibilityChildren([stale])
        try check("a detached page with a still-live AX handle no longer authorizes the frame", withheld(torn))
        var observed = 0
        let transient = try observe(permitted) { names, values in
            var slots = values
            if names.contains(kAXValueAttribute), let u = names.firstIndex(of: kAXURLAttribute),
               let r = names.firstIndex(of: kAXRoleAttribute), values[r] as? String == "AXWebArea" {
                observed += 1
                slots[u] = URL(string: safe)! as NSURL
            }
            return slots
        }
        try check("a different web address only in the content batch vetoes the action",
                  observed == 1 && withheld(transient))
        var batches = 0, split = 0
        let joined = try observe(permitted) { names, values in
            if let r = names.firstIndex(of: kAXRoleAttribute), values[r] as? String == "AXLink" {
                if names.contains(kAXURLAttribute) && names.contains(kAXTitleAttribute) { batches += 1 }
                else if names.contains(kAXURLAttribute) || names.contains(kAXTitleAttribute) { split += 1 }
            }
            return values
        }
        try check("each link label and address share a single AX content request",
                  batches == 2 && split == 0 && joined.events.count == 4)
    }
}

/// Spec: capture.md 记哪些窗口
/// Mechanism: how many times a window is looked at again after an action.
@MainActor
func replacementChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, page = Page(window)
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil }
        func wait(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
        let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                          allowedWebsiteHosts: ["books.invalid"])
        let rows = try storedEvents { store in
            let session = CaptureSession(configuration: config, sink: store,
                                         source: .inProcess(bundleIdentifier: bundle) {
                CapturePermissions(accessibilityTrusted: true, secureInput: false)
            })
            var reads = 0
            session.ownAXBatch = { names, values in
                if names.contains(kAXHelpAttribute) { reads += 1 }
                return values
            }
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            try click(session, window)
            // Same objects, count, title, URL and focus throughout the load.
            for i in 0..<9 { page.lines[i].setAccessibilityValue("Loaded-\(i)-end") }
            wait(2.25)
            for i in 9..<18 { page.lines[i].setAccessibilityValue("Loaded-\(i)-end") }
            page.lines[17].setAccessibilityHelp("TailHint")
            wait(2.25)
            let before = reads
            print("REPLACE beforeNextAction=\(session.status.eventCount) batches=\(reads)")
            try check("equal-size waves persist twice without a second action", session.status.eventCount == 5)
            wait(2.1)
            try check("there is no third follow-up", before == reads)
            // Revert part of each wave. The next diff must work with or
            // without the two local full frames.
            for i in [0, 17] { page.lines[i].setAccessibilityValue("Article0-\(i)-end") }
            page.lines[17].setAccessibilityHelp(nil)
            try click(session, window)
            try session.stop()
            return Date()
        }.flatMap(\.events)
        try checkReplay("equal-size replacement keeps both versions and exact Help in both replay paths",
                        data: rows, script: #"""
        import sys,json
        sys.path.insert(0,sys.argv[1])
        from ax_decode import Replay
        rows=json.load(sys.stdin)[1:-1]
        assert [r['kind'] for r in rows]==['local.interface_snapshot','mouse.click']+['local.interface_snapshot']*2+['mouse.click']
        for local in [True, False]:
            replay=Replay()
            for i,r in enumerate(rows):
                if not local and i in [2,3]: continue
                text=[n.body for n in replay.feed((r['app']['processIdentifier'],r['window']['windowID']),r['ax']).values()]
                assert sum('TailHint' in x for x in text)==(i==3)
                if i==3: assert any('Loaded-17-end' in x and 'TailHint' in x for x in text)
                for k in range(18):
                    loaded = i==3 or (i==2 and k<9) or (i==4 and 0<k<17)
                    assert sum(f'Loaded-{k}-end' in x for x in text)==loaded
                    assert sum(f'Article0-{k}-end' in x for x in text)==(not loaded)
        """#)

        // The two sessions see the same replacements. Only one has an
        // exclusion that becomes relevant on the second read.
        page.show(0)
        let restricted = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                              excludedWindowTitlePatterns: ["^Late heading$"],
                                              allowedWebsiteHosts: ["books.invalid"])
        var sessions = [(CaptureSession, Sink)]()
        for settings in [config, restricted] {
            let sink = Sink()
            let session = CaptureSession(configuration: settings, sink: sink, source: .inProcess(bundleIdentifier: bundle) {
                CapturePermissions(accessibilityTrusted: true, secureInput: false)
            })
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            try click(session, window)
            sessions.append((session, sink))
        }
        page.lines[2].setAccessibilityHelp("First revision")
        wait(2.2)
        page.area.setAccessibilityLabel("Late heading")
        page.lines[2].setAccessibilityHelp("Second revision")
        wait(2.2)
        for (i, pair) in sessions.enumerated() {
            let revisions = pair.1.events.dropFirst(2).filter { $0.kind == "local.interface_snapshot" }
            try check("second equal-size Help review respects the current page exclusion (\(i))",
                      revisions.count == (i == 0 ? 2 : 1) && revisions.first?.text?.contains("First revision") == true &&
                      revisions.last?.text?.contains("Second revision") == (i == 0))
            try pair.0.stop()
        }
        page.show(0)
        page.area.setAccessibilityLabel("Offline gallery")
        let sink = Sink()
        let quiet = CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: bundle) {
            CapturePermissions(accessibilityTrusted: true, secureInput: false)
        })
        try quiet.start(pollingInterval: nil)
        try quiet.captureOwnAX(window: window)
        try click(quiet, window)
        page.lines[2].setAccessibilityHelp("One revision")
        wait(4.5)
        try check("an unchanged last review does not duplicate a local frame",
                  sink.events.dropFirst(2).filter { $0.kind == "local.interface_snapshot" }.count == 1 &&
                  sink.last?.text?.contains("One revision") == true)
        try quiet.stop()
    }
}

/// Spec: capture.md 记录项
@MainActor
func headingChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, page = Page(window)
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil }
        for mode in ["page only", "both", "outer only", "unrelated start", "private", "excluded", "other URL"] {
            page.show(0)
            window.title = mode == "unrelated start" ? "Other" : "Initial"
            page.area.setAccessibilityTitle("Initial")
            let sink = Sink()
            let session = local(sink, excluded: ["^Restricted"], permissions: {
                CapturePermissions(accessibilityTrusted: true, secureInput: false)
            })
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            try click(session, window)
            let before = fixture.text.reads
            let title = mode == "private" ? "Private Browsing" : mode == "excluded" ? "Restricted" : "Revised"
            if mode != "page only" { window.title = title }
            if mode != "outer only" { page.area.setAccessibilityTitle(title) }
            if mode == "other URL" { page.area.setAccessibilityURL(URL(string: page.routes[1])) }
            RunLoop.main.run(until: Date().addingTimeInterval(2.25))
            try session.stop()
            let updates = sink.events.dropFirst(2).filter { $0.kind == "local.interface_snapshot" }
            let allowed = mode == "both" || mode == "page only"
            print("HEADING \(mode) supplements=\(updates.count) reads=\(fixture.text.reads - before)")
            try check("late heading \(mode) preserves the click's own title",
                      sink.events.filter { $0.kind == "mouse.click" }.map { $0.body["window"]?["title"] } ==
                        [.string(mode == "unrelated start" ? "Other" : "Initial")])
            try check("late heading \(mode) requires matching application, page, URL and title evidence",
                      allowed ? updates.count == 1 && updates.first?.text?.contains("Revised") == true &&
                          updates.first?.body["window"]?["title"] == .string(window.title) :
                          updates.isEmpty && fixture.text.reads == before)
        }
    }
}

/// Spec: capture.md 记哪些窗口, 共同字段
@MainActor
func navigationChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { fixture in
        let window = fixture.window, page = Page(window)
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil }
        // The production mouse callback timestamps its observations. A new
        // UTC segment would correctly require a full tree for the last click.
        let now = Date(), next = try SegmentStore.segmentTime(for: now).start + 600
        let edge = Date(timeIntervalSince1970: Double(next))
        if edge.timeIntervalSince(now) < 8 { RunLoop.main.run(until: edge.addingTimeInterval(0.1)) }
        let events = try storedEvents { store in
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
            let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle) {
                CapturePermissions(accessibilityTrusted: true, secureInput: false)
            })
            var reads = 0
            session.ownAXBatch = { names, slots in
                if names.contains(kAXHelpAttribute) { reads += 1 }
                return slots
            }
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            try click(session, window)
            let prior = reads
            page.show(1)
            RunLoop.main.run(until: Date().addingTimeInterval(2.2))
            try check("a different query in the same window cancels delayed content reads",
                      prior > 0 && reads == prior && session.status.eventCount == 3)
            try click(session, window)
            page.show(2)
            RunLoop.main.run(until: Date().addingTimeInterval(2.2))
            try check("a later observation of changed links has its own time and event", session.status.eventCount == 5)
            try click(session, window)
            // A late DOM change can also revert before the next action.
            page.show(1)
            RunLoop.main.run(until: Date().addingTimeInterval(2.2))
            page.show(2)
            try click(session, window)
            let count = session.status.eventCount
            page.host.removeFromSuperview()
            let replacement = Page(window)
            replacement.show(2)
            replacement.lines[0].setAccessibilityValue("Different document at the same address")
            let beforeReload = reads
            RunLoop.main.run(until: Date().addingTimeInterval(2.2))
            try check("a new AX document at the same URL cannot inherit the earlier click's delayed read",
                      reads == beforeReload && session.status.eventCount == count)
            try session.stop()
            return Date()
        }.flatMap(\.events)
        let updates = events.filter { $0["kind"] as? String == "mouse.click" }.suffix(2)
            .compactMap { $0["ax"] as? [String: String] }
        print("NAVIGATION afterSupplement=\(updates.compactMap { $0["mode"] })")
        try check("both retained and reverted link-only swaps use two existing slots",
                  updates.count == 2 && updates.allSatisfy { $0["mode"] == "diffFromPrevious" &&
                      $0["text"]?.split(separator: "\n").filter { $0.first == "~" }.count == 2 })
        try checkReplay("with or without local snapshots replay reaches the exact same action pages",
                        data: events, script: #"""
        import sys,json
        sys.path.insert(0,sys.argv[1])
        from ax_decode import Replay
        rows=json.load(sys.stdin)[1:-1]
        assert [e['kind'] for e in rows]==['local.interface_snapshot','mouse.click','mouse.click']+['local.interface_snapshot','mouse.click']*2
        for local in (True,False):
            replay=Replay()
            for i,e in enumerate(rows):
                if not local and e['kind'].startswith('local.'):continue
                nodes=replay.feed((e['app']['processIdentifier'],e['window']['windowID']),e['ax'])
                text='\n'.join(n.body for n in nodes.values())
                assert e['window']['url'] in text and ('Article0-' if i<2 else 'Article1-') in text
                assert (text.index('links.invalid/one') < text.index('links.invalid/two')) == (i in (0,1,2,5))
        """#)
    }
    try withHiddenWindow(app) { fixture in
        app.fixtureFocus = fixture.button.cell
        app.fixtureHit = fixture.button.cell
        defer { app.fixtureHit = nil }
        let window = fixture.window, page = Page(window)
        for state in ["published", "private", "excluded", "no address"] {
            let address = state != "no address"
            page.show(0)
            page.area.setAccessibilityLabel("Loading")
            if !address { page.area.setAccessibilityURL(nil) }
            let sink = Sink()
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true,
                                              excludedWindowTitlePatterns: ["^Blocked"],
                                              allowedWebsiteHosts: address ? ["books.invalid"] : nil)
            let session = CaptureSession(configuration: config, sink: sink, source: .inProcess(bundleIdentifier: bundle) {
                CapturePermissions(accessibilityTrusted: true, secureInput: false)
            })
            try session.start(pollingInterval: nil)
            try session.captureOwnAX(window: window)
            try click(session, window)
            let before = fixture.text.reads
            let title = state == "private" ? "Private Browsing" : state == "excluded" ? "Blocked" : "Published"
            page.area.setAccessibilityLabel(title)
            page.lines[0].setAccessibilityValue("JustLoaded")
            RunLoop.main.run(until: Date().addingTimeInterval(2.2))
            try session.stop()
            let later = sink.events.dropFirst(2).filter { $0.kind == "local.interface_snapshot" }
            let preserved = later.count == 1 && later[0].text?.contains("Published") == true &&
                later[0].text?.contains("JustLoaded") == true && later[0].body["window"]?["url"] == .string(page.routes[0])
            let beforeRows = sink.events.prefix(3)
            try check("late page label \(state) requires the same verified document and a new public title",
                      beforeRows.map(\.kind) == ["session.started", "local.interface_snapshot", "mouse.click"] &&
                      beforeRows[1].text?.contains("Loading") == true && beforeRows[2].text?.contains("JustLoaded") == false &&
                      (state == "published" ? preserved : later.isEmpty && fixture.text.reads == before))
        }
    }
}
