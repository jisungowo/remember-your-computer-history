import AppKit
import ApplicationServices
import RecorderCapture
import RecorderStore

/// A real button and hidden menu accessibility nodes. The application bar
/// is a second root, independent of any transient window popup.
/// Spec: capture.md 窗口里记多少
/// Mechanism: one batch per tree, and the menu bar as a root of its own.
@MainActor
func controlStateChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let window = item.window
        let process = ProcessInfo.processInfo.processName
        let actual = Sink(), config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true)
        let native = CaptureSession(configuration: config, sink: actual,
                                    source: .inProcess(bundleIdentifier: bundle, name: process))
        try native.start(at: epoch, pollingInterval: nil)
        try native.captureOwnAX(window: window, at: epoch)
        let present = actual.last?.text?.hasSuffix(" " + process) == true
        print("NATIVE BAR unmodified AppKit application item=\(present)")
        try native.stop(at: epoch)
        let popup = NSView(frame: NSRect(x: 150, y: 90, width: 80, height: 50))
        popup.setAccessibilityElement(true)
        popup.setAccessibilityRole(.menu)
        func child(_ role: NSAccessibility.Role, named: String, parent: AnyObject) -> NSAccessibilityElement {
            let e = NSAccessibilityElement()
            e.setAccessibilityElement(true)
            e.setAccessibilityRole(role)
            e.setAccessibilityTitle(named)
            e.setAccessibilityParent(parent)
            return e
        }
        let choice = child(.menuItem, named: "Popup option", parent: popup)
        choice.setAccessibilityWindow(window)
        popup.setAccessibilityChildren([choice])
        window.contentView?.addSubview(popup)
        let name = "Study App"
        let original = app.accessibilityMenuBar()
        let bar = child(.menuBar, named: "bar-marker", parent: app)
        let entry = child(.menuBarItem, named: name, parent: bar)
        let other = child(.menuBarItem, named: "unrelated-marker", parent: bar)
        let nested = child(.menuItem, named: "nested-marker", parent: entry)
        entry.setAccessibilityChildren([nested])
        bar.setAccessibilityChildren([other, entry])
        app.setAccessibilityMenuBar(bar)
        defer { app.setAccessibilityMenuBar(original) }
        var replay = [[String: Any]]()
        for own in [true, false] {
            let sink = Sink()
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
            let session = CaptureSession(configuration: config, sink: sink,
                                         source: .inProcess(bundleIdentifier: bundle, name: name))
            var menus = 0, states = 0
            session.ownAXBatch = { names, slots in
                if names.contains(kAXMenuBarAttribute) { menus += 1 }
                if names.contains(kAXEnabledAttribute), names.contains(kAXChildrenAttribute),
                   let role = slots.first as? String, [kAXButtonRole, kAXMenuItemRole].contains(role) { states += 1 }
                return slots
            }
            @MainActor func sample(_ action: CaptureAction? = nil) throws {
                if own { try session.captureOwnAX(window: window, action: action, at: epoch) }
                else { try session.capture(window: window, target: item.text, action: action, at: epoch) }
            }
            try session.start(at: epoch, pollingInterval: nil)
            for (index, disabled) in [true, false, true].enumerated() {
                item.button.isEnabled = !disabled
                choice.setAccessibilityEnabled(!disabled)
                try sample(index == 0 ? nil : .click())
            }
            let frames = sink.events.filter { $0.mode != nil }
            let flags = frames.map { ($0.text ?? "").components(separatedBy: "(disabled)").count - 1 }
            let barRole = NSAccessibility.Role.menuBar.description(with: nil) ?? "menu bar"
            let lines = frames.first?.text?.components(separatedBy: "\n") ?? []
            let hasBar = lines.count >= 2 && lines[lines.count - 2].hasSuffix(" " + barRole) &&
                !lines[lines.count - 2].hasPrefix("\t") && lines.last?.hasPrefix("\t") == true &&
                lines.last?.hasSuffix(" " + name) == true
            print("CONTROLS ownAX=\(own) disabled=\(flags) bar=\(hasBar) barQueries=\(menus) stateBatches=\(states)")
            try check("button and menu item follow disabled, enabled, disabled on both AX paths", flags == [2, 0, 2])
            try check("the verified application menu sits outside the window root", hasBar)
            let leak = try sink.contains("-marker")
            try check("bar label, other entries and nested items are absent", !leak)
            try check("state changes do not add fields to event targets", frames.dropFirst().allSatisfy {
                $0.body["mouse"]?["target"]?["enabled"] == nil && $0.body["mouse"]?["target"]?["disabled"] == nil
            })
            if own {
                try check("control state shares the structure batch and the bar is read once per tree",
                          states == 6 && menus == 3)
                replay = frames.map(\.json)
            }
            try sample()
            item.text.setSelectedRange(NSRange(location: 0, length: 2))
            try sample()
            try check("idle and selection-only samples skip bar and button content",
                      sink.last?.kind == "selection.changed" && (!own || (states == 6 && menus == 3)))
            try session.stop(at: epoch)
            item.text.setSelectedRange(NSRange(location: 0, length: 0))
        }
        try checkReplay("independent replay recovers both actual states and the separate bar", data: replay, script: #"""
        import json, sys
        sys.path.insert(0, sys.argv[1])
        from ax_decode import Replay
        events, replay = json.load(sys.stdin), Replay()
        assert [e['ax']['mode'] for e in events] == ['fullTree','fullTree','diffFromPrevious']
        for i, e in enumerate(events):
            state = replay.feed((e['app']['processIdentifier'], e['window']['windowID']), e['ax'])
            for label in ['Test button', 'Popup option']:
                hits = [n for n in state.values() if label in n.body]
                assert len(hits) == 1 and ('(disabled)' in hits[0].body) == (i != 1)
            assert state[len(state)-2].depth == 0 and state[len(state)-1].depth == 1
            assert state[len(state)-1].body == 'Study App'
        """#)
        for scenario in ["metadata", "no bar", "unmatched", "unknown state", "private", "revoked", "secure input"] {
            let sink = Sink()
            let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: scenario != "metadata")
            var access = CapturePermissions(accessibilityTrusted: true, secureInput: false)
            let session = CaptureSession(configuration: config, sink: sink,
                source: .inProcess(bundleIdentifier: bundle, name: name, permissionProvider: { access }))
            var reads = 0
            window.title = scenario == "private" ? "Private Browsing" : "Study"
            entry.setAccessibilityTitle(scenario == "unmatched" ? "No match" : name)
            session.ownAXBatch = { names, slots in
                var result = slots
                if scenario == "unknown state", let i = names.firstIndex(of: kAXEnabledAttribute),
                   names.contains(kAXChildrenAttribute) {
                    // Numeric zero and absent values are not explicit AX false.
                    result[i] = slots.first as? String == kAXButtonRole ? NSNumber(value: Int(0)) : NSNull()
                }
                if let i = names.firstIndex(of: kAXMenuBarAttribute) {
                    reads += 1
                    switch scenario {
                    case "no bar": result[i] = NSNull()
                    case "revoked": access = CapturePermissions(accessibilityTrusted: false, secureInput: false)
                    case "secure input": access = CapturePermissions(accessibilityTrusted: true, secureInput: true)
                    default: break
                    }
                }
                return result
            }
            try session.start(at: epoch, pollingInterval: nil)
            try session.captureOwnAX(window: window, at: epoch)
            let tree = sink.events.first { $0.kind == "local.interface_snapshot" }?.text
            let allowed = !["private", "revoked", "secure input"].contains(scenario)
            try check("optional bar cannot bypass protection or cancel a valid window on \(scenario)",
                      (tree != nil) == allowed && reads == (["metadata", "private"].contains(scenario) ? 0 : 1))
            if let tree {
                if scenario == "unknown state" {
                    try check("missing or non-boolean state contributes neither enabled nor disabled IDs",
                              sink.last?.body["localAXNodes"]?["enabled"] == nil &&
                              sink.last?.body["localAXNodes"]?["disabled"] == nil)
                }
                try check("only observed bar membership and explicit boolean state on \(scenario)",
                          tree.contains(name) == (scenario == "unknown state") &&
                          tree.contains("(disabled)") == (scenario != "unknown state") &&
                          tree.contains("Test button") == (scenario != "metadata"))
            }
            try session.stop(at: epoch)
        }
    }
    try typedFrameChecks(app)
}

/// Spec: capture.md 窗口里记多少
/// Mechanism: one structural read per control.
@MainActor
private func typedFrameChecks(_ app: FixtureApplication) throws {
    try withHiddenWindow(app) { item in
        let control = item.button, window = item.window
        let refresh = NSButton(title: "Refresh", target: nil, action: nil)
        refresh.frame = NSRect(x: 220, y: 105, width: 92, height: 24)
        window.contentView?.addSubview(refresh)
        let checkbox = NSButton(checkboxWithTitle: "Notify", target: nil, action: nil)
        checkbox.frame = NSRect(x: 120, y: 105, width: 98, height: 24)
        window.contentView?.addSubview(checkbox)
        app.fixtureFocus = refresh.cell
        for system in [true, false] {
            let video = NSView(frame: NSRect(x: 0, y: 144, width: 140, height: 50))
            video.setAccessibilityElement(true)
            video.setAccessibilityRole(.group)
            video.setAccessibilityTitle("Shared panel")
            window.contentView?.addSubview(video)
            if item.text.superview == nil { window.contentView?.addSubview(item.text, positioned: .below, relativeTo: control) }
            var videoReads = 0, states = 0, flags = [Bool]()
            let records = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true, recordActions: true)
                let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle))
                session.ownAXBatch = { names, values in
                    if let i = names.firstIndex(of: kAXSubroleAttribute), names.contains(kAXChildrenAttribute),
                       values[i] as? String == "AXVideo" { videoReads += 1 }
                    if names.contains(kAXEnabledAttribute), names.contains(kAXChildrenAttribute),
                       values.first as? String == kAXButtonRole { states += 1 }
                    if let i = names.firstIndex(of: kAXEnabledAttribute), names.contains(kAXChildrenAttribute),
                       values.first as? String == kAXCheckBoxRole, let flag = values[i] as? Bool { flags.append(flag) }
                    return values
                }
                try session.start(at: epoch, pollingInterval: nil)
                for i in 0..<4 {
                    control.title = i == 1 ? "(disabled) Approve" : "Approve"
                    control.isEnabled = i == 1
                    checkbox.isEnabled = i != 1
                    checkbox.state = i == 3 ? .on : .off
                    video.setAccessibilitySubrole(i == 1 ? nil : .init(rawValue: "AXVideo"))
                    if i == 2 { item.text.removeFromSuperview() }
                    if i == 3 { video.removeFromSuperview() }
                    let action: CaptureAction? = i == 0 ? nil : .click()
                    if system { try session.captureOwnAX(window: window, action: action, at: epoch) }
                    else { try session.capture(window: window, target: refresh, action: action, at: epoch) }
                }
                try session.stop(at: epoch)
                return epoch
            }.flatMap(\.events)
            let frames = records.filter { $0["ax"] != nil }
            let marked = frames.filter { $0["localAXNodes"] != nil }.count
            print("TRAITS system=\(system) frames=\(frames.count) typed=\(marked) buttonReads=\(states) videoReads=\(videoReads)")
            try check("one structural read per known control and video, no extra AX pass",
                      system ? (states == 8 && videoReads == 2) : (states == 0 && videoReads == 0))
            try check("actual state and subtype survive even when interface prose is unchanged", frames.count == 4 && marked == 4)
            let disabled = frames.filter { row in
                guard let ax = row["ax"] as? [String: String], let text = ax["text"] else { return false }
                return text.split(separator: "\n").contains { $0.contains("Notify") && $0.contains("(disabled)") }
            }.count
            print("CHECKBOX system=\(system) enabled=\(flags) disabledRows=\(disabled)")
            try check("a disabled but still unchecked checkbox is preserved in AX text",
                      (!system || flags == [true, false, true, true]) && disabled == 1)
            try checkReplay("typed slots reference the current replay, including reindexing and removal", data: frames, script: #"""
            import json,sys
            sys.path.insert(0,sys.argv[1])
            from ax_decode import Replay
            replay=Replay()
            for i,r in enumerate(json.load(sys.stdin)):
                ax=r['ax']
                assert set(ax)=={'mode','text'}
                nodes=replay.feed((r['app']['processIdentifier'],r['window']['windowID']),ax)
                def find(label): return [k for k,v in nodes.items() if label in v.body]
                [a]=find('(disabled) Approve')
                [b]=find('Refresh')
                [c]=find('Notify')
                if i==0: first=nodes[a].body
                if i==1: assert nodes[a].body==first
                assert ('(disabled)' in nodes[c].body)==(i==1)
                assert 'Value: '+str(int(i==3)) in nodes[c].body
                m=find('Shared panel')
                assert len(m)==(i!=3)
                flags=r['localAXNodes']
                assert set(flags.get('enabled',[])) & {a,b,c}==({a,b} if i==1 else {b,c})
                assert flags.get('disabled',[])==([c] if i==1 else [a])
                assert flags.get('AXVideo',[])==(m if i in (0,2) else [])
                if i: assert r['mouse']['target']['title']=='Refresh' and 'enabled' not in r['mouse']['target']
            """#)
        }
    }
}
