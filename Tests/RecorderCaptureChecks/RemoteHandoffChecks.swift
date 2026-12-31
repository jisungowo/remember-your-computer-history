import AppKit
import ApplicationServices
import Carbon.HIToolbox
import RecorderCapture
import RecorderStore

private let peerBundle = "org.example.test.HandoffPeer"

/// Helper
@MainActor
func serveHandoffPeer(_ app: FixtureApplication) throws {
    guard Bundle.main.bundleIdentifier == peerBundle, !app.isActive, app.keyWindow == nil else {
        throw Failed(label: "invalid hidden peer")
    }
    let main = Fixture("Receiving window", deferCreation: false)
    let panel = Fixture("Foreign panel", deferCreation: false)
    let w = main.window, p = panel.window
    w.setFrameOrigin(NSPoint(x: 120, y: 170))
    p.setFrame(NSRect(x: 125, y: 250, width: 120, height: 90), display: false)
    app.setAccessibilityWindows([w, p])
    app.fixtureWindow = w
    main.text.string = "BravoReceived"
    panel.text.string = "PanelForbidden"
    panel.button.title = "PanelOnly"
    panel.button.frame = NSRect(x: 10, y: 12, width: 88, height: 55)
    main.button.title = "ActualHitButton"
    let next = NSButton(title: "Next focus", target: nil, action: nil)
    next.frame = NSRect(x: 220, y: 100, width: 90, height: 28)
    w.contentView?.addSubview(next)
    let secure = NSSecureTextField(frame: next.frame)
    RunLoop.main.run(until: Date().addingTimeInterval(0.12))
    let rect = try ownWindowBounds()
    let channel = FileHandle.standardInput
    var done = false, reads = 0, activationReads = 0
    func reply(_ text: String) { FileHandle.standardOutput.write(Data((text + "\n").utf8)) }
    channel.readabilityHandler = { stream in
        let data = stream.availableData
        DispatchQueue.main.async {
            let command = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if data.isEmpty || command == "quit" { done = true; return }
            if command == "reads" { reply("\(reads)"); return }
            if command == "activationReads" { reply("\(activationReads)"); return }
            if command == "reviewed" { reply(reads == 0 ? "no" : "yes"); return }
            if command == "delta" { main.text.string = "DeltaReceived"; reply("ok"); return }
            if command.hasPrefix("advance-") {
                if command == "advance-postPrivate" { w.title = "Private Browsing" }
                if command == "advance-postExcluded" { w.title = "Blocked after click" }
                if command == "advance-postSecure" { w.contentView?.addSubview(secure) }
                if command == "advance-postSite" { w.setAccessibilityURL(URL(string: "https://blocked.invalid/")) }
                if command == "advance-postWindow" { app.fixtureWindow = p }
                app.fixtureFocusRead = {
                    reads += 1
                    if command == "advance-postMissing" { return nil }
                    if command == "advance-postWindow" || command == "advance-postForeign" { return panel.button.cell }
                    if command == "advance-postControl" { return next.cell }
                    return main.button.cell
                }
                reply("ok")
                return
            }
            if command.hasPrefix("down-") {
                app.fixtureActiveRead = nil
                activationReads = 0
                reads = 0
                secure.removeFromSuperview()
                w.setAccessibilityURL(nil)
                w.title = "Receiving window"
                main.text.string = "BravoReceived"
                app.fixtureWindow = nil
                app.fixtureFocusRead = nil
                app.fixtureFocus = nil
                app.fixtureHit = command.hasPrefix("down-post") || ["down-switch", "down-switchSame", "down-coarse", "down-trueExit",
                                  "down-handlerOther", "down-deeper", "down-offPoint", "down-windowTab"].contains(command) ? w : p
                app.fixtureAXActive = false
            } else {
                app.fixtureAXActive = true
                if command.hasPrefix("late") {
                    // Build the input on the hit window. Keep it inactive
                    // for the first probe and its pre-wait review. Reveal
                    // the real receiver on the first post-wait review.
                    app.fixtureActiveRead = {
                        activationReads += 1
                        if command == "lateReverted" && activationReads > 5 { return false }
                        return activationReads > (command == "lateFirst" ? 1 : 3)
                    }
                }
                app.fixtureWindow = w
                app.fixtureHit = command.hasPrefix("post") || ["return", "coarse", "deeper", "offPoint", "windowTab"].contains(command) ? w : p
                if command == "secure" || command == "lateSecure" { w.contentView?.addSubview(secure) }
                if command == "private" || command == "latePrivate" { w.title = "Private Browsing" }
                if command == "excluded" || command == "lateExcluded" { w.title = "Blocked" }
                if command == "lateSite" { w.setAccessibilityURL(URL(string: "https://blocked.invalid/")) }
                app.fixtureFocusRead = {
                    reads += 1
                    if command == "windowTab" || (command.hasPrefix("post") && command != "postControl") { return w }
                    if command == "deeper" { app.fixtureHit = main.button.cell }
                    if command == "panelButton" { app.fixtureHit = panel.button.cell }
                    if command == "offPoint" { app.fixtureHit = next.cell }
                    if command == "otherFocus" { return panel.button.cell }
                    if command == "lateOtherFocus" && reads > 1 { return panel.button.cell }
                    if command == "divertFocus" && reads > 1 { return panel.button.cell }
                    if command == "dropFocus" && reads > 1 { return nil }
                    if command == "move" && reads > 1 { return next.cell }
                    return main.button.cell
                }
            }
            reply("ok")
        }
    }
    reply("\(w.windowNumber) \(p.windowNumber) \(rect.minX + 45) \(rect.minY + 95)")
    let limit = Date().addingTimeInterval(50)
    while !done && Date() < limit && !app.isActive && !w.isVisible && !p.isVisible {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }
    channel.readabilityHandler = nil
    app.fixtureActiveRead = nil
    app.fixtureFocusRead = nil
    guard done && !app.isActive && !w.isVisible && !p.isVisible else { throw Failed(label: "peer became active") }
}

/// Spec: capture.md 记哪些窗口, 记录项
/// Mechanism: the questions that confirm a window of another process.
@MainActor
func remoteHandoffChecks(_ app: FixtureApplication) throws {
    try checkNoPosting()
    try withHiddenWindow(app) { _ in
        guard AXIsProcessTrusted() else { throw Failed(label: "requires previously authorized AX") }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let bundleRoot = root.appendingPathComponent("HandoffPeer.app/Contents")
        let exe = bundleRoot.appendingPathComponent("MacOS/HandoffPeer")
        let files = FileManager.default
        try files.createDirectory(at: exe.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let info: [String: Any] = ["CFBundleExecutable":"HandoffPeer", "CFBundleIdentifier":peerBundle,
                                   "CFBundleName":"HandoffPeer", "CFBundlePackageType":"APPL", "LSBackgroundOnly":true]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: bundleRoot.appendingPathComponent("Info.plist"))
        try files.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: exe)
        let peer = Process(), input = Pipe(), output = Pipe()
        peer.executableURL = exe
        peer.arguments = ["--handoff-peer"]
        peer.standardInput = input
        peer.standardOutput = output
        try peer.run()
        defer {
            if peer.isRunning { try? input.fileHandleForWriting.close(); peer.waitUntilExit() }
        }
        func ask(_ name: String? = nil) throws -> String {
            if let name { try input.fileHandleForWriting.write(contentsOf: Data((name + "\n").utf8)) }
            let data = output.fileHandleForReading.availableData
            guard !data.isEmpty else { throw Failed(label: "no peer response") }
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let fields = try ask().split(separator: " ").compactMap { Double($0) }
        guard fields.count == 4, let id = CGWindowID(exactly: fields[0]), let panel = CGWindowID(exactly: fields[1]),
              id != 0, panel != 0, panel != id else { throw Failed(label: "missing real windows") }
        let point = CGPoint(x: fields[2], y: fields[3])
        let pid = Int64(peer.processIdentifier)
        try check("separate PID, two real overlapping hidden windows", pid != Int64(getpid()))
        var failed = [String]()
        for mode in ["windowTab", "panelButton", "postForeign", "postWindow", "postControl", "postMissing",
                     "postPrivate", "postSecure", "postExcluded", "postSite", "postPause", "postRevoked", "postSecureInput",
                     "late", "lateFirst", "latePrivate", "lateExcluded", "lateSecure", "lateSite",
                     "lateReverted", "lateOtherFocus", "lateRevoked", "lateSecureInput",
                     "steady", "move", "switch", "switchSame", "return", "coarse", "deeper", "offPoint",
                     "trueExit", "handlerOther", "otherFocus", "divertFocus", "dropFocus", "private", "excluded", "secure", "outside"] {
            _ = try ask("down-" + mode)
            let rows = try storedEvents { store in
                let policy = ["lateSite","postSite"].contains(mode) ? try WebsitePolicy(defaultBehavior: .allow, excludedDomains: ["blocked.invalid"]) : nil
                var changed = false
                let config = CaptureConfiguration(bundleIdentifiers: [peerBundle], recordContent: true, recordActions: true,
                                                  excludedWindowTitlePatterns: ["^Blocked"], recordKeyboard: true,
                                                  websitePolicy: policy)
                let session = CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: bundle) {
                    // Change permission state only once AX has disclosed
                    // the new receiver. The process itself stays trusted.
                    let failed = (mode == "lateRevoked" || mode == "lateSecureInput") &&
                        (try? ask("reviewed")) != "no"
                    return CapturePermissions(accessibilityTrusted: AXIsProcessTrusted() && !(failed && mode == "lateRevoked")
                                                  && !(changed && mode == "postRevoked"),
                                              secureInput: (failed && mode == "lateSecureInput") ||
                                                  (changed && mode == "postSecureInput"), inputMonitoring: true)
                })
                try session.start(pollingInterval: nil)
                let tap = try session.watchHandoffPeer(peer)
                func event(_ type: CGEventType) throws -> CGEvent {
                    let value = try mouseValue(type, pid: pid, at: mode == "outside" ? .zero : point)
                    value.setIntegerValueField(.mouseEventNumber, value: type == .leftMouseDown || mode == "switchSame" ? 91 : 92)
                    if mode == "handlerOther" && type == .leftMouseUp {
                        value.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(panel))
                    }
                    let owner = mode == "trueExit" && type == .leftMouseUp ? panel : id
                    value.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(owner))
                    return value
                }
                tap(.leftMouseDown, try event(.leftMouseDown))
                RunLoop.main.run(until: Date().addingTimeInterval(0.06))
                _ = try ask(mode)
                let route = try session.ownKeyboard()
                let key = try commandValue(kVK_Tab)
                key.setIntegerValueField(.eventTargetUnixProcessID, value: pid)
                tap(.leftMouseUp, try event(.leftMouseUp))
                let afterClick = mode == "windowTab" || mode.hasPrefix("post")
                if afterClick {
                    let limit = Date().addingTimeInterval(1)
                    while session.mouseRegistration.counts[.written] != 1 && Date() < limit {
                        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
                    }
                    try check("the peer click was written before Tab arrival", session.mouseRegistration.counts[.written] == 1)
                }
                route(.keyDown, key)
                // AX reports the window at the click, then the peer's
                // first control by the time the deferred Tab read runs.
                if afterClick {
                    changed = true
                    _ = try ask("advance-" + mode)
                    if mode == "postPause" { session.pause(); session.resume() }
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.24))
                _ = try ask("delta")
                route(.keyDown, key)
                RunLoop.main.run(until: Date().addingTimeInterval(0.18))
                print("REMOTE \(mode) focusReads=\(try ask("reads")) \(session.mouseRegistration.summary)")
                let flags = Set(session.mouseRegistration.summary.split(separator: " ").map(String.init))
                if mode.hasPrefix("post") {
                    try check("\(mode) drops exactly the first Tab before writing any command",
                              flags.isSuperset(of: ["tabArrived=1", "tabDirect=1", "tabDropped=1"]) &&
                              !flags.contains("tabWritten=1"))
                }
                switch mode {
                case "windowTab":
                    try check("same window: the first Tab arrived after the coarse hit and survived deferred review",
                              flags.isSuperset(of: ["hitTabNotSeen=1", "hitRoleWindow=1", "hitNonButton=1",
                                                   "tabArrived=1", "tabDirect=1", "tabWindowNavigation=1", "tabWritten=1"]))
                case "panelButton":
                    try check("a real button on the small panel is diagnosed and rejected",
                              flags.isSuperset(of: ["hitRoleButton=1", "hitButton=1", "hitAXPress=1", "buttonOtherWindow=1",
                                                   "hitTabArrived=1", "tabPending=1", "tabReleased=1", "tabWritten=1"]) &&
                              !flags.contains("receiverButton=1"))
                case "steady":
                    try check("separate receiver window reported without a guessed button",
                              flags.isSuperset(of: ["buttonFirst=1", "buttonOtherWindow=1"]))
                case "coarse":
                    try check("receiver returned its window on the first confirmation query",
                              flags.isSuperset(of: ["buttonFirst=1", "buttonWindow=1"]) && !flags.contains("buttonSecond=1"))
                case "deeper":
                    try check("a stable deeper target still takes exactly two queries",
                              flags.isSuperset(of: ["buttonFirst=1", "buttonSecond=1", "receiverButton=1",
                                                   "hitRoleButton=2", "hitButton=2", "hitAXBoth=2", "hitTabArrived=2"]))
                case "offPoint":
                    try check("out-of-bounds button distinguished from a different owner", flags.contains("buttonOutside=1"))
                default: break
                }
                if mode.hasPrefix("late") {
                    let summary = session.mouseRegistration.summary
                    try check("\(mode) retries only once after independent receiver evidence",
                              summary.contains("reviewNewReceiver=1") && summary.contains("rootIsHit=1") &&
                              (summary.contains("receiverRebuild=1") || mode == "lateRevoked" || mode == "lateSecureInput"))
                    if mode == "late" {
                        try check("field order: mismatch on the hit, new receiver after wait, verified on fresh input",
                                  ["reviewInactive=2", "currentAfterWait=1", "matchRefused=1", "expectedMismatch=1",
                                   "rootIsKey=1", "boundsReceiver=4", "inputNotCurrent=1", "rebuiltVerified=1",
                                   "pointerMatched=1"].allSatisfy { summary.contains($0) })
                    }
                }
                try session.stop()
                return Date()
            }.flatMap(\.events)
            let actions = rows.filter { $0["window"] != nil }
            let kinds = actions.compactMap { $0["kind"] as? String }
            let text = actions.map { ($0["ax"] as? [String:Any])?["text"] as? String ?? "" }
            let target = (actions.first?["mouse"] as? [String: Any])?["target"] as? [String: Any]
            print("OUTCOME \(mode) \(kinds) target=\(target?["role"] as? String ?? "absent")")
            if mode.hasPrefix("post") {
                try check("\(mode) preserves the click only", kinds == ["mouse.click"])
            } else if ["windowTab", "panelButton", "late", "lateFirst", "steady", "move", "switch", "switchSame", "return", "coarse", "deeper", "offPoint"].contains(mode) {
                if mode == "windowTab" {
                    try check("the new focused control is never claimed as the target",
                              actions.count == 3 && actions.dropFirst().allSatisfy {
                                  let payload = $0["keyboard"] as? [String: Any]
                                  return payload?["target"] == nil && payload?["keyEquivalent"] as? String == "tab"
                              })
                }
                if mode == "deeper" {
                    if target?["role"] as? String != "AXButton" || target?["title"] as? String != "ActualHitButton" { failed.append(mode) }
                } else if mode == "coarse" || mode == "offPoint" || mode == "windowTab" {
                    if target?["role"] as? String != "AXWindow" { failed.append(mode) }
                } else if target != nil { failed.append(mode) }
                if kinds != ["mouse.click", "keyboard.shortcut", "keyboard.shortcut"] ||
                    !text[0].contains("BravoReceived") || !text[1].contains("BravoReceived") || !text[2].contains("DeltaReceived") ||
                    !actions.allSatisfy({ ($0["window"] as? [String: Any])?["windowID"] as? Int == Int(id) }) ||
                    text.joined().contains("PanelForbidden") { failed.append(mode) }
            } else if !actions.isEmpty { failed.append(mode) }
        }
        try input.fileHandleForWriting.write(contentsOf: Data("quit\n".utf8))
        peer.waitUntilExit()
        try check("hidden peer completed without activation", peer.terminationStatus == 0)
        try check("remote receiver gets B, Tab, D and rejects untrusted cases, failures \(failed)", failed.isEmpty)
    }
}
