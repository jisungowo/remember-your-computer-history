import AppKit
import RecorderCapture
import RecorderStore

// No @testable imports or package-only capture hooks. All test content is
// supplied by the process itself, with a separate .system negative control.
private let client = "org.example.test.ContractClient"
private let sourceID = "org.example.test.ContractFixture"

/// Helper
private func contractRoot(_ token: UUID) -> URL {
    URL(fileURLWithPath: "/tmp/test-contract-\(token.uuidString)", isDirectory: true)
}

private typealias Row = [String: Any]

/// Spec: storage.md 怎样存
private func readStore(_ root: URL) throws -> ([Row], [String], [String]) {
    let reader = try SegmentReader(root: root)
    var events = [Row](), ends = [String](), through = [String]()
    for name in try reader.segmentNames() {
        let snapshot = try reader.snapshot(named: name)
        var bytes = Data()
        try snapshot.readEvents { bytes.append($0) }
        let lines = bytes.split(separator: 10)
        guard lines.count == snapshot.eventCount else { throw Failed(label: "published event count") }
        for line in lines {
            guard let event = try JSONSerialization.jsonObject(with: Data(line)) as? Row else {
                throw Failed(label: "event object")
            }
            events.append(event)
        }
        let metadata = try JSONSerialization.jsonObject(with: snapshot.metadata) as? Row
        ends.append(metadata?["endedAt"] as? String ?? "-")
        if let raw = snapshot.observation {
            let observation = try JSONSerialization.jsonObject(with: raw) as? Row
            through.append(observation?["observedThrough"] as? String ?? "?")
        }
    }
    return (events, ends, through)
}

/// Helper
@MainActor
private func contractSession(_ store: EventSink) -> CaptureSession {
    let config = CaptureConfiguration(bundleIdentifiers: [sourceID], recordContent: true, recordActions: true,
                                      excludedWindowTitlePatterns: ["Blocked"])
    return CaptureSession(configuration: config, sink: store, source: .inProcess(bundleIdentifier: sourceID))
}

/// Spec: concepts.md 记录
/// Spec: storage.md 怎样存
@MainActor
func integrationWriter(_ token: UUID) throws {
    let root = contractRoot(token)
    guard mkdir(root.path, 0o700) == 0 else { throw Failed(label: "exclusive private root") }
    let store = try SegmentStore(root: root)
    let fixture = Fixture()
    fixture.text.string = "BeforeQuit"
    let session = contractSession(store)
    try session.start(at: epoch, pollingInterval: nil)
    try session.start(at: epoch)
    try session.capture(window: fixture.window, target: fixture.button, action: .click(), at: epoch.addingTimeInterval(1))
    session.pause()
    fixture.text.string = "PausedBody"
    try session.capture(window: fixture.window, target: fixture.button, action: .click(), at: epoch.addingTimeInterval(2))
    try check("pause suppresses callbacks without a second start marker", session.status.state == .paused &&
              session.status.eventCount == 3 && session.status.suppressedEventCount == 0)
    session.resume()
    fixture.window.title = "Blocked"
    try session.capture(window: fixture.window, target: fixture.button, action: .click(), at: epoch.addingTimeInterval(3))
    let (_, ends, through) = try readStore(root)
    try check("live reader sees a suppressed observation beyond the last event",
              ends == ["-"] && through == ["2026-01-01T00:00:03Z"] && session.status.suppressedEventCount == 1)
    do {
        _ = try SegmentStore(root: root)
        throw Failed(label: "allowed concurrent writer")
    } catch RecorderStoreError.writerBusy { try check("exclusive writer", true) }
    let quit = epoch.addingTimeInterval(4)
    signal(SIGTERM, SIG_IGN)
    let termination = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
    var outcome: Result<Void, Error>?
    termination.setEventHandler {
        MainActor.assumeIsolated {
            outcome = Result {
                try session.stop(at: quit)
                try store.close(at: quit)
            }
        }
    }
    termination.setRegistrationHandler { kill(getpid(), SIGTERM) }
    termination.resume()
    defer { termination.cancel() }
    let limit = Date().addingTimeInterval(3)
    while outcome == nil && Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    guard let outcome else { throw Failed(label: "termination handler did not run") }
    try outcome.get()
    try check("termination reaches main actor and closes without activation",
              session.status.state == .stopped && !NSApp.isActive && !fixture.window.isVisible)
}

/// Mechanism: two sessions and the change of files between them.
@MainActor
func integrationChecks(_ app: FixtureApplication) throws {
    guard CapturePermissions.current().secureInput == false else { throw Failed(label: "secure state") }
    let token = UUID(), root = contractRoot(token)
    let writer = Process()
    writer.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    writer.arguments = ["--contract-writer", token.uuidString]
    try writer.run()
    writer.waitUntilExit()
    guard writer.terminationStatus == 0 else { throw Failed(label: "child writer failed") }
    defer { try? FileManager.default.removeItem(at: root) }
    let (first, ends, through) = try readStore(root)
    let firstVerify = try SegmentVerifier.verify(root: root, requireAXBases: true)
    try check("relaunch reads finalized first session before opening a writer",
              firstVerify.ok && ends == ["2026-01-01T00:00:04Z"] && through.isEmpty &&
              first.compactMap { $0["kind"] as? String } ==
              ["session.started", "local.interface_snapshot", "mouse.click", "local.front_ended", "session.ended"])
    let store = try SegmentStore(root: root)
    let item = Fixture()
    let session = contractSession(store)
    try session.start(at: epoch.addingTimeInterval(5), pollingInterval: nil)
    for (t, marker) in [(6, "AfterRestart"), (600, "AfterRotation")] {
        item.text.string = marker
        try session.capture(window: item.window, target: item.button, action: .click(), at: epoch.addingTimeInterval(Double(t)))
    }
    let quit = epoch.addingTimeInterval(603)
    try session.stop(at: quit)
    try session.stop(at: quit)
    try store.close(at: quit)
    try store.close(at: quit)
    let (events, finalEnds, observations) = try readStore(root)
    let result = try SegmentVerifier.verify(root: root, requireAXBases: true)
    let clicks = events.filter { $0["kind"] as? String == "mouse.click" }.compactMap { $0["ax"] as? [String: String] }
    let payload = String(decoding: try JSONSerialization.data(withJSONObject: events), as: UTF8.self)
    try check("second quit finalizes the rotated segment and strict verification passes",
              result.ok && finalEnds == ["2026-01-01T00:10:00Z", "2026-01-01T00:10:03Z"] && observations.isEmpty)
    try check("two sessions, ten-minute rollover, three clicks and ten distinct IDs",
              events.compactMap { $0["id"] as? Int } == Array(1...10) && clicks.count == 3 &&
              zip(clicks, ["BeforeQuit","AfterRestart","AfterRotation"]).allSatisfy {
                  $0.0["mode"] == "fullTree" && $0.0["text"]?.contains($0.1) == true
              } && !payload.contains("PausedBody") && !payload.contains("Blocked"))
    try publicScopeChecks(item)
    try check("integration stays inactive", !app.isActive && app.keyWindow == nil && !item.window.isVisible)
}

/// Spec: capture.md 排除, 没记到或只记到一部分
/// Spec: runtime.md 安装
@MainActor
private func publicScopeChecks(_ item: Fixture) throws {
    let absent = "org.example.test.Missing" + UUID().uuidString
    let chosen = Set([absent, client]).subtracting([client])
    let policy = try WebsitePolicy(defaultBehavior: .deny, allowedDomains: ["example.org"],
                                   excludedDomains: ["blocked.example.org"])
    let config = CaptureConfiguration(bundleIdentifiers: chosen, recordContent: true, recordActions: true,
                                      excludedWindowTitlePatterns: ["Excluded"], recordKeyboard: true,
                                      allowedWebsiteHosts: ["ok.example.org","other.test"],
                                      websiteHostsByBundle: [absent: ["exact.test"]],
                                      websiteDomainsByBundle: [absent: ["example.org"]], websitePolicy: policy)
    try check("explicit scope removes self and intersects domain and exact caps",
              config.bundleIdentifiers == [absent] && config.websiteHostsByBundle[absent] == ["ok.example.org"] &&
              config.recordContent && config.recordActions && config.recordKeyboard)
    let sink = Sink()
    let system = CaptureSession(configuration: config, sink: sink, source: .system)
    try system.start(pollingInterval: 0.04)
    try system.poll()
    RunLoop.main.run(until: Date().addingTimeInterval(0.12))
    let permissions = CapturePermissions.current(includingKeyboard: true)
    try check("system preflight includes keyboard and reads no nonselected window",
              system.status.permissions == permissions && sink.events.count == 1)
    system.pause()
    try system.poll()
    try check("paused system poll does not resume or append", system.status.state == .paused && sink.events.count == 1)
    system.resume()
    try system.poll()
    try system.stop()
    try check("automatic system polling and explicit poll leave only lifecycle markers",
              sink.events.map(\.kind) == ["session.started","session.ended"])
    let selfSink = Sink()
    let own = CaptureSession(configuration: config, sink: selfSink, source: .inProcess(bundleIdentifier: client))
    try own.start()
    let reads = item.text.reads
    try own.capture(window: item.window, target: item.text, action: .click())
    try own.stop()
    try check("host filtering rejects its own supplied window before value reads",
              item.text.reads == reads && selfSink.events.count == 2)
    var rights = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: true)
    let assisted = CaptureSession(configuration: CaptureConfiguration(bundleIdentifiers: [sourceID], recordContent: true,
        recordActions: true, recordKeyboard: true), sink: Sink(),
        source: .inProcess(bundleIdentifier: sourceID, permissionProvider: { rights }))
    try assisted.start()
    for (trusted, secure, expected) in [(false, Optional(false), CaptureDegradation.accessibilityDenied),
                                        (true, true, .secureInputActive), (true, nil, .secureInputUnknown)] {
        rights = CapturePermissions(accessibilityTrusted: trusted, secureInput: secure, inputMonitoring: true)
        try assisted.capture(window: item.window, target: item.text, action: .click())
        try check("permission transition \(expected.rawValue) fails closed", assisted.status.reason == expected &&
                  assisted.status.state == .degraded && item.text.reads == reads)
    }
    rights = CapturePermissions(accessibilityTrusted: true, secureInput: false, inputMonitoring: false)
    try assisted.capture(window: item.window, target: item.text, action: .click())
    try check("keyboard denial preserves authorized content", assisted.status.state == .running &&
              assisted.status.keyboard == .inputMonitoringDenied && item.text.reads > reads)
    try assisted.stop()
}
