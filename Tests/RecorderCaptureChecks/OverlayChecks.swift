import AppKit
import ApplicationServices
import Foundation
import RecorderCapture
import RecorderStore

private let zone = "org.example.test.DropFixture"

/// Run a copy of this same check executable in a private bundle. It never
/// activates or orders a window. The only IPC is a test mode and counts.
/// Helper
@MainActor
func serveDragPeer(_ app: FixtureApplication) throws {
    guard Bundle.main.bundleIdentifier == zone, !app.isActive, app.keyWindow == nil else {
        throw Failed(label: "wrong synthetic peer")
    }
    let fixture = Fixture("Endpoint lab", deferCreation: false)
    let window = fixture.window
    window.setFrame(NSRect(x: 310, y: 170, width: 160, height: 100), display: false)
    fixture.button.frame = NSRect(x: 10, y: 15, width: 120, height: 50)
    fixture.button.title = "Endpoint"
    fixture.button.setAccessibilityIdentifier("zone.endpoint")
    fixture.text.string = "Destination sibling never exported"
    app.setAccessibilityWindows([window])
    app.fixtureWindow = nil
    app.fixtureFocus = nil
    app.fixtureHit = fixture.button.cell
    window.contentView?.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.12))
    guard window.windowNumber > 0, !window.isVisible, !window.isKeyWindow, !app.isActive else {
        throw Failed(label: "hidden endpoint")
    }
    let secure = NSSecureTextField(frame: fixture.button.frame)
    let input = FileHandle.standardInput
    var done = false
    func reply(_ text: String) { FileHandle.standardOutput.write(Data((text + "\n").utf8)) }
    input.readabilityHandler = { channel in
        let data = channel.availableData
        DispatchQueue.main.async {
            if data.isEmpty { done = true; return }
            let command = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if command == "quit" { done = true; return }
            if command == "reads" { reply("\(fixture.text.reads)"); return }
            secure.removeFromSuperview()
            if command == "secure" { window.contentView?.addSubview(secure) }
            window.setAccessibilityURL(command == "url blocked" ? URL(string: "https://blocked.invalid/") : nil)
            window.title = command == "private" ? "Private Browsing" : command == "denied" ? "Excluded" : "Endpoint lab"
            app.fixtureHit = command == "miss" ? nil : fixture.button.cell
            reply("\(app.hits)")
        }
    }
    reply("\(window.windowNumber)")
    let limit = Date().addingTimeInterval(45)
    while !done && Date() < limit && !app.isActive && !window.isVisible {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    input.readabilityHandler = nil
    guard done, !app.isActive, !window.isVisible, !window.isKeyWindow else { throw Failed(label: "peer must stay hidden") }
}

/// Spec: capture.md 记哪些窗口, 记录项, 排除
@MainActor
func overlayChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { item in
        guard AXIsProcessTrusted() else { throw Failed(label: "cross-process hidden AX requires prior authorization") }
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = parent.appendingPathComponent("Zone.app/Contents")
        let exe = root.appendingPathComponent("MacOS/Zone")
        let files = FileManager.default
        try files.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: parent) }
        let info: [String: Any] = ["CFBundleExecutable": "Zone", "CFBundleIdentifier": zone, "CFBundleName": "Zone",
                                  "CFBundlePackageType": "APPL", "LSBackgroundOnly": true]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: root.appendingPathComponent("Info.plist"))
        try files.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: exe)
        let peer = Process(), input = Pipe(), output = Pipe()
        peer.executableURL = exe
        peer.arguments = ["--drop-peer"]
        peer.standardInput = input
        peer.standardOutput = output
        try peer.run()
        func query(_ command: String? = nil) throws -> Int {
            if let command { try input.fileHandleForWriting.write(contentsOf: Data((command + "\n").utf8)) }
            let result = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
            guard let number = Int(result.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw Failed(label: "no receipt from hidden child")
            }
            return number
        }
        defer {
            if peer.isRunning { try? input.fileHandleForWriting.close(); peer.waitUntilExit() }
            app.fixtureHit = nil
        }
        let id = try query()
        let a = item.window
        a.setFrameOrigin(NSPoint(x: 100, y: 100))
        item.button.title = "Origin"
        item.button.setAccessibilityIdentifier("desk.origin")
        let under = NSTextField(labelWithString: "Occluded text")
        under.frame = NSRect(x: 230, y: 90, width: 140, height: 38)
        a.contentView!.addSubview(under)
        app.fixtureFocus = item.button.cell
        a.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        guard let down = CGWindowID(exactly: a.windowNumber), let top = CGWindowID(exactly: id),
              top > 0, down > 0, top != down else { throw Failed(label: "two real window numbers required") }
        let rect = try ownWindowBounds()
        let start = CGPoint(x: rect.minX + 45, y: rect.maxY - 110)
        let end = CGPoint(x: rect.minX + 255, y: rect.maxY - 105)
        try check("child process is distinct and registered under its own bundle",
                  peer.processIdentifier != getpid() &&
                  NSRunningApplication(processIdentifier: peer.processIdentifier)?.bundleIdentifier == zone)
        let modes = ["outside", "both", "uncovered", "metadata", "private", "secure", "denied", "miss",
                     "missing top", "changed top", "late cover", "private late", "off-site", "source secure",
                     "ambiguous", "bad point", "bad number", "revoked", "secure input", "pause",
                     "url blocked", "url absent"]
        for mode in modes {
            let both = mode != "outside"
            let reads = try query("reads")
            let prior = try query(mode)
            let hits = app.hits
            let secure = NSSecureTextField(frame: item.button.frame)
            var access = CapturePermissions(accessibilityTrusted: true, secureInput: false)
            var covering: CGWindowID? = mode == "missing top" ? nil : mode == "uncovered" ? down : top
            var checks = 0
            defer { item.text.onRead = nil; secure.removeFromSuperview() }
            let rows = try storedEvents { store in
                let config = CaptureConfiguration(bundleIdentifiers: both ? [bundle,zone] : [bundle],
                    recordContent: mode != "metadata", recordActions: true, excludedWindowTitlePatterns: ["Excluded"],
                    websiteHostsByBundle: mode == "off-site" ? [zone:["allowed.invalid"]] : [:],
                    websitePolicy: mode.hasPrefix("url ") ?
                        try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["blocked.invalid"]) : nil)
                let s = CaptureSession(configuration: config, sink: store,
                    source: .inProcess(bundleIdentifier: bundle) { access })
                s.ownDrag = (peer, zone, { point in
                    guard rect.contains(point) else { return nil }
                    checks += 1
                    if mode == "changed top", checks > 1 { return down }
                    return covering
                }, {
                    // As on screen, the numeric inventory includes the
                    // unselected owner even in the A-only run.
                    guard let list = ownWindowDescriptions([down, top]) else { return nil }
                    if mode == "ambiguous" { return list.addingObjects(from: list as! [Any]) as NSArray }
                    return list
                })
                try s.start(pollingInterval: nil)
                try s.captureOwnAX(window: a)
                let tap = try s.watchOwnMouse(window: a)
                app.fixtureHit = item.button.cell
                if mode == "source secure" { a.contentView?.addSubview(secure) }
                if mode == "late cover" { item.text.onRead = { covering = down } }
                if mode == "private late" { item.text.onRead = { _ = try? query("private") } }
                for type in [CGEventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
                    let value = try mouseValue(type, at: type == .leftMouseDown || mode == "bad point" && type == .leftMouseUp ? start : end)
                    // Even mouse-up is routed to A, not the overlay.
                    value.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(down))
                    if type == .leftMouseUp {
                        if mode == "bad number" { value.setIntegerValueField(.mouseEventNumber, value: 42) }
                        if mode == "revoked" { access = CapturePermissions(accessibilityTrusted: false, secureInput: false) }
                        if mode == "secure input" { access = CapturePermissions(accessibilityTrusted: true, secureInput: true) }
                        if mode == "pause" { s.pause(); s.resume() }
                    }
                    tap.event(type, value)
                    RunLoop.main.run(until: Date().addingTimeInterval(0.055))
                    app.fixtureHit = under.cell
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.12))
                print("DRAG \(mode) \(s.mouseRegistration.summary)")
                try check("\(mode) different applications never share a window membership check",
                          !s.mouseRegistration.summary.contains("firstOwnerGone") &&
                          !s.mouseRegistration.summary.contains("bothOwnersListed"))
                try s.stop()
                return Date()
            }.flatMap(\.events)
            let drags = rows.filter { $0["kind"] as? String == "mouse.drag" }
            let row = drags.first as NSDictionary?
            let dest = row?.value(forKeyPath: "mouse.destination.app.bundleIdentifier") as? String
            let otherHits = try query("normal") - prior
            let otherReads = try query("reads") - reads
            let raw = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
            try check("\(mode) destination siblings are never read as content or included in the source tree",
                      otherReads == 0 && !raw.contains("Destination sibling never exported"))
            print("OVERLAY \(mode) drag=\(drags.count) A-hits=\(app.hits-hits) B-hits=\(otherHits) underlay=\(dest == bundle)")
            if !both {
                try check("unselected overlay: no AX access to B, no invented drag in A",
                          drags.isEmpty && otherHits == 0 && app.hits-hits == 1 && !raw.contains(zone) && !raw.contains("zone.endpoint"))
            } else if mode == "both" || mode == "metadata" || mode == "url absent" {
                try check("A receives the release while B owns the destination", drags.count == 1 && dest == zone &&
                          row?.value(forKeyPath: "mouse.destination.app.processIdentifier") as? pid_t == peer.processIdentifier &&
                          row?.value(forKeyPath: "mouse.destination.window.windowID") as? Int == id &&
                          row?.value(forKeyPath: "mouse.destination.element.role") as? String == "AXButton" &&
                          row?.value(forKeyPath: "mouse.destination.element.title") as? String == (mode == "metadata" ? nil : "Endpoint"))
                try check("\(mode) no fake switch or borrowed identity", otherHits == 1 && app.hits - hits == 1 &&
                          row?.value(forKeyPath: "app.processIdentifier") as? pid_t == getpid() &&
                          row?.value(forKeyPath: "mouse.origin.app.bundleIdentifier") as? String == bundle &&
                          row?.value(forKeyPath: "mouse.origin.window.windowID") as? Int == Int(down) &&
                          row?.value(forKeyPath: "mouse.origin.element.role") as? String == "AXButton" &&
                          row?.value(forKeyPath: "mouse.target") == nil &&
                          rows.compactMap { $0["kind"] as? String } == ["session.started","local.interface_snapshot","mouse.drag","session.ended"])
                if mode == "metadata" {
                    try check("metadata keeps neither endpoint's content", !raw.contains("Endpoint lab") &&
                              !raw.contains("zone.endpoint") && !raw.contains("desk.origin"))
                }
            } else if mode == "uncovered" {
                try check("uncovered destination still resolves the original static text", drags.count == 1 &&
                          otherHits == 0 && dest == bundle &&
                          row?.value(forKeyPath: "mouse.destination.element.role") as? String == "AXStaticText" &&
                          row?.value(forKeyPath: "mouse.destination.window.windowID") as? Int == Int(down))
            } else {
                try check("\(mode) no partial or invented destination", drags.isEmpty && !raw.contains(zone) &&
                          !raw.contains("zone.endpoint") && !raw.contains("Endpoint lab"))
                if ["missing top","changed top","ambiguous","bad number","revoked","secure input","pause"].contains(mode) {
                    try check("\(mode) rejected before destination AX", otherHits == 0)
                }
            }
        }
        try input.fileHandleForWriting.write(contentsOf: Data("quit\n".utf8))
        peer.waitUntilExit()
        try check("the other process also stayed hidden and inactive", peer.terminationStatus == 0)
    }
}
