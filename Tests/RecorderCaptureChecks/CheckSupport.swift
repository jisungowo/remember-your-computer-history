import AppKit
import Foundation
import RecorderCapture
import RecorderStore
import struct os.OSAllocatedUnfairLock

struct Failed: Error {
    let label: String
}

/// Helper
func check(_ label: String, _ ok: @autoclosure () throws -> Bool) throws {
    guard try ok() else { throw Failed(label: label) }
    print("PASS \(label)")
}

extension JSONValue {
    subscript(_ key: String) -> JSONValue? {
        guard case .object(let object) = self else { return nil }
        return object[key]
    }

    var text: String? {
        guard case .string(let string) = self else { return nil }
        return string
    }

    var foundation: Any {
        switch self {
        case .string(let string): return string
        case .int(let int): return int
        case .double(let double): return double
        case .bool(let bool): return bool
        case .null: return NSNull()
        case .object(let object): return object.mapValues(\.foundation)
        case .array(let array): return array.map(\.foundation)
        }
    }
}

struct Event {
    let kind: String
    let time: Date
    let body: [String: JSONValue]

    /// What depends on the kind, without the facts that every row carries.
    var own: [String: JSONValue] { body.filter { !["observed", "occurred", "input", "inputEnd", "clues", "missing", "inferred"].contains($0.key) } }
    var mode: String? { body["ax"]?["mode"]?.text }
    var text: String? { body["ax"]?["text"]?.text }
    var json: [String: Any] {
        var result = body.mapValues(\.foundation)
        result["kind"] = kind
        return result
    }
}

final class Sink: EventSink {
    enum Failure: Error { case simulated }
    var fail = false
    var onAppend: ((String) -> Void)?
    private(set) var events: [Event] = []
    private(set) var suppressed: [Date] = []
    var last: Event? { events.last }

    func append(kind: String, at time: Date, body: [String: JSONValue]) throws -> Int64 {
        if fail { throw Failure.simulated }
        guard body["id"] == nil && body["timestamp"] == nil && body["kind"] == nil else {
            throw Failed(label: "capture overwrote Store identity fields")
        }
        events.append(Event(kind: kind, time: time, body: body))
        onAppend?(kind)
        return Int64(events.count)
    }

    func recordSuppressed(at time: Date) throws {
        if fail { throw Failure.simulated }
        suppressed.append(time)
    }

    func contains(_ marker: String) throws -> Bool {
        let data = try JSONSerialization.data(withJSONObject: events.map(\.json))
        return String(decoding: data, as: UTF8.self).contains(marker)
    }
}

/// The two hidden peers each receive one request at a time. Read bytes
/// off the main loop, but only touch fixture state in its own actor.
/// Helper
func peerInput(_ handle: FileHandle, _ receive: @escaping @MainActor @Sendable (String) -> Void) {
    handle.readabilityHandler = { stream in
        let data = stream.availableData
        let command = data.isEmpty ? "quit" : String(decoding:data, as: UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines)
        DispatchQueue.main.async { receive(command) }
    }
}

/// Helper
func peerReply(_ text: String) { FileHandle.standardOutput.write(Data((text + "\n").utf8)) }

let bundle = "example.capture.fixture"
let epoch = Date(timeIntervalSince1970: 1_767_225_600)

/// Expose a fixture to this process's AX server without ordering a window,
/// activating the application, or changing the system's actual focus.
final class FixtureApplication: NSApplication {
    weak var fixtureWindow: NSWindow?
    // AX queries addressed to our own PID can arrive synchronously on
    // the requesting queue. Only copy identities and counters here. A
    // synchronous hop to the main queue can deadlock the caller.
    private struct Replies {
        weak var focus: AnyObject?
        weak var hit: AnyObject?
        var emptyHits = 0, hits = 0, focusReads = 0
        var peerFocus: (() -> AnyObject?)?
    }
    nonisolated private let replies = OSAllocatedUnfairLock(uncheckedState: Replies())
    var fixtureFocus: AnyObject? {
        get { replies.withLockUnchecked { $0.focus } }
        set { replies.withLockUnchecked { $0.focus = newValue } }
    }
    var fixtureHit: AnyObject? {
        get { replies.withLockUnchecked { $0.hit } }
        set { replies.withLockUnchecked { $0.hit = newValue } }
    }
    var emptyHits: Int {
        get { replies.withLock { $0.emptyHits } }
        set { replies.withLock { $0.emptyHits = newValue } }
    }
    var fixtureFocusRead: (() -> AnyObject?)? {
        get { replies.withLockUnchecked { $0.peerFocus } }
        set { replies.withLockUnchecked { $0.peerFocus = newValue } }
    }
    var focusReads: Int { replies.withLock { $0.focusReads } }
    var hits: Int { replies.withLock { $0.hits } }

    var fixtureAXActive = false
    var fixtureActiveRead: (() -> Bool)?
    override func isAccessibilityFrontmost() -> Bool {
        fixtureActiveRead?() ?? (fixtureAXActive || super.isAccessibilityFrontmost())
    }
    var loseNextWindowCheck = false
    override func accessibilityFocusedWindow() -> Any? {
        if loseNextWindowCheck { loseNextWindowCheck = false; return nil }
        return fixtureWindow
    }
    override var accessibilityFocusedUIElement: Any? {
        let (focus, peer) = replies.withLockUnchecked {
            $0.focusReads += 1
            return ($0.focus, $0.peerFocus)
        }
        // Only the remote peer simulates a focus change. Its main-loop
        // callback can change the hit response, so release the lock first.
        if Thread.isMainThread, let value = peer?() { return value }
        return focus
    }
    override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        replies.withLockUnchecked { state in
            state.hits += 1
            if state.emptyHits > 0 { state.emptyHits -= 1; return nil }
            return state.hit
        }
    }
}

@MainActor
final class Fixture {
    let window: NSWindow
    let text = ProbeView(frame: NSRect(x: 0, y: 0, width: 360, height: 76))
    let button = NSButton(title: "Test button", target: nil, action: nil)

    init(_ title: String = "Fixture", deferCreation: Bool = true) {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 210),
                          styleMask: .borderless, backing: .buffered, defer: deferCreation)
        window.title = title
        window.setAccessibilitySubrole(.standardWindow)
        text.isRichText = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.string = "sample-v1"
        text.setSelectedRange(NSRange(location: 0, length: 0))
        button.frame = NSRect(x: 0, y: 100, width: 110, height: 28)
        window.contentView?.addSubview(text)
        window.contentView?.addSubview(button)
    }
}

final class ProbeView: NSTextView {
    private(set) var reads = 0
    var onRead: (() -> Void)?
    var onRoleRead: (() -> Void)?

    override func accessibilityRole() -> NSAccessibility.Role? {
        onRoleRead?()
        return super.accessibilityRole()
    }

    override func accessibilityValue() -> String? {
        reads += 1
        onRead?()
        return super.accessibilityValue()
    }
}

/// Helper
@MainActor
func local(_ sink: Sink, content: Bool = true, actions: Bool = true,
           excluded: [String] = [], selected: Set<String> = [bundle],
           permissions: (() -> CapturePermissions)? = nil) -> CaptureSession {
    let config = CaptureConfiguration(bundleIdentifiers: selected, recordContent: content,
                                      recordActions: actions, excludedWindowTitlePatterns: excluded)
    return CaptureSession(configuration: config, sink: sink,
                          source: .inProcess(bundleIdentifier: bundle, permissionProvider: permissions))
}

/// Python sees only the synthetic events on stdin. -I -B isolates imports and
/// prevents bytecode writes in the read-only decoder directory.
/// Spec: product.md 承诺和目标
func verifyDecoder(events: [Event], full: [Event], other: [Event]) throws {
    let script = #"""
    import json, sys
    sys.path.insert(0, sys.argv[1])
    from ax_decode import decode, Replay
    from segment_profile import fields, KINDS, FACTS
    data = json.load(sys.stdin)
    events, full = data['events'], data['full']
    local = 'local.interface_snapshot'
    assert {e['kind'] for e in events + data['other']} == KINDS | {local, 'local.front_ended'}
    replay = Replay()
    for event in events + data['other']:
        paths = fields(event)
        if event['kind'] == 'local.front_ended':
            assert set(event) - set(FACTS) == {'kind', 'app', 'window'} and set(event['window']) == {'windowID'}
            continue
        assert {'observed.at', 'observed.tick', 'observed.route'} <= paths
        assert event['kind'] in KINDS or event['kind'] == local
        assert not set(event) & {'id', 'timestamp'}
        prefix = event['kind'].split('.')[0]
        if prefix != 'session':
            assert {'app.bundleIdentifier','app.processIdentifier','app.name',
                    'window.title','window.windowID'} <= paths
            if event['kind'] == local:
                assert event['ax']['mode']=='fullTree' and event['ax']['text'].startswith('0 ')
                continue
            assert prefix in event
            assert 'secureInput' not in event['app']
            assert all(event[prefix].get(k, None) != [] for k in ('modifiers','selectedItems'))
            if event['kind'] == 'mouse.click':
                assert event['mouse'].get('clickCount', 2) >= 2
            if event['kind'] == 'mouse.drag':
                assert 'target' not in event['mouse'] and event['mouse']['clickCount'] == 0
                for k in ('origin','destination'):
                    assert 'secureInput' not in event['mouse'][k]['app']
                    assert event['mouse'][k]['element']['role'].startswith('AX')
            if event['kind'] in ('keyboard.text_input','selection.changed'):
                assert 'ax' not in event
                continue
            if event['kind'] == 'window.changed':
                assert event['ax']['mode'] == 'fullTree'
            assert {'ax.mode','ax.text'} <= paths
            frame = decode(event['ax'])
            assert all(not node.body.startswith('AX') for node in frame.nodes.values())
            if event['ax']['mode'] == 'fullTree':
                assert event['ax']['text'].startswith('0 ')
            replay.feed((event['app']['processIdentifier'],event['window']['windowID']), event['ax'])
        else:
            assert set(event) - set(FACTS) == {'kind'}
            replay.reset()
    replay = Replay()
    assert len(events) == len(full) and len(events) >= 7
    for actual, fresh in zip(events, full):
        frame = decode(actual['ax'])
        assert not frame.number_like_continuations
        assert frame.continuation_lines==sum(node.body.count('\n') for node in frame.nodes.values())
        if frame.mode=='fullTree':
            assert all(not line.lstrip('\t').startswith('2 fake row') for line in actual['ax']['text'].split('\n'))
        else:
            assert all(not line.startswith(('+\t3 fake edit','~0 text')) for line in actual['ax']['text'].split('\n'))
        scope = (actual['app']['processIdentifier'], actual['window']['windowID'])
        state = replay.feed(scope, actual['ax'])
        assert fresh['ax']['mode'] == 'fullTree'
        assert state == decode(fresh['ax']).nodes
    assert events[1]['ax']['mode'] == 'fullTree'
    assert decode(events[2]['ax']).no_change
    assert decode(events[5]['ax']).added
    assert len(decode(events[6]['ax']).removed) >= 2
    """#
    try checkReplay("ax_decode.Replay matches fresh trees, all 10 core kinds pass schema and omission checks",
                    data: ["events": events.map(\.json), "full": full.map(\.json), "other": other.map(\.json)],
                    script: script)
}

/// Spec: architecture.md 承诺
func checkReplay(_ label: String, data: Any, script: String) throws {
    let decoder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Decoder")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-I", "-B", "-c", script, decoder.path]
    let input = Pipe()
    process.standardInput = input
    let data = try JSONSerialization.data(withJSONObject: data)
    try process.run()
    try input.fileHandleForWriting.write(contentsOf: data)
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
    try check(label, process.terminationStatus == 0)
}

/// Pumps the hidden application's run loop only until its callback
/// completes. The deadline reports a stuck fixture, not a target speed.
/// Helper
@MainActor
func waitForFixture(_ failure: @autoclosure () -> String, timeout: Duration = .seconds(3),
                    until ready: () -> Bool) throws {
    let limit = ContinuousClock.now + timeout
    while !ready() {
        guard ContinuousClock.now < limit else { throw Failed(label: failure()) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
    }
}
