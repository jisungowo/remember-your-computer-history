import AppKit
import Foundation
import RecorderCapture
import RecorderStore

/// Spec: capture.md 记录项, 不记什么
@MainActor
func inputChecks() throws -> [Event] {
    let fixture = Fixture(), sink = Sink()
    let window = fixture.window, editor = fixture.text
    let session = local(sink)
    try session.start(at: epoch)
    let fragment = "确认输入 🚀"
    editor.string = "sample: "
    try session.capture(window: window, target: editor, at: epoch)
    let end = (editor.string as NSString).length
    editor.insertText(fragment, replacementRange: NSRange(location: end, length: 0))
    try session.capture(window: window, target: editor, action: .textInput(fragment), at: epoch)
    let keyboard = sink.last?.body["keyboard"]
    try check("keyboard.text_input is a confirmed fragment independent of the final target value",
              sink.last?.kind == "keyboard.text_input" && sink.last?.body["ax"] == nil &&
              keyboard?["text"] == .string(fragment) &&
              keyboard?["target"]?["value"] == .string("sample: " + fragment) && keyboard?["keyEquivalent"] == nil)
    editor.setSelectedRange(NSRange(location: 0, length: 6))
    try session.capture(window: window, target: editor, at: epoch)
    let selected = sink.last
    try session.capture(window: window, target: editor, action: .submit, at: epoch)
    try check("input and selection carry no AX and leave the first submit self-contained",
              selected?.kind == "selection.changed" && selected?.body["ax"] == nil &&
              sink.last?.mode == "fullTree" && sink.last?.text?.contains(fragment) == true)
    let values = ["", "s", "🚀", "\t ", "missing-fragment"]
    for value in values {
        try session.capture(window: window, target: editor, action: .textInput(value), at: epoch)
    }
    try check("host fragments are preserved independently of length, whitespace and current value",
              sink.events.suffix(values.count).compactMap { $0.body["keyboard"]?["text"]?.text } == values)
    let count = sink.events.count
    let marked = "synthetic-marked"
    editor.setMarkedText(marked, selectedRange: NSRange(location: 0, length: 0),
                         replacementRange: NSRange(location: 0, length: 0))
    try session.capture(window: window, target: editor, action: .textInput(marked), at: epoch)
    let markedLeaked = try sink.contains(marked)
    try check("uncommitted marked text never becomes a text_input event",
              editor.hasMarkedText() && !markedLeaked && sink.events.count == count)
    editor.unmarkText()
    let secure = NSSecureTextField(frame: .zero)
    let secret = "synthetic-secure-input"
    secure.stringValue = secret
    window.contentView?.addSubview(secure)
    let before = sink.suppressed.count
    try session.capture(window: window, target: secure, action: .textInput(secret), at: epoch)
    let leaked = try sink.contains(secret)
    try check("explicit input on a secure field only increments suppression",
              !leaked && sink.suppressed.count == before + 1 && sink.events.count == count)
    secure.removeFromSuperview()
    try session.stop(at: epoch)
    var disabledRuns = [[String]]()
    for (content, actions) in [(false, true), (true, false)] {
        let off = Sink(), disabled = local(off, content: content, actions: actions)
        try disabled.start(at: epoch)
        try disabled.capture(window: window, target: editor, action: .textInput(fragment), at: epoch)
        try disabled.stop(at: epoch)
        disabledRuns.append(off.events.map(\.kind))
    }
    try check("text_input needs both content and action opt-in",
              disabledRuns == Array(repeating: ["session.started", "session.ended"], count: 2))
    return sink.events
}

/// Spec: capture.md 不记什么, 排除
@MainActor
func privacyChecks() throws -> [Event] {
    let fixture = Fixture()
    let text = fixture.text, window = fixture.window
    let sink = Sink(), session = local(sink, excluded: ["^closed-[0-9]+$"])
    try session.start(at: epoch)
    try session.capture(window: window, target: text, at: epoch)
    let reads = text.reads, count = sink.events.count
    let secure = NSSecureTextField(frame: NSRect(x: 0, y: 132, width: 100, height: 24))
    let secret = "SYNTHETIC-SECURE-SENTINEL"
    secure.stringValue = secret
    window.contentView?.addSubview(secure)
    try session.capture(window: window, target: text, action: .click(), at: epoch)
    try session.capture(window: window, target: secure, action: .shortcut(.returnKey), at: epoch)
    try session.capture(window: window, target: text, action: .drag(origin: secure), at: epoch)
    try check("secure sibling, target and drag origin suppress whole frames before reading ordinary values",
              sink.events.count == count && sink.suppressed == [epoch, epoch, epoch] && text.reads == reads)
    secure.removeFromSuperview()
    text.string = secret
    for title in ["Private Browsing", "InCoGnIto", "无痕浏览", "CLOSED-42"] {
        window.title = title
        try session.capture(window: window, target: text, action: .click(), at: epoch)
    }
    try check("private titles and case-insensitive user exclusions only end the window before",
              sink.events.count == count + 1 && sink.last?.kind == "local.front_ended" && sink.suppressed.count == 7 && text.reads == reads)
    window.title = "Fixture"
    let unrelated = Fixture()
    try session.capture(window: window, target: unrelated.text, action: .click(), at: epoch)
    try session.capture(window: window, target: text, action: .drag(origin: unrelated.button), at: epoch)
    try check("targets and drag endpoints cannot cross windows",
              sink.events.count == count + 1 && sink.suppressed.count == 9)
    text.string = "public"
    try session.capture(window: window, target: text, action: .click(), at: epoch)
    try check("first public frame after suppression has no private baseline",
              sink.events.suffix(2).map(\.kind) == ["window.changed", "mouse.click"] &&
              sink.events[sink.events.count - 2].mode == "fullTree" && session.status.suppressedEventCount == sink.suppressed.count)
    text.string = secret
    text.onRead = { [weak window] in window?.title = "Private Browsing" }
    let before = sink.events.count
    try session.capture(window: window, target: text, action: .submit, at: epoch)
    text.onRead = nil
    try check("title change during sampling discards the whole observation",
              sink.events.count == before && sink.suppressed.count == 10)
    window.title = "Fixture"
    secure.isHidden = true
    window.contentView?.addSubview(secure)
    try session.capture(window: window, target: text, action: .click(), at: epoch)
    secure.removeFromSuperview()
    text.setAccessibilitySubrole(.secureTextField)
    try session.capture(window: window, target: text, action: .click(), at: epoch)
    text.setAccessibilitySubrole(nil)
    try check("hidden secure field and custom AXSecureTextField subrole both suppress",
              sink.events.count == before && sink.suppressed.count == 12)
    window.setAccessibilityTitle("CLOSED-81")
    try session.capture(window: window, target: text, action: .click(), at: epoch)
    window.setAccessibilityTitle(nil)
    try check("an excluded AX title suppresses even with an ordinary window title",
              sink.events.count == before + 1 && sink.last?.kind == "local.front_ended" && sink.suppressed.count == 13)
    try session.stop(at: epoch)
    let leaked = try sink.contains(secret)
    try check("secure sentinel absent from every emitted field", !leaked)

    window.title = secret
    text.setSelectedRange(NSRange(location: 0, length: 9))
    text.setAccessibilityIdentifier(secret)
    fixture.button.title = secret
    window.setAccessibilityURL(URL(string: "https://example.invalid/" + secret))
    let baseline = text.reads
    let off = Sink(), noContent = local(off, content: false)
    try noContent.start(at: epoch)
    try noContent.capture(window: window, target: text, at: epoch)
    try noContent.capture(window: window, target: text, action: .shortcut(.returnKey), at: epoch)
    try noContent.capture(window: window, target: fixture.button, action: .drag(origin: text), at: epoch)
    try noContent.stop(at: epoch)
    let offLeak = try off.contains(secret)
    let choice = off.events.first { $0.kind == "selection.changed" }?.body["selection"]
    try check("content off keeps roles and range, omits all values, title, selection text and action content",
              !offLeak && baseline == text.reads && choice?["selectedRange"]?["length"] == .int(9) &&
              choice?["selectedText"] == nil && choice?["target"]?["value"] == nil &&
              choice?["target"]?["role"] == .string("AXTextArea"))
    let ignored = Sink(), unselected = local(ignored, selected: ["example.different"])
    try unselected.start(at: epoch)
    try unselected.capture(window: window, target: text, at: epoch)
    try unselected.stop(at: epoch)
    try check("unselected bundle gives no activity, reads or suppressions",
              ignored.events.map(\.kind) == ["session.started", "session.ended"] &&
              ignored.suppressed.isEmpty && text.reads == baseline)
    let gated = Sink(), disabled = local(gated, actions: false)
    try disabled.start(at: epoch)
    try disabled.capture(window: window, target: text, action: .click(), at: epoch)
    try disabled.capture(window: window, target: text, isFrontmost: false, at: epoch)
    try check("inactive app and disabled actions ignored before reading", gated.events.count == 1 &&
              gated.suppressed.isEmpty && text.reads == baseline)
    try disabled.stop(at: epoch)
    return off.events
}

/// Spec: privacy.md 产品选择
/// Spec: capture.md 能找回源头的线索
@MainActor
func urlChecks() throws -> [Event] {
    let fixture = Fixture(), sink = Sink(), marker = "SYNTHETIC-URL-MARKER"
    let session = local(sink)
    try session.start(at: epoch)
    fixture.window.setAccessibilityURL(URL(string: "https://example.invalid/path?page=2&api_key=" + marker))
    try session.capture(window: fixture.window, at: epoch)
    try check("URL keeps its query with the credential masked", sink.last?.body["window"]?["url"] ==
              .string("https://example.invalid/path?page=2&api_key=[REDACTED_SECRET]"))
    fixture.window.setAccessibilityURL(URL(string: "https://name:" + marker + "@example.invalid/path"))
    try session.capture(window: fixture.window, target: fixture.text, action: .click(), at: epoch)
    try session.stop(at: epoch)
    let leaked = try sink.contains(marker)
    try check("URL with user information is omitted", !leaked && sink.events.count == 4 &&
              sink.events[2].body["window"]?["url"] == nil)
    return sink.events
}

/// Spec: capture.md 记录项, 不记什么
@MainActor
func itemChecks() throws -> [Event] {
    let fixture = Fixture()
    let list = NSView(frame: NSRect(x: 0, y: 120, width: 250, height: 50))
    list.setAccessibilityElement(true)
    list.setAccessibilityRole(.list)
    fixture.window.contentView?.addSubview(list)
    let item = NSAccessibilityElement()
    item.setAccessibilityRole(.row)
    item.setAccessibilityParent(list)
    item.setAccessibilityWindow(fixture.window)
    item.setAccessibilityLabel("fixture-item-label")
    item.setAccessibilityValue("fixture-item-value")
    list.setAccessibilityChildren([item])
    list.setAccessibilitySelectedChildren([item])
    let sink = Sink(), session = local(sink)
    try session.start(at: epoch)
    try session.capture(window: fixture.window, target: list, at: epoch)
    guard case .array(let items) = sink.last?.body["selection"]?["selectedItems"] else {
        throw Failed(label: "list selection missing")
    }
    try check("selectedItems contains AX element descriptors", items.count == 1 &&
              items.first?["role"] == .string("AXRow") && items.first?["value"] == .string("fixture-item-value"))
    list.setAccessibilitySelectedChildren([])
    try session.capture(window: fixture.window, target: list, at: epoch)
    try check("clearing a list emits the target and omits empty selectedItems",
              sink.events.count == 4 && sink.last?.kind == "selection.changed" &&
              sink.last?.body["selection"]?["target"]?["role"] == .string("AXList") &&
              sink.last?.body["selection"]?["selectedItems"] == nil)
    list.setAccessibilitySelectedChildren([item])
    list.setAccessibilityChildren([])
    item.setAccessibilitySubrole(.secureTextField)
    let count = sink.events.count
    try session.capture(window: fixture.window, target: list, at: epoch)
    try check("secure selected item outside the children list suppresses the frame",
              sink.events.count == count && sink.suppressed.count == 1)
    item.setAccessibilitySubrole(nil)
    let protectedChild = NSAccessibilityElement()
    protectedChild.setAccessibilityWindow(fixture.window)
    protectedChild.setAccessibilityRole(.textField)
    protectedChild.setAccessibilitySubrole(.secureTextField)
    item.setAccessibilityChildren([protectedChild])
    try session.capture(window: fixture.window, target: list, action: .click(), at: epoch)
    try check("secure descendant of an off-tree selection also suppresses",
              sink.events.count == count && sink.suppressed.count == 2)
    item.setAccessibilityChildren([])
    try session.stop(at: epoch)
    let off = Sink(), metadata = local(off, content: false)
    try metadata.start(at: epoch)
    try metadata.capture(window: fixture.window, target: list, at: epoch)
    let leaked = try off.contains("fixture-item-")
    try check("content off also redacts selectedItems", !leaked &&
              off.last?.body["selection"]?["selectedItems"] == .array([.object(["role": .string("AXRow")])]))
    try metadata.stop(at: epoch)
    return sink.events + off.events
}

/// Spec: capture.md 没记到或只记到一部分
/// Spec: runtime.md 权限
@MainActor
func permissionChecks() throws {
    let fixture = Fixture(), sink = Sink()
    let denied = CapturePermissions(accessibilityTrusted: false, secureInput: false)
    let allowed = CapturePermissions(accessibilityTrusted: true, secureInput: false)
    var permissions = denied
    let session = local(sink, permissions: { permissions })
    func sample(_ action: CaptureAction? = nil, front: Bool = true) throws {
        try session.capture(window: fixture.window, target: fixture.text, action: action,
                            isFrontmost: front, at: epoch)
    }

    try session.start(at: epoch)
    for _ in 0..<100 { try sample() }
    try check("100 denied ticks produce one selected app activation, no suppression and no AX values",
              session.status.state == .degraded && session.status.reason == .accessibilityDenied &&
              sink.events.map(\.kind) == ["session.started", "app.activated"] &&
              sink.suppressed.isEmpty && fixture.text.reads == 0)
    for _ in 0..<100 { try sample(front: false) }
    try sample()
    let app: JSONValue = .object(["bundleIdentifier": .string(bundle), "name": .string("Synthetic"),
                                  "processIdentifier": .int(Int64(getpid()))])
    try check("degraded mode records only selected foreground edges with exact app-only payloads",
              sink.events.dropFirst().map(\.kind) == ["app.activated", "app.deactivated", "app.activated"] &&
              sink.events.dropFirst().allSatisfy { $0.own == ["app": app] } &&
              sink.suppressed.isEmpty && fixture.text.reads == 0)
    try sample(.submit)
    try check("an actual refused action is counted even without AX", sink.suppressed == [epoch])
    permissions = allowed
    try sample()
    try check("first permitted window is a full tree", session.status.state == .running &&
              session.status.reason == nil && sink.last?.kind == "window.changed" && sink.last?.mode == "fullTree")
    let count = sink.events.count, reads = fixture.text.reads
    permissions = .init(accessibilityTrusted: true, secureInput: true)
    for _ in 0..<100 { try sample() }
    try check("active secure input has a visible degradation reason and causes no idle writes",
              session.status.state == .degraded && session.status.reason == .secureInputActive &&
              fixture.text.reads == reads && sink.events.count == count && sink.suppressed.count == 1)
    try sample(.click())
    try sample(.submit)
    try check("each blocked explicit action is counted once", sink.suppressed.count == 3)
    permissions = .init(accessibilityTrusted: true, secureInput: nil)
    for _ in 0..<100 { try sample() }
    try check("unknown secure input fails closed and does not count ticks",
              session.status.reason == .secureInputUnknown && sink.events.count == count &&
              fixture.text.reads == reads && sink.suppressed.count == 3)
    permissions = allowed
    fixture.text.onRead = { permissions = denied }
    try sample(.click())
    fixture.text.onRead = nil
    try check("mid-read revocation discards frame and updates status",
              session.status.reason == .accessibilityDenied && session.status.permissions == denied &&
              sink.events.count == count && sink.suppressed.count == 4)
    for _ in 0..<100 { try sample() }
    try check("remaining in the same app after revocation invents no foreground edge",
              sink.events.count == count && sink.suppressed.count == 4)
    permissions = allowed
    try sample()
    try check("trust restoration alone does not change the window", sink.events.count == count)
    try sample(.click())
    try check("permission gaps never bridge a diff", sink.events.count == count + 1 &&
              sink.last?.kind == "mouse.click" && sink.last?.mode == "fullTree")
    permissions = denied
    try sample()
    try check("later AX revocation degrades again, counts match",
              session.status.state == .degraded && session.status.reason == .accessibilityDenied &&
              session.status.suppressedEventCount == 4 && session.status.suppressedEventCount == sink.suppressed.count)
    try session.stop(at: epoch)

    let off = Sink(), unselected = local(off, selected: ["example.ignored"], permissions: { denied })
    try unselected.start(at: epoch)
    try unselected.capture(window: fixture.window, at: epoch)
    try unselected.stop(at: epoch)
    try check("degraded mode never publishes unselected app metadata",
              off.events.map(\.kind) == ["session.started", "session.ended"] && off.suppressed.isEmpty)

    let gated = Sink(), guarded = local(gated, permissions: { permissions })
    permissions = .init(accessibilityTrusted: false, secureInput: true)
    try guarded.start(at: epoch)
    for _ in 0..<100 { try guarded.capture(window: fixture.window, at: epoch) }
    try check("secure input takes precedence over app-level fallback and blocks only one actual entry",
              guarded.status.reason == .secureInputActive && gated.events.count == 1 && gated.suppressed == [epoch])
    try guarded.stop(at: epoch)

    let protected = Fixture("Private window"), redacted = Sink()
    let limited = local(redacted)
    try limited.start(at: epoch)
    for _ in 0..<100 {
        try limited.capture(window: protected.window, target: protected.text, at: epoch)
    }
    try check("one private window transition over 100 polls causes one suppression and no control reads",
              redacted.suppressed == [epoch] && protected.text.reads == 0 && redacted.events.count == 1)
    try limited.capture(window: protected.window, target: protected.text, action: .submit, at: epoch)
    try check("protected action is counted separately from window entry", redacted.suppressed.count == 2)
    try limited.stop(at: epoch)

    permissions = allowed
    let duringWrite = Sink(), guardedWrite = local(duringWrite, permissions: { permissions })
    duringWrite.onAppend = { kind in
        if kind == "local.interface_snapshot" { permissions = denied }
    }
    fixture.text.setSelectedRange(NSRange(location: 0, length: 3))
    try guardedWrite.start(at: epoch)
    try guardedWrite.capture(window: fixture.window, target: fixture.text, at: epoch)
    try check("revocation between a window and its selection blocks the second write",
              guardedWrite.status.reason == .accessibilityDenied && duringWrite.suppressed == [epoch] &&
              duringWrite.events.map(\.kind) == ["session.started", "local.interface_snapshot"])
    try guardedWrite.stop(at: epoch)
}

/// Spec: capture.md 没记到或只记到一部分
/// Spec: product.md 承诺和目标
@MainActor
func failureChecks() throws {
    let sink = Sink(), invalid = local(sink, excluded: ["["])
    do {
        try invalid.start(at: epoch)
        throw Failed(label: "invalid exclusion accepted")
    } catch CaptureError.invalidExclusionPattern {}
    try check("invalid exclusion prevents session start", sink.events.isEmpty && invalid.status.state == .stopped)
    let refused = local(sink)
    sink.fail = true
    do {
        try refused.start(at: epoch)
        throw Failed(label: "failed session start did not throw")
    } catch Sink.Failure.simulated {}
    sink.fail = false
    try refused.stop(at: epoch)
    try check("a failed start cannot create an orphan session.ended",
              sink.events.isEmpty && refused.status.state == .stopped && refused.status.reason == .sinkFailure)
    let session = local(sink), fixture = Fixture()
    try session.start(at: epoch)
    sink.fail = true
    do {
        try session.capture(window: fixture.window, at: epoch)
        throw Failed(label: "sink error swallowed")
    } catch Sink.Failure.simulated {}
    sink.fail = false
    try session.capture(window: fixture.window, at: epoch)
    try check("failed write latches degradation and cannot advance counts or diff",
              session.status.reason == .sinkFailure && session.status.eventCount == 1 && sink.events.count == 1)
    try session.stop(at: epoch)
    let suppressed = Sink(), restricted = local(suppressed)
    try restricted.start(at: epoch)
    fixture.window.title = "Private Browsing"
    suppressed.fail = true
    do {
        try restricted.capture(window: fixture.window, at: epoch)
        throw Failed(label: "suppression error swallowed")
    } catch Sink.Failure.simulated {}
    suppressed.fail = false
    try check("failed suppression is not counted", restricted.status.reason == .sinkFailure &&
              restricted.status.suppressedEventCount == 0 && suppressed.suppressed.isEmpty)
    try restricted.stop(at: epoch)

    let during = Sink(), interruptible = local(during)
    fixture.window.title = "Fixture"
    try interruptible.start(at: epoch)
    fixture.text.onRead = { interruptible.pause() }
    try interruptible.capture(window: fixture.window, target: fixture.text, at: epoch)
    fixture.text.onRead = nil
    try check("pause inside a control callback discards the in-flight frame",
              interruptible.status.state == .paused && during.events.count == 1 && during.suppressed.isEmpty)
    interruptible.resume()
    try interruptible.capture(window: fixture.window, target: fixture.text, at: epoch)
    try check("resume after interruption re-establishes a full tree", during.last?.mode == "fullTree")
    try interruptible.stop(at: epoch)

    let bounded = Sink(), limited = local(bounded)
    let group = NSView(frame: .zero)
    group.setAccessibilityElement(true)
    group.setAccessibilityRole(.group)
    fixture.window.contentView?.addSubview(group)
    let chain = (0..<70).map { _ in NSAccessibilityElement() }
    for node in chain { node.setAccessibilityRole(.group) }
    for (parent, child) in zip(chain, chain.dropFirst()) { parent.setAccessibilityChildren([child]) }
    group.setAccessibilityChildren([chain[0]])
    try limited.start(at: epoch)
    try limited.capture(window: fixture.window, at: epoch)
    try check("deep tree preserves the initial state through its last group",
              bounded.last?.kind == "local.interface_snapshot" && bounded.last?.mode == "fullTree" &&
              bounded.last?.text?.contains(String(repeating: "\t", count: 71)) == true && bounded.suppressed.isEmpty)
    group.removeFromSuperview()
    try limited.capture(window: fixture.window, target: fixture.button, action: .click(), at: epoch)
    try check("the next action supplies a full base without inventing a window switch",
              bounded.last?.kind == "mouse.click" && bounded.last?.mode == "fullTree" && bounded.events.count == 3)
    try limited.stop(at: epoch)
}
