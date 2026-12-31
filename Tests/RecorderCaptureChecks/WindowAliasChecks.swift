import AppKit
import ApplicationServices
import Carbon.HIToolbox
import RecorderCapture
import RecorderStore

/// Two different AX references to the same hidden NSWindow. The focus
/// query alone is substituted. Owner links, bounds, hit and WindowServer
/// number are read from this process, never another application.
/// Spec: capture.md 记录项
/// Mechanism: matching a window with its number.
@MainActor
func windowAliasChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { item in
        let window = item.window, sibling = Fixture("Another window", deferCreation: false)
        func spin(_ t: Double = 0.08) { RunLoop.main.run(until: Date().addingTimeInterval(t)) }
        window.setFrameOrigin(NSPoint(x: 140, y: 180))
        sibling.window.setFrame(NSRect(x: 160, y: 240, width: 120, height: 80), display: false)
        app.fixtureWindow = window
        app.fixtureFocus = window
        app.setAccessibilityWindows([window, sibling.window])
        spin(0.15)
        defer { app.fixtureHit = nil; app.fixtureAXActive = false }
        guard let number = CGWindowID(exactly: window.windowNumber), number != 0,
              let other = CGWindowID(exactly: sibling.window.windowNumber), other != 0, other != number
        else { throw Failed(label: "missing hidden WindowServer IDs") }
        let hit = try ownElement(kAXFocusedWindowAttribute)
        let rect = try ownWindowBounds()
        let point = CGPoint(x: rect.midX, y: rect.minY + 5)
        let alias = NSAccessibilityElement()
        alias.setAccessibilityRole(.window)
        alias.setAccessibilitySubrole(.standardWindow)
        alias.setAccessibilityParent(app)
        alias.setAccessibilityWindow(window)
        alias.setAccessibilityTopLevelUIElement(window)
        alias.setAccessibilityTitle(window.title)
        alias.setAccessibilityFrame(window.frame)
        app.fixtureFocus = alias
        let alternate = try ownElement(kAXFocusedUIElementAttribute)
        var owner: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(alternate, kAXWindowAttribute as CFString, &owner)
        try check("distinct AX objects and one physical owner",
                  !CFEqual(hit, alternate) && result == .success && owner.map { CFEqual($0, hit) } == true)
        guard let descriptions = ownWindowDescriptions([number, other]) else { throw Failed(label: "no CG inventory") }
        try check("unique real hidden window matches the AX geometry",
                  matchingWindowNumber(pid: getpid(), bounds: rect, windows: descriptions) == number)
        app.fixtureWindow = sibling.window
        let small = try ownWindowBounds()
        let overlapPoint = CGPoint(x: small.midX, y: small.midY)
        try check("two intersecting windows independently correspond to distinct Quartz IDs",
                  rect.contains(overlapPoint) && small.width < rect.width && small.height < rect.height &&
                  matchingWindowNumber(pid: getpid(), bounds: small, windows: descriptions) == other)
        for mode in ["overlap", "overlap private", "overlap excluded", "overlap secure", "overlap wrong focus",
                     "overlap different up", "overlap wrong number", "overlap changes", "overlap excluded site",
                     "other window", "other key hit focus", "other key private hit", "other key secure hit",
                     "other key wrong pointer", "other key other up", "other key excluded hit",
                     "alias", "alias itself", "ordinary", "unlinked", "wrong point", "ambiguous",
                     "stale title", "changed geometry", "secure sibling", "foreign focus", "revoked", "secure input",
                     "foreign descriptor", "also listed", "missing inventory", "changes during read", "private"] {
            let secure = NSSecureTextField(frame: item.button.frame)
            let different = mode.hasPrefix("other ")
            let overlay = mode.hasPrefix("overlap")
            let page = mode == "overlap excluded site" ? Page(window) : nil
            defer { secure.removeFromSuperview(); page?.host.removeFromSuperview() }
            var allow = true, protected = false
            app.fixtureWindow = window
            app.fixtureFocus = window
            app.fixtureAXActive = false
            app.fixtureHit = overlay ? sibling.window : window
            alias.setAccessibilityTitle(mode == "stale title" ? "Private Browsing" : window.title)
            alias.setAccessibilityFrame(mode == "changed geometry" ? sibling.window.frame : window.frame)
            alias.setAccessibilityWindow(mode == "unlinked" ? sibling.window : window)
            alias.setAccessibilityTopLevelUIElement(mode == "unlinked" ? sibling.window : window)
            item.text.string = "OnlyBravo"
            sibling.text.string = "NeverBorrow"
            let oldTitle = window.title
            defer { window.title = oldTitle; item.text.onRead = nil }
            if mode == "private" {
                window.title = "Private Browsing"
                alias.setAccessibilityTitle(window.title)
            }
            let rows = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: [bundle], recordContent: true,
                                                  recordActions: true, excludedWindowTitlePatterns: ["^Excluded"], recordKeyboard: true,
                                                  allowedWebsiteHosts: page == nil ? nil : ["other.invalid"])
                let session = CaptureSession(configuration: config, sink: store,
                    source: .inProcess(bundleIdentifier: bundle) {
                        CapturePermissions(accessibilityTrusted: allow, secureInput: protected, inputMonitoring: true)
                    })
                session.ownWindowGeometry = (nil, {
                    if mode == "missing inventory" { return nil }
                    return mode == "ambiguous" ? descriptions.addingObjects(from: descriptions as! [Any]) as NSArray : descriptions
                })
                if mode == "foreign descriptor" {
                    session.ownRenderer = { $0 == alternate ? (getpid() + 1, true) : nil }
                }
                session.ownAXBatch = { names, values in
                    var fields = values
                    if mode == "also listed", let i = names.firstIndex(of: kAXWindowsAttribute) {
                        fields[i] = [hit, alternate] as NSArray
                    }
                    if !different && !overlay, names.contains(kAXFocusedUIElementAttribute),
                       let i = names.firstIndex(of: kAXFocusedWindowAttribute) { fields[i] = alternate }
                    return fields
                }
                try session.start(pollingInterval: nil)
                app.fixtureWindow = nil
                app.fixtureFocus = nil
                let tap = try session.watchOwnMouse(window: window)
                func event(_ type: CGEventType) throws -> CGEvent {
                    let value = try mouseValue(type, at: mode == "wrong point" ? .zero : overlay ? overlapPoint : point)
                    value.setIntegerValueField(.mouseEventNumber, value: type == .leftMouseDown || mode == "ordinary" ? 71 : 72)
                    value.setIntegerValueField(.mouseEventWindowUnderMousePointer,
                                               value: mode == "overlap wrong number" ? 4_000_000_000 :
                                                 Int64(mode == "other key wrong pointer" ? other : number))
                    return value
                }
                tap.event(.leftMouseDown, try event(.leftMouseDown))
                spin(0.04)
                app.fixtureAXActive = true
                app.fixtureWindow = different ? sibling.window : window
                if mode == "alias itself" { app.fixtureFocus = alias }
                else if mode == "foreign focus" || (different && mode != "other key hit focus") { app.fixtureFocus = sibling.button.cell }
                else { app.fixtureFocus = item.button.cell }
                if mode == "secure sibling" || mode == "other key secure hit" { window.contentView?.addSubview(secure) }
                if mode == "other key private hit" { window.title = "Private Browsing" }
                if mode == "other key excluded hit" { window.title = "Excluded" }
                if mode == "other key other up" { app.fixtureHit = sibling.window }
                if mode == "overlap wrong focus" { app.fixtureFocus = sibling.button.cell }
                if mode == "overlap different up" { app.fixtureHit = window }
                if mode == "overlap private" { window.title = "Private Browsing" }
                if mode == "overlap excluded" { window.title = "Excluded" }
                if mode == "overlap secure" { window.contentView?.addSubview(secure) }
                if mode == "overlap changes" { item.text.onRead = { app.fixtureWindow = sibling.window } }
                if mode == "revoked" { allow = false }
                if mode == "secure input" { protected = true }
                if mode == "changes during read" {
                    item.text.onRead = { alias.setAccessibilityFrame(sibling.window.frame) }
                }
                let command = try? session.ownKeyboard()
                try check("\(mode) provisional route requires an allowed press", (command != nil) == (mode != "private"))
                tap.event(.leftMouseUp, try event(.leftMouseUp))
                try command?(.keyDown, commandValue(kVK_Tab))
                spin(0.16)
                if mode == "overlap" || mode == "overlap different up" {
                    item.text.string = "OnlyDelta"
                    try command?(.keyDown, commandValue(kVK_Tab))
                    spin(0.12)
                }
                print("WINDOW \(mode) \(session.mouseRegistration.summary)")
                try session.stop()
                return Date()
            }.flatMap(\.events)
            let actual = rows.filter { $0["window"] != nil }
            let kinds = actual.compactMap { $0["kind"] as? String }
            print("ROUTE \(mode) actions=\(kinds)")
            if mode == "overlap" || mode == "overlap different up" {
                let pages = actual.map { ($0["ax"] as? [String: Any])?["text"] as? String ?? "" }
                try check("pointer and focus agree on the receiver despite the smaller AX hit",
                          kinds == ["mouse.click", "keyboard.shortcut", "keyboard.shortcut"] &&
                          actual.allSatisfy { ($0["window"] as? [String: Any])?["windowID"] as? Int == Int(number) } &&
                          (actual[0]["mouse"] as? [String: Any])?["target"] == nil &&
                          pages[0].contains("OnlyBravo") && pages[1].contains("OnlyBravo") &&
                          pages[2].contains("OnlyDelta") && !pages.joined().contains("NeverBorrow"))
            } else if mode == "other window" || mode == "other key hit focus" {
                let text = (actual.first?["ax"] as? [String: Any])?["text"] as? String
                try check("\(mode) independent pointer preserves click and B, never borrows focus for Tab",
                          kinds == ["mouse.click"] && text?.contains("OnlyBravo") == true &&
                          text?.contains("NeverBorrow") == false &&
                          (actual.first?["window"] as? [String: Any])?["windowID"] as? Int == Int(number))
            } else if mode == "alias" || mode == "alias itself" {
                try check("\(mode) verifies both descriptions before click and held Tab",
                          kinds == ["mouse.click", "keyboard.shortcut"] &&
                          actual.allSatisfy { row in
                              (row["window"] as? [String: Any])?["windowID"] as? Int == Int(number) &&
                              ((row["ax"] as? [String: Any])?["text"] as? String)?.contains("OnlyBravo") == true
                          })
            } else {
                try check("\(mode) cannot authorize the old route", actual.isEmpty)
            }
        }
    }
}
