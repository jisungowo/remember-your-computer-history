import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Foundation
import RecorderStore

/// Fixed labels for the health record. No text, position or identity.
package enum PinCheck: String, CaseIterable {
    case tapFailed, tapDisabled
    // At the press, on the reader's own thread.
    case pinned, pinMiss, pinSecure, pinTitle, pinSite, pinSlow
    // Delivered to a remote control tool as well as to the clicked window.
    case copied
    // After the release, compared with the full observation.
    case pinUsed, matched, kept, keptPlain
    case dropSecure, dropPermission, dropExpired
    // A press on an application that is not recorded.
    case outOfScope
    case scrolled
    // Typed runs and commands, without any key or text.
    case typed, typedUnread, command, dropUnreviewed
    // A selection announced by a control other than the focused one.
    case listSelection
    // Text selected in the announcing control, and a window that came to
    // the front, each read without waiting for the full observation.
    case textSelection, windowRead
    // The highlighted word of an input method, or one left out because the
    // application being typed into may not be recorded.
    case candidate, candidateBlocked
}

/// What was under the pointer when the button went down. The application
/// may replace that control, page or window before the main run loop can
/// look at it, so a later hit test is not evidence of the target.
struct PressPin: @unchecked Sendable {
    let app: AppInfo
    let element: AXUIElement
    let window: AXUIElement?
    // False for a menu or other control that names no window of its own.
    // The focused window then only supplies the title and site checks.
    let owned: Bool
    let title: String?
    var clues: SourceClues?
    let fields: Element
    var url: String? { clues?.url }
    // An input method is still composing in this editor.
    var composing = false
    // Parts of the control or the window that are left out, and why.
    var missing: [MissingPart] = []
    // A field for a password. The full observation does not go near it.
    var secret = false
    // The system did not say whose window took the press. Nothing is known
    // but the press itself.
    var unnamed = false
    // Website rules apply, and neither the control nor the window of the
    // browser named an address. The page beside it has to be read first.
    var unplaced = false
    // A page that this window was seen to hold does not answer any more.
    var moved = false
    // Where the first key goes in.
    var caret: NSRange?

    /// A press or a release whose receiver nobody could name.
    static func unknown(_ parts: [String]) -> PressPin {
        var pin = PressPin(app: AppInfo(bundle: "", name: "", pid: 0), element: AXUIElementCreateSystemWide(), window: nil, owned: false,
                           title: nil, clues: nil, fields: [:])
        pin.unnamed = true
        pin.missing = parts.map { MissingPart($0, .unknown) }
        return pin
    }

    /// The Dock and input methods have no document of their own to review.
    var attached: Bool { app.attached }
    var plain: Element { fields.filter { $0.key == "role" || $0.key == "subrole" } }

    func with(value: String?) -> PressPin {
        var fields = fields
        fields["value"] = value
        var pin = PressPin(app: app, element: element, window: window, owned: owned, title: title, clues: clues, fields: fields)
        pin.composing = composing
        pin.missing = missing
        pin.secret = secret
        pin.unplaced = unplaced
        pin.moved = moved
        pin.unnamed = unnamed
        return pin
    }
}

/// A completed gesture, command or typed run whose target was read at
/// the press or at the first key.
struct PinnedAction: @unchecked Sendable {
    enum Kind { case click, contextMenu, drag(PressPin), command(String), text(String, delivered: String), field(EditorDelta), selection([Element]),
                     selectedText(String, NSRange?), window, scroll(ScrollRun) }
    let stamp: UInt64
    let pin: PressPin
    let kind: Kind
    let button: CaptureAction.Button
    let modifiers: [CaptureAction.Modifier]
    let count: Int
    let pointerWindow: Int64
    let facts: RecordFacts
    /// When the last part of it was observed.
    var time: Date { (facts.until ?? facts.seen).date }

    var ends: [PressPin] { if case .drag(let end) = kind { return [end] } else { return [] } }
    /// A gesture normally comes with what it left on the screen.
    var showsInterface: Bool {
        isGesture && !pin.attached && !pin.unnamed
    }
    var isGesture: Bool {
        switch kind {
        case .click, .contextMenu, .drag: return true
        default: return false
        }
    }
    var isInput: Bool {
        switch kind {
        case .field, .selection, .selectedText, .window: return false
        default: return true
        }
    }
    var isText: Bool { if case .text = kind { return true } else { return false } }
    /// None is a gesture the regular observer could also hold. They wait
    /// for their window's review and are never reduced to a role.
    var needsReview: Bool {
        switch kind {
        case .selection, .selectedText, .window, .text, .field: return true
        case .click, .contextMenu, .drag, .command, .scroll: return false
        }
    }
}

/// The pages of each window, as the full observation last found them.
final class KnownPages: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [(window: AXUIElement, pages: [AXUIElement])] = []
    func learn(_ window: AXUIElement, _ pages: [AXUIElement]) {
        lock.withLock {
            held.removeAll { $0.window == window }
            held.append((window, pages))
            if held.count > 64 { held.removeFirst() }
        }
    }
    func pages(of window: AXUIElement) -> [AXUIElement] { lock.withLock { held.first { $0.window == window }?.pages ?? [] } }
}

/// Reads a press on a dedicated thread. A long tree scan on the main run
/// loop delays the regular observer's hit test, and a window change
/// retires it altogether. Neither may lose a click or change its target.
/// Ports are listen-only and limited to the selected applications' PIDs.
final class PressPins: @unchecked Sendable {
    struct Policy: @unchecked Sendable {
        let configuration: CaptureConfiguration
        let titles: TitlePolicy
        func websites(for bundle: String) -> WebsiteScope? { configuration.websites(for: bundle) }
        func requiresPage(_ bundle: String) -> Bool { websites(for: bundle)?.requiresPage == true }
    }
    struct Sample: Sendable {
        let type: CGEventType
        let point: CGPoint
        let flags: CGEventFlags
        let count: Int
        let pointerWindow: Int64
        var handler: Int64 = 0
        /// The process that receives the event. A port for the whole session
        /// carries this, but neither of the two window numbers.
        var target: pid_t { pid_t(truncatingIfNeeded: facts.target) }
        let facts: EventFacts
        var stamp: UInt64 { facts.stamp }
    }
    struct Key: Sendable {
        let code: Int
        let flags: CGEventFlags
        /// The character of the active layout, and the one in the event.
        let text, delivered: String
        let repeated: Bool
        let facts: EventFacts
        var stamp: UInt64 { facts.stamp }

        /// Named commands only. The layout's own character is used for a
        /// Command chord, since the AppKit conversion needs the main thread.
        var command: String? {
            switch code {
            case kVK_Return: return "return"
            case kVK_Escape: return "escape"
            case kVK_Tab: return "tab"
            case kVK_Delete: return "delete"
            case kVK_LeftArrow: return "left_arrow"
            case kVK_RightArrow: return "right_arrow"
            case kVK_DownArrow: return "down_arrow"
            case kVK_UpArrow: return "up_arrow"
            default:
                guard flags.contains(.maskCommand), text.utf8.count == 1, let byte = text.utf8.first,
                      (65...90).contains(byte) || (97...122).contains(byte) else { return nil }
                return flags.contains(.maskShift) ? text.uppercased() : text.lowercased()
            }
        }
    }
    private enum Veto: Error {
        case miss, secure, title, site, slow, focused, cancelled
        // Secure input is on, whatever the control is.
        case guarded
    }
    // The last reading failed without any rule refusing it.
    private var missed = false
    private enum Place {
        // A point names the process that draws it, which can be a guest
        // inside the window of the application that is recorded.
        // The focus as it was when the key arrived, or as it is now.
        case point(CGPoint, by: pid_t), focus(AXUIElement?), control(AXUIElement), text(AXUIElement), window(AXUIElement?)
        // Where a gesture that is still going on began.
        case held(AXUIElement)
        var isFocus: Bool { if case .focus = self { return true } else { return false } }
        var isPoint: Bool { if case .point = self { return true } else { return false } }
    }
    private final class Entry: @unchecked Sendable {
        let done = PressHandoff.Completion()
        var pin: PressPin?
    }
    private struct Press {
        let app: AppInfo?
        let facts: EventFacts, point: CGPoint, button: CaptureAction.Button
        let flags: [CaptureAction.Modifier], count: Int, pointerWindow: Int64
        /// For a control that the application did not give out.
        var unread: PressPin?
    }
    /// Where the system says that an event went.
    private enum Receiver {
        /// The application whose window it is, and the process that draws the point.
        case app(AppInfo, by: pid_t, window: Int64)
        /// Nobody says. Every window that could be meant may be recorded.
        case unknown
        /// Not recorded, or perhaps not to be.
        case elsewhere
    }

    /// Default straight-line distance from which a press and release is a
    /// drag rather than a click.
    static let dragDistance = 6.0
    /// By default a typed run is closed after this long without
    /// another edit, or at once on a press or a named command.
    static let typingPause = 0.75
    /// By default a list is read once its notifications settle.
    static let selectionPause = 0.25
    /// By default selected text is read after this long without
    /// another change to it.
    static let textPause = 0.5
    /// Chromium answers a question about a point from a guess, and asks the
    /// page itself only then. The same question has the real answer shortly
    /// afterwards.
    private static let secondLooks: [UInt32] = [25_000, 35_000]
    /// Longer typing without a pause is written in parts, in microseconds, so
    /// that a row is never far from where it was observed.
    nonisolated(unsafe) static var typingSpan: Int64 = 60_000_000
    private static let textLimit = 100_000
    private static let itemLimit = 64
    private static let mouseMask: CGEventMask = [
        CGEventType.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp
    ].reduce(0) { $0 | (CGEventMask(1) << $1.rawValue) }

    private static let wheelMask: CGEventMask = 1 << CGEventType.scrollWheel.rawValue
    /// A gesture and the glide after it leave no longer gap than this.
    static let scrollPause = 0.35

    private let policy: Policy
    // Synthetic checks run every step in order on the caller's thread.
    private let work: DispatchQueue?
    /// What the keys go by is looked at here, at once. The other queue can be
    /// behind, and by then another window or field may have the focus.
    private let gate: DispatchQueue?
    /// Which process the system finds at a point. The checks supply answers.
    var processAt: (CGPoint) -> pid_t? = PressPins.process
    /// And what the window list has there, from front to back.
    var windowsAt: (CGPoint) -> [(pid: pid_t, layer: Int, number: Int64)] = PressPins.windows
    /// Whether secure input is on. Then nothing about keys is read.
    private let secure: () -> Bool
    private let ready: @MainActor @Sendable () -> Void
    private let report: @MainActor @Sendable (PinCheck) -> Void
    private let pasting: @MainActor @Sendable () -> Void
    private let lock = NSLock()
    private let handoff = PressHandoff()
    private var entries: [UInt64: Entry] = [:]
    private var order: [UInt64] = []
    private var finished: [PinnedAction] = []
    // One per queued text key until processed, and one per open run
    // through publication. A zero means there is no earlier typing to
    // settle before the regular observer handles a click or command.
    private var pendingText = 0
    private var stopped = false
    // A closing drain has a time limit. A blocked request can return
    // after stop(), even after the session starts a new press reader.
    private var active: Bool { lock.withLock { !stopped } }
    private var watched = Set<pid_t>()
    // Every observed application by process, for a press seen in the session.
    private var observed: [pid_t: AppInfo] = [:]
    private var observedWhileActive: [pid_t: AppInfo]? { lock.withLock { stopped ? nil : observed } }
    // Candidate lists of input methods. Other processes announce them again.
    private var candidateLists = Set<String>()
    // Confined to the reading queue.
    // By the port that reported it. Zero is the whole session.
    private var pressed: [pid_t: Press] = [:]
    private struct Run {
        let pin: PressPin?
        var buffer = TypedTextBuffer(), delivered = "", first: EventFacts, last: EventFacts, generation: UInt64 = 0
    }
    private var runs: [pid_t: Run] = [:]
    /// By port, like a press. Without a pin the events are only counted.
    private var scrolls: [pid_t: (pin: PressPin?, run: ScrollRun, generation: UInt64)] = [:]
    private var lists: [(element: AXUIElement, pid: pid_t)] = []
    private struct Word {
        let front: AppInfo, focus: AXUIElement?
        var allowed: Bool, time: Moment, reading: (pin: PressPin, items: [Element])?
    }
    private var words: [pid_t: Word] = [:]
    private var unopened: [pid_t: UInt64] = [:]
    private var texts: [(element: AXUIElement, generation: UInt64)] = []
    private var generation: UInt64 = 0
    // Confined to the main thread.
    private var keys = false
    private var taps: [pid_t: (app: AppInfo, remove: @Sendable () -> Void)] = [:]
    private var session: (@Sendable () -> Void)?

    private let known: KnownPages

    init(policy: Policy, inline: Bool = false, known: KnownPages = KnownPages(), ready: @escaping @MainActor @Sendable () -> Void,
         report: @escaping @MainActor @Sendable (PinCheck) -> Void, pasting: @escaping @MainActor @Sendable () -> Void = {}, secure: (() -> Bool)? = nil) {
        self.pasting = pasting
        self.policy = policy
        self.known = known
        self.secure = secure ?? (inline ? { false } : { Self.secureInput })
        work = inline ? nil : DispatchQueue(label: "recorder.press", qos: .userInteractive)
        gate = inline ? nil : DispatchQueue(label: "recorder.press.gate", qos: .userInteractive)
        self.ready = ready
        self.report = report
    }

    deinit {
        for tap in taps.values { tap.remove() }
        session?()
    }

    @MainActor
    func sync(_ apps: [AppInfo], keys: Bool) {
        if keys != self.keys {
            for tap in taps.values { tap.remove() }
            taps.removeAll()
            self.keys = keys
        }
        let live = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        observe(live)
        // A port of one application misses the menu bar items that Control
        // Center shows, and a view drawn inside another window reports its
        // clicks under the wrong name. With every application in scope, one
        // port sees each press once.
        let wheel = policy.configuration.recordActions && policy.configuration.settlesBursts ? Self.wheelMask : 0
        if session == nil, work != nil, policy.configuration.recordActions, policy.configuration.everyApplication,
           policy.configuration.settlesBursts {
            session = PressThread.install(pid: nil, mask: Self.mouseMask | wheel, disabled: { [weak self] in self?.note(.tapDisabled) }) {
                [weak self] type, event in self?.receive(type, event, app: nil)
            }
            for tap in taps.values { tap.remove() }
            taps.removeAll()
        }
        let mouse = session == nil && policy.configuration.recordActions ? Self.mouseMask | wheel : 0
        for (pid, tap) in taps where live[pid] != tap.app {
            tap.remove()
            taps[pid] = nil
        }
        for (pid, app) in live where taps[pid] == nil {
            let mask = mouse | (keys && (!app.isDock || app.tolerating != nil) ? 1 << CGEventType.keyDown.rawValue : 0)
            guard mask != 0 else { continue }
            let remove = PressThread.install(pid: pid, mask: mask, disabled: { [weak self] in
                self?.note(.tapDisabled)
            }) { [weak self] type, event in self?.receive(type, event, app: app) }
            if let remove { taps[pid] = (app, remove) } else { report(.tapFailed) }
        }
        // The host of a save panel receives the clicks on it.
        let pids = Set(taps.filter { !$0.value.app.drawsForOthers }.keys)
        lock.withLock { watched = pids }
    }

    func observe(_ apps: [pid_t: AppInfo]) { lock.withLock { observed = apps } }

    @MainActor
    func stop() {
        lock.withLock {
            stopped = true
            entries.removeAll()
            order.removeAll()
            finished.removeAll()
        }
        handoff.stop()
        for tap in taps.values { tap.remove() }
        taps.removeAll()
        session?()
        session = nil
    }

    /// Everything completed so far, oldest first. With `closing`, also end
    /// open typed runs and scroll gestures. A text barrier waits only
    /// when a key or a run could still precede the current event.
    @MainActor
    func take(closing: Bool = false, waitingForText: Bool = false) -> [PinnedAction] {
        let shouldWait = closing || (waitingForText && lock.withLock { pendingText > 0 })
        if shouldWait, let work, let gate {
            let done = PressHandoff.Completion()
            // Behind whatever has arrived on both queues.
            gate.async { [self] in
                work.async { [self] in
                    if closing { closeRuns(); closeScrolls() }
                    handoff.finish(done)
                }
            }
            _ = handoff.wait(for: done, until: .now() + .milliseconds(200))
        } else if closing { closeRuns(); closeScrolls() }
        return lock.withLock {
            defer { finished.removeAll() }
            return finished
        }
    }

    /// For the synthetic checks: as if a reading took that long.
    func hold(_ seconds: TimeInterval) { work?.async { Thread.sleep(forTimeInterval: seconds) } }

    private func closeRuns() {
        for pid in runs.keys.sorted() { closeRun(pid) }
    }

    private func closeScrolls() {
        for port in scrolls.keys.sorted() { closeScroll(port) }
    }

    private func finish(_ action: PinnedAction) {
        let first: Bool = lock.withLock {
            guard !stopped else { return false }
            finished.append(action)
            return finished.count == 1
        }
        if first { onMain { [ready] in ready() } }
    }

    /// The main observer may reach an event a moment before its reading
    /// is complete. Waiting briefly is cheaper than a second hit test.
    @MainActor
    func pin(for stamp: UInt64) -> PressPin? {
        guard let entry = lock.withLock({ entries[stamp] }),
              handoff.wait(for: entry.done, until: .now() + .milliseconds(400)) else { return nil }
        return lock.withLock { stopped ? nil : entry.pin }
    }

    private func note(_ check: PinCheck) {
        onMain { [report] in report(check) }
    }

    /// In the order in which it arrived.
    private func queue(_ step: @escaping @Sendable () -> Void) {
        if let work, let gate { gate.async { work.async(execute: step) } } else { step() }
    }

    private func onMain(_ body: @escaping @MainActor @Sendable () -> Void) {
        if work == nil {
            if active { MainActor.assumeIsolated(body) }
        } else {
            DispatchQueue.main.async { [weak self] in
                guard self?.active == true else { return }
                body()
            }
        }
    }

    /// Without an application the event was seen in the whole session.
    func receive(_ type: CGEventType, _ event: CGEvent, app: AppInfo?) {
        if type == .keyDown {
            // A tool can put its text there, paste it and put back what was there, all in a moment.
            if event.getIntegerValueField(.keyboardEventKeycode) == 9, event.flags.contains(.maskCommand) { onMain { [pasting] in pasting() } }
            if let app { receive(Key(event), app: app) }
        } else if type == .scrollWheel { receive(Wheel(event), app: app) } else { receive(Sample(event, type: type), app: app) }
    }

    private func receive(_ wheel: Wheel, app: AppInfo?) {
        guard policy.configuration.recordActions, active else { return }
        queue { [self] in scroll(wheel, app: app) }
    }

    private func scroll(_ wheel: Wheel, app named: AppInfo?) {
        guard active else { return }
        let port = named?.pid ?? 0
        generation &+= 1
        let current = generation
        // A gesture and its glide stay with their window, wherever the
        // pointer has gone.
        var pin: PressPin??
        if let open = scrolls[port], !open.run.continues(with: wheel) || !open.run.lasts(until: wheel) {
            if open.run.continues(with: wheel) { pin = .some(open.pin) }
            closeScroll(port)
        }
        if scrolls[port] == nil {
            let pin = pin ?? scrolled(wheel, app: named)
            scrolls[port] = (pin, ScrollRun(wheel), current)
        } else {
            scrolls[port]?.run.add(wheel)
            scrolls[port]?.generation = current
        }
        let end: @Sendable () -> Void = { [weak self] in
            guard let self, self.scrolls[port]?.generation == current else { return }
            self.closeScroll(port)
        }
        (work ?? .main).asyncAfter(deadline: .now() + Self.scrollPause, execute: end)
    }

    /// The window that got the wheel. The system has to name the process at
    /// the pointer, that process has to be the event's own target, and the
    /// control there has to name its window. The focused window never stands
    /// in for it. Nil leaves the scroll out.
    private func scrolled(_ wheel: Wheel, app named: AppInfo?) -> PressPin? {
        guard let apps = observedWhileActive else { return nil }
        let target = pid_t(truncatingIfNeeded: wheel.facts.target)
        // The pointer may supply a missing target but cannot override an
        // explicit one. Leave a known excluded process (including this app)
        // out before listing windows or asking the main thread for an AX hit.
        if named == nil, target != 0, apps[target] == nil { note(.outOfScope); return nil }
        let answer = named?.pid ?? owner(at: wheel.point, windowsAt(wheel.point))
        guard let app = named ?? apps[target] ?? (target == 0 ? answer.flatMap { apps[$0] } : nil) else { note(.outOfScope); return nil }
        if answer == app.pid {
            if let pin = resolve(app, at: .point(wheel.point, by: app.pid)) {
                if pin.owned { return pin }
            } else if !missed { return nil } // A rule leaves this window out.
        }
        // Some window of this application. Nothing about it is written, so only
        // a rule that needs its title or its page has to be told.
        guard policy.titles.exclusions.isEmpty, !policy.requiresPage(app.bundle) else { note(.outOfScope); return nil }
        return PressPin(app: app, element: AXUIElementCreateApplication(app.pid), window: nil, owned: false, title: nil, clues: nil, fields: [:])
    }

    private func closeScroll(_ port: pid_t) {
        guard active, let open = scrolls.removeValue(forKey: port), var pin = open.pin else { return }
        if pin.window != nil, case .refused = again(pin, as: .held(pin.element)) { return }
        // Another window can have come under a pointer that did not move.
        if pin.window != nil, open.run.starts > 1,
           resolve(pin.app, at: .point(open.run.last.point, by: pin.app.pid)) == nil, !missed { return }
        let run = open.run
        note(.scrolled)
        pin.missing = pin.window == nil ? [MissingPart("window", .unknown)] : []
        finish(PinnedAction(stamp: run.first.facts.stamp, pin: pin, kind: .scroll(run), button: .left, modifiers: [], count: 0,
                            pointerWindow: 0, facts: run.facts))
    }

    /// Retain only the native identifier, never an AppKit object or a
    /// mutable answer. The producer finishes with the reference before
    /// handing it to the serial reading queue, which verifies it again.
    private struct ElementRef: @unchecked Sendable {
        let value: AXUIElement
    }

    /// Where a key went, and whether keys may be recorded there.
    private struct Standing: Sendable {
        private let reference: ElementRef?
        let open: Bool
        var focus: AXUIElement? { reference?.value }

        init(focus: AXUIElement?, open: Bool) {
            reference = focus.map(ElementRef.init)
            self.open = open
        }
    }

    private func receive(_ key: Key, app: AppInfo) {
        let name = key.command
        let text = name == nil && policy.configuration.recordKeyboardText
        let accepted = lock.withLock {
            guard !stopped else { return false }
            if text { pendingText += 1 }
            return true
        }
        guard accepted else { return }
        let step: @Sendable (Standing?) -> Void = { [self] standing in
            defer { if text { lock.withLock { pendingText -= 1 } } }
            guard let standing, active else { return }
            if let name { command(name, key, app: app, at: standing) } else { type(key, app: app, at: standing) }
        }
        guard let work, let gate else { return step(standing(app)) }
        gate.async { [self] in
            guard active else { return step(nil) }
            let standing = standing(app)
            work.async { step(standing) }
        }
    }

    /// Whether a rule could withhold a window or a page of this application.
    private func isWatched(_ app: AppInfo) -> Bool { !policy.titles.anyTitle(of: app) || policy.websites(for: app.bundle) != nil }

    /// A few questions about this moment. What cannot be answered is left to
    /// the reading, which asks everything again.
    private func standing(_ app: AppInfo) -> Standing {
        let focus = focus(app)
        guard !secure(), focus.map(isPassword) != true else { return Standing(focus: focus, open: false) }
        guard isWatched(app), let focus, let window = element(focus, kAXWindowAttribute) ?? element(AXUIElementCreateApplication(app.pid), kAXFocusedWindowAttribute)
        else { return Standing(focus: focus, open: true) }
        return Standing(focus: focus, open: !isRefused(window, app: app))
    }

    private func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        guard active else { return nil }
        AXUIElementSetMessagingTimeout(element, 0.2)
        var raw: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &raw) == .success ? raw : nil
    }
    private func element(_ element: AXUIElement, _ name: String) -> AXUIElement? {
        attribute(element, name).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }

    /// By its title, its identifier, its address and the pages it was seen to hold.
    private func isRefused(_ window: AXUIElement, app: AppInfo) -> Bool {
        if let title = attribute(window, kAXTitleAttribute) as? String, policy.titles.isPrivate(title, app: app) { return true }
        if TitlePolicy.isPrivate(identifier: attribute(window, kAXIdentifierAttribute) as? String, app: app) { return true }
        guard let scope = policy.websites(for: app.bundle) else { return false }
        let named = [kAXURLAttribute, kAXDocumentAttribute].compactMap { attribute(window, $0) }.map(SourceClues.address)
        let shown = known.pages(of: window).compactMap { attribute($0, kAXURLAttribute) }.map(SourceClues.address)
        return shown.isEmpty ? !named.isEmpty && !scope.permits(page: nil, window: named) : shown.contains { !scope.permits(page: $0, window: named) }
    }

    private func command(_ name: String, _ key: Key, app: AppInfo, at standing: Standing) {
        closeRun(app.pid)
        guard standing.open else { note(.pinSecure); return }
        // A held key is one action, except where it deletes or steps. Each
        // repetition then changes the text or the place, and all of
        // them are kept.
        let stepping = name == "delete" || name.hasSuffix("_arrow")
        guard policy.configuration.recordKeyboard, !key.repeated || (stepping && (policy.configuration.settlesBursts || (app.surface && app.tolerating != nil))),
              let pin = resolve(app, at: .focus(standing.focus)) ?? unread(app) else { return }
        note(.command)
        var flags = CaptureAction.modifiers(key.flags)
        if name.hasSuffix("_arrow"), key.flags.contains(.maskSecondaryFn) { flags.append(.function) }
        finish(PinnedAction(stamp: key.stamp, pin: pin, kind: .command(name), button: .left, modifiers: flags,
                            count: 0, pointerWindow: 0, facts: RecordFacts(.keyboard, [key.facts])))
    }

    /// Command W can close the window, or end the application, before its
    /// focus is read. The key alone is still an action, where no rule could have withheld that window.
    private func unread(_ app: AppInfo) -> PressPin? {
        guard app.tolerating != nil, missed, policy.titles.anyTitle(of: app),
              !policy.requiresPage(app.bundle) else { return nil }
        var pin = PressPin(app: app, element: AXUIElementCreateApplication(app.pid), window: nil, owned: false,
                           title: nil, clues: nil, fields: [:])
        pin.missing = [MissingPart("window", .readFailed), MissingPart("target", .readFailed)]
        return pin
    }

    /// A click that a browser does not explain can be in a private window. That
    /// there was one is all that is said.
    private func nameless(_ parts: [String], of app: AppInfo) -> PressPin? {
        guard app.tolerating != nil, missed else { return nil }
        guard policy.titles.exclusions.isEmpty, !policy.requiresPage(app.bundle) else { note(.outOfScope); return nil }
        return .unknown(parts)
    }

    private func type(_ key: Key, app: AppInfo, at standing: Standing) {
        guard policy.configuration.recordKeyboardText,
              key.flags.intersection([.maskCommand, .maskControl]).isEmpty,
              let text = TypedText.visible(key.text) else { return }
        guard standing.open else { closeRun(app.pid); note(.typedUnread); return }
        generation &+= 1
        let current = generation
        // One run, one emitter and one control. A later change of focus can
        // neither move the text to another control nor discard it.
        if let open = runs[app.pid] {
            if !open.last.sameEmitter(as: key.facts) || open.pin?.element != standing.focus ||
                key.facts.seen.tick - open.first.seen.tick >= Self.typingSpan { closeRun(app.pid) }
            // Another tab or page can come and go under the same control. Each
            // key then has to be allowed by itself, and the run ends here.
            else if let pin = open.pin, isWatched(app), case .refused = again(pin) { closeRun(app.pid) }
        }
        var run = runs[app.pid] ?? Run(pin: resolve(app, at: .focus(standing.focus)), first: key.facts, last: key.facts)
        run.generation = current
        run.last = key.facts
        run.delivered += key.delivered
        let full = run.buffer.append(text)
        if runs[app.pid] == nil { lock.withLock { pendingText += 1 } }
        runs[app.pid] = run
        if full { closeRun(app.pid); return }
        let end: @Sendable () -> Void = { [weak self] in
            guard let self, self.runs[app.pid]?.generation == current else { return }
            self.closeRun(app.pid)
        }
        (work ?? .main).asyncAfter(deadline: .now() + Self.typingPause, execute: end)
    }

    private func closeRun(_ pid: pid_t) {
        guard active, var run = runs.removeValue(forKey: pid) else { return }
        defer { lock.withLock { pendingText -= 1 } }
        guard let text = run.buffer.take() else { return }
        guard let pin = run.pin else { note(.typedUnread); return }
        // The same check as at the first key. A window or page that may not be
        // recorded by now was still allowed at each key, and secure input that
        // is on by now was not yet. Only what the field holds is left out.
        let now = again(pin)
        if case .refused(secure: true) = now { return }
        note(.typed)
        let before = pin.fields["value"], facts = RecordFacts(.keyboard, [run.first, run.last])
        var after: String?
        if case .open(let end) = now { after = end.fields["value"] }
        let stored = Self.masked(text, into: before ?? "", at: pin.caret, becoming: after)
        finish(PinnedAction(stamp: run.first.stamp, pin: pin.with(value: nil),
                            kind: .text(stored, delivered: stored == text ? run.delivered : stored), button: .left, modifiers: [],
                            count: 0, pointerWindow: 0, facts: facts))
        // The field was read at the first key, before that key arrived. What
        // it holds now is an observation of its own. An input method, the
        // application or somebody else may have put it there.
        guard case .open(let end) = now, let before, let value = end.fields["value"], !sameText(before, value) else { return }
        finish(PinnedAction(stamp: DispatchTime.now().uptimeNanoseconds, pin: pin.with(value: value),
                            kind: .field(storedDelta(from: before, to: value)), button: .left, modifiers: [],
                            count: 0, pointerWindow: 0, facts: RecordFacts(.accessibility, .now)))
    }

    /// A credential can be typed after its name was already in the field, at
    /// its end or in the middle. What the field then holds can tell as well.
    private static func masked(_ text: String, into before: String, at caret: NSRange?, becoming after: String?) -> String {
        let size = text.utf16.count, end = NSRange(location: before.utf16.count, length: 0)
        let place = caret.flatMap { Range($0, in: before) == nil ? nil : $0 } ?? end
        let whole = (before as NSString).replacingCharacters(in: place, with: text)
        let first = Redaction.clean(text, in: whole, at: NSRange(location: place.location, length: size))
        guard first == text, let after else { return first }
        let change = editorDelta(from: before, to: after)
        return Redaction.clean(text, in: after, at: change.insertedText == text ? NSRange(location: change.oldRange.location, length: size) : nil)
    }

    /// One question. Most password fields turn on secure input as well, and
    /// then no key arrives at all.
    private func isPassword(_ element: AXUIElement) -> Bool {
        if !active || SecretFields.shared.contains(element) { return true }
        var raw: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &raw) == .success && raw as? String == kAXSecureTextFieldSubrole
    }

    private enum Again { case open(PressPin), refused(secure: Bool), gone }

    /// The one check before something that took a while is handed on: the
    /// title, the page, password fields and secure input, as they are now. A
    /// control that is gone was checked when it was read.
    private func again(_ pin: PressPin, as place: Place? = nil) -> Again {
        var none: [Element] = []
        do { return .open(try read(place ?? .text(pin.element), app: pin.app, items: &none)) }
        catch Veto.secure { note(.pinSecure); return .refused(secure: true) }
        catch Veto.guarded { note(.pinSecure) }
        catch Veto.title { note(.pinTitle) }
        catch Veto.site { note(.pinSite) }
        catch { return .gone }
        return .refused(secure: false)
    }

    /// The focused control, without anything about it.
    private func focus(_ app: AppInfo) -> AXUIElement? {
        let application = AXUIElementCreateApplication(app.pid)
        if let focus = element(application, kAXFocusedUIElementAttribute) { return focus }
        // The switcher and some panels take keys without a focused control.
        guard app.tolerating != nil, app.surface || app.isDock else { return nil }
        return element(application, kAXFocusedWindowAttribute) ?? application
    }

    /// One reading per control and pause, however often it announces.
    @MainActor
    func selected(_ element: AXUIElement, app: AppInfo) {
        guard active else { return }
        let reference = ElementRef(value: element)
        let step: @Sendable () -> Void = { [self] in
            let element = reference.value
            guard active, lists.count < 16, !lists.contains(where: { $0.element == element }) else { return }
            lists.append((element, app.pid))
            let end: @Sendable () -> Void = { [weak self] in
                let element = reference.value
                guard let self else { return }
                self.lists.removeAll { $0.element == element }
                self.selection(element, app: app)
            }
            (work ?? .main).asyncAfter(deadline: .now() + Self.selectionPause, execute: end)
        }
        if let work { work.async(execute: step) } else { step() }
    }

    private func selection(_ element: AXUIElement, app: AppInfo) {
        guard active else { return }
        var items: [Element] = []
        // A menu names no window. It belongs to the focused one, and its
        // highlighted item is the only record of what was chosen there. An
        // emptied menu says nothing.
        guard let pin = resolve(app, at: .control(element), items: &items) else { return }
        // The candidate list of an input method is already on record.
        if let id = pin.fields["identifier"], candidateLists.contains(id) { return }
        if policy.configuration.settlesBursts, pin.fields["role"] == kAXMenuRole {
            guard !items.isEmpty else { return }
        } else if !pin.owned { return }
        note(.listSelection)
        finish(PinnedAction(stamp: DispatchTime.now().uptimeNanoseconds, pin: pin, kind: .selection(items), button: .left,
                            modifiers: [], count: 0, pointerWindow: 0, facts: RecordFacts(.accessibility, .now)))
    }

    /// Text is read from the control that announced it once it settles. The
    /// full observation can be busy with a tree, or find that the next
    /// click has already moved on, and then lose the selection.
    @MainActor
    func selectedText(_ element: AXUIElement, app: AppInfo) {
        guard policy.configuration.recordContent, active else { return }
        let reference = ElementRef(value: element)
        let step: @Sendable () -> Void = { [self] in
            let element = reference.value
            guard active else { return }
            generation &+= 1
            let current = generation
            if let index = texts.firstIndex(where: { $0.element == element }) { texts[index].generation = current }
            else if texts.count < 16 { texts.append((element, current)) }
            else { return }
            let end: @Sendable () -> Void = { [weak self] in
                let element = reference.value
                guard let self, let index = self.texts.firstIndex(where: { $0.element == element }),
                      self.texts[index].generation == current else { return }
                self.texts.remove(at: index)
                self.settledText(element, app: app)
            }
            (work ?? .main).asyncAfter(deadline: .now() + Self.textPause, execute: end)
        }
        if let work { work.async(execute: step) } else { step() }
    }

    private func settledText(_ element: AXUIElement, app: AppInfo) {
        guard active, let pin = resolve(app, at: .text(element)) else { return }
        // An emptied selection is left to the regular observer.
        guard let text = attribute(element, kAXSelectedTextAttribute) as? String, !text.isEmpty, text.utf16.count <= Self.textLimit else { return }
        var range: NSRange?
        if let found = attribute(element, kAXSelectedTextRangeAttribute), CFGetTypeID(found) == AXValueGetTypeID() {
            var bounds = CFRange()
            if AXValueGetValue(found as! AXValue, .cfRange, &bounds), bounds.location >= 0, bounds.length >= 0 {
                range = NSRange(location: bounds.location, length: bounds.length)
            }
        }
        if case .refused = again(pin) { return }
        note(.textSelection)
        let stamp = DispatchTime.now().uptimeNanoseconds, facts = RecordFacts(.accessibility, .now)
        // Compare the same publishable text as the full window reading.
        let selected = Redaction.clean(text, in: pin.fields["value"] ?? "", at: range)
        finish(PinnedAction(stamp: stamp, pin: pin, kind: .selectedText(selected, range), button: .left,
                            modifiers: [], count: 0, pointerWindow: 0, facts: facts))
    }

    /// A window that came to the front, named or not. A stay shorter than
    /// the reading of its tree is still a change of window. An application
    /// that is only starting can refuse the first questions.
    @MainActor
    func window(_ element: AXUIElement?, app: AppInfo) {
        let time = Moment.now, stamp = DispatchTime.now().uptimeNanoseconds
        let delays: [TimeInterval] = element == nil ? [0, 0.3, 0.8, 1.6] : [0]
        let reference = element.map(ElementRef.init)
        for (index, delay) in delays.enumerated() {
            let step: @Sendable () -> Void = { [weak self] in
                guard let self, self.active, index == 0 || self.unopened[app.pid] == stamp else { return }
                let element = reference?.value
                self.unopened[app.pid] = element == nil ? stamp : nil
                // The next wheel can go to this one.
                if index == 0 { self.closeScrolls() }
                guard let pin = self.resolve(app, at: .window(element)) else { return }
                self.unopened[app.pid] = nil
                self.note(.windowRead)
                self.finish(PinnedAction(stamp: stamp, pin: pin, kind: .window, button: .left, modifiers: [], count: 0,
                                         pointerWindow: 0, facts: RecordFacts(.accessibility, time)))
            }
            if delay == 0, work == nil { step() } else { (work ?? .main).asyncAfter(deadline: .now() + delay, execute: step) }
        }
    }

    /// The candidate window can close right after the last key. Read it at
    /// every announcement and write the last word once they settle. The
    /// application being typed into decides whether it may be written.
    @MainActor
    func candidate(_ list: AXUIElement, of method: AppInfo, into front: AppInfo) {
        guard policy.configuration.recordKeyboardText,
              active else { return }
        let reference = ElementRef(value: list)
        let step: @Sendable () -> Void = { [self] in
            guard active else { return }
            var items: [Element] = []
            // Each word belongs to what has the focus while it is shown.
            let before = admits(front), focus = focus(front)
            let pin = resolve(method, at: .control(reference.value), items: &items)
            if policy.configuration.settlesBursts, let id = pin?.fields["identifier"] { candidateLists.insert(id) }
            let opening = words[method.pid] == nil, allowed = before && admits(front) && self.focus(front) == focus
            if words[method.pid].map({ $0.front != front || $0.focus != focus }) ?? true || !allowed {
                words[method.pid] = Word(front: front, focus: focus, allowed: allowed, time: .now, reading: nil)
            }
            if allowed, let pin, items.contains(where: { nonemptyTitle($0["title"] ?? $0["description"] ?? $0["value"]) != nil }) {
                words[method.pid]?.allowed = true
                words[method.pid]?.reading = (pin, items)
                words[method.pid]?.time = .now
            }
            guard opening else { return }
            let end: @Sendable () -> Void = { [weak self] in
                guard let self, let word = self.words.removeValue(forKey: method.pid),
                      self.active, let last = word.reading else { return }
                guard word.allowed, self.admits(word.front) else { self.note(.candidateBlocked); return }
                self.note(.candidate)
                self.finish(PinnedAction(stamp: DispatchTime.now().uptimeNanoseconds, pin: last.pin, kind: .selection(last.items),
                                         button: .left, modifiers: [], count: 0, pointerWindow: 0, facts: RecordFacts(.accessibility, word.time)))
            }
            (work ?? .main).asyncAfter(deadline: .now() + Self.selectionPause, execute: end)
        }
        if let work { work.async(execute: step) } else { step() }
    }

    /// The rules of the window in front. An application without a readable
    /// focus still has its window title.
    private func admits(_ front: AppInfo) -> Bool {
        var none: [Element] = []
        do {
            _ = try read(.focus(nil), app: front, items: &none)
            return true
        } catch Veto.miss {
            guard active, !policy.requiresPage(front.bundle) else { return false }
            let application = AXUIElementCreateApplication(front.pid)
            AXUIElementSetMessagingTimeout(application, 0.2)
            var window: CFTypeRef?, title: CFTypeRef?, name: CFTypeRef?
            guard AXUIElementCopyAttributeValue(application, kAXFocusedWindowAttribute as CFString, &window) == .success,
                  active, let window, CFGetTypeID(window) == AXUIElementGetTypeID(),
                  [.success, .noValue].contains(AXUIElementCopyAttributeValue(window as! AXUIElement, kAXTitleAttribute as CFString, &title))
            else { return false }
            guard active else { return false }
            AXUIElementCopyAttributeValue(window as! AXUIElement, kAXIdentifierAttribute as CFString, &name)
            return !policy.titles.isPrivate(title as? String, app: front) && !TitlePolicy.isPrivate(identifier: name as? String, app: front)
        } catch { return false }
    }

    /// Without an application the press was seen in the whole session.
    func receive(_ sample: Sample, app: AppInfo?) {
        guard policy.configuration.recordActions else { return }
        let button: CaptureAction.Button, down: Bool
        switch sample.type {
        case .leftMouseDown: (button, down) = (.left, true)
        case .leftMouseUp: (button, down) = (.left, false)
        case .rightMouseDown: (button, down) = (.right, true)
        case .rightMouseUp: (button, down) = (.right, false)
        case .otherMouseDown: (button, down) = (.middle, true)
        case .otherMouseUp: (button, down) = (.middle, false)
        default: return
        }
        var entry: Entry?
        let accepted: Bool = lock.withLock {
            guard !stopped else { return false }
            if down {
                let next = Entry()
                entries[sample.stamp] = next
                order.append(sample.stamp)
                if order.count > 32 { entries[order.removeFirst()] = nil }
                entry = next
            }
            return true
        }
        guard accepted else { return }
        queue { [self, entry] in
            defer { if let entry { handoff.finish(entry.done) } }
            guard active else { return }
            if let entry { press(sample, button: button, app: app, entry: entry) }
            else { release(sample, button: button, app: app) }
        }
    }

    private func press(_ sample: Sample, button: CaptureAction.Button, app named: AppInfo?, entry: Entry) {
        let port = named?.pid ?? 0
        pressed[port] = nil
        if let named {
            guard !isCopy(sample, for: named) else { return }
            closeRun(named.pid)
        } else { closeRuns() }
        let app: AppInfo, owner: pid_t, window: Int64
        switch named.map({ .app($0, by: $0.pid, window: sample.pointerWindow) }) ?? receiver(of: sample) {
        case .app(let found, let pid, let number): (app, owner, window) = (found, pid, number)
        case .elsewhere:
            // The regular observer must not take it for the window in front either.
            lock.withLock { entry.pin = .unknown([]) }
            note(.outOfScope)
            return
        case .unknown:
            lock.withLock { entry.pin = .unknown(["app", "window", "target"]) }
            pressed[port] = Press(app: nil, facts: sample.facts, point: sample.point, button: button,
                                  flags: CaptureAction.modifiers(sample.flags), count: sample.count, pointerWindow: 0)
            return
        }
        pressed[port] = Press(app: app, facts: sample.facts, point: sample.point, button: button,
                              flags: CaptureAction.modifiers(sample.flags), count: sample.count,
                              pointerWindow: window)
        guard let pin = resolve(app, at: .point(sample.point, by: owner)) else {
            pressed[port]?.unread = unread(app) ?? nameless(["app", "window", "target"], of: app)
            return
        }
        lock.withLock { entry.pin = pin }
        note(.pinned)
        // A menu of the Dock or the menu bar keeps the release to itself.
        let menu = button == .right || (button == .left && sample.flags.contains(.maskControl))
        let item = button == .left && ["AXMenuBarItem", "AXMenuExtra"].contains(pin.fields["role"] ?? "")
        if app.tolerating != nil, app.surface || app.isDock, menu || item, let press = pressed.removeValue(forKey: port) {
            finish(PinnedAction(stamp: press.facts.stamp, pin: pin, kind: menu ? .contextMenu : .click, button: button,
                                modifiers: press.flags, count: press.count, pointerWindow: press.pointerWindow,
                                facts: RecordFacts(.mouse, [press.facts])))
        }
    }

    /// The system says whose element lies at the
    /// point. It looks through layers that let a click pass, which the window
    /// list cannot tell apart, so without an answer the order of the windows
    /// is no substitute. Of an application outside the scope only its process
    /// is learned.
    private func receiver(of sample: Sample) -> Receiver {
        guard let apps = observedWhileActive else { return .elsewhere }
        let windows = windowsAt(sample.point)
        guard active else { return .elsewhere }
        guard let owner = owner(at: sample.point, windows) ?? owner(at: sample.point, windows) else {
            guard active else { return .elsewhere }
            // One without an application behind it, as of the window server, is no rule's concern.
            return policy.titles.exclusions.isEmpty && windows.allSatisfy { apps[$0.pid] != nil || NSRunningApplication(processIdentifier: $0.pid) == nil } ? .unknown : .elsewhere
        }
        guard let app = apps[owner] else { return .elsewhere }
        let own = windows.filter { $0.pid == owner }
        // A settings pane or a save panel is part of the window around it,
        // which belongs to the application that the event names.
        if app.drawsForOthers, let host = apps[sample.target], !host.drawsForOthers, !host.surface {
            let around = windows.filter { $0.pid == host.pid && $0.layer == 0 }
            if !around.isEmpty { return .app(host, by: owner, window: around.count == 1 ? around[0].number : 0) }
        }
        return .app(app, by: owner, window: own.count == 1 ? own[0].number : 0)
    }

    /// Items of the menu bar. The system may draw them itself, and the window
    /// list then names it and not their application.
    private static let bar = Int(CGWindowLevelForKey(.statusWindow))

    /// Whose element the system finds at a point. For something of this very
    /// app the question is answered by AppKit on the thread that asks, which
    /// must be the main one: it may be opening the menu of the icon just then.
    private func owner(at point: CGPoint, _ windows: [(pid: pid_t, layer: Int, number: Int64)]) -> pid_t? {
        guard active else { return nil }
        guard work != nil else { return processAt(point) }
        if windows.first?.pid == getpid() { return getpid() }
        guard windows.contains(where: { $0.pid == getpid() || $0.layer == Self.bar }) else { return processAt(point) }
        return handoff.owner { [weak self] in
            guard let self, self.active else { return nil }
            return self.processAt(point)
        }
    }

    private static func process(at point: CGPoint) -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.2)
        var found: AXUIElement?, pid: pid_t = 0
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &found) == .success, let found,
              AXUIElementGetPid(found, &pid) == .success, pid > 0 else { return nil }
        return pid
    }

    /// From front to back.
    private static func windows(at point: CGPoint) -> [(pid: pid_t, layer: Int, number: Int64)] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap {
            guard let pid = $0[kCGWindowOwnerPID as String] as? pid_t, let layer = $0[kCGWindowLayer as String] as? Int,
                  let number = $0[kCGWindowNumber as String] as? Int64, let box = $0[kCGWindowBounds as String] as? NSDictionary,
                  $0[kCGWindowAlpha as String] as? Double != 0,
                  CGRect(dictionaryRepresentation: box)?.contains(point) == true else { return nil }
            return (pid, layer, number)
        }
    }

    /// Remote control tools are handed every click of the machine. The window
    /// that takes the click then belongs to another observed application,
    /// whose own port reports it.
    private func isCopy(_ sample: Sample, for app: AppInfo) -> Bool {
        // A save panel answers inside the window of its host.
        guard app.tolerating != nil, !app.drawsForOthers, work != nil, let id = CGWindowID(exactly: sample.handler), id != kCGNullWindowID,
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
              let owner = list.first?[kCGWindowOwnerPID as String] as? pid_t, owner != app.pid else { return false }
        let observed = lock.withLock { watched.contains(owner) }
        if observed { note(.copied) }
        return observed
    }

    private func release(_ sample: Sample, button: CaptureAction.Button, app named: AppInfo?) {
        guard let press = pressed.removeValue(forKey: named?.pid ?? 0), press.button == button,
              let pin = lock.withLock({ entries[press.facts.stamp]?.pin }) ?? press.unread else { return }
        let kind: PinnedAction.Kind
        if hypot(sample.point.x - press.point.x, sample.point.y - press.point.y) >= Self.dragDistance {
            // The process that got the press also gets the release. The
            // window below the pointer is where it lands.
            switch receiver(of: sample) {
            case .elsewhere: note(.outOfScope); return
            case .unknown: kind = .drag(.unknown(["destination"]))
            case .app(let app, let owner, _):
                guard let end = resolve(app, at: .point(sample.point, by: owner)) ?? unread(app) ?? nameless(["destination"], of: app) else { return }
                kind = .drag(end)
            }
        } else if button == .right || (button == .left && press.flags.contains(.control)) {
            kind = .contextMenu
        } else { kind = .click }
        let action = PinnedAction(stamp: press.facts.stamp, pin: pin, kind: kind, button: button, modifiers: press.flags,
                                  count: press.count, pointerWindow: press.pointerWindow,
                                  facts: RecordFacts(.mouse, [press.facts, sample.facts]))
        finish(action)
    }

    fileprivate func look(at point: CGPoint, in app: AppInfo) -> PressPin? { resolve(app, at: .point(point, by: app.pid)) }

    private func resolve(_ app: AppInfo, at place: Place) -> PressPin? {
        var none: [Element] = []
        return resolve(app, at: place, items: &none)
    }

    private func resolve(_ app: AppInfo, at place: Place, items: inout [Element]) -> PressPin? {
        missed = false
        do { return try read(place, app: app, items: &items) }
        // The regular observer already reads the focused control.
        catch Veto.focused, Veto.cancelled { return nil }
        catch Veto.secure, Veto.guarded { note(.pinSecure) }
        catch Veto.title { note(.pinTitle) }
        catch Veto.site { note(.pinSite) }
        catch Veto.slow { missed = true; note(.pinSlow) }
        catch { missed = true; note(.pinMiss) }
        return nil
    }

    /// The window server publishes the owner of secure input. Unlike the
    /// HIToolbox query, this one is safe away from the main thread.
    private static var secureInput: Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return session["kCGSSessionSecureInputPID"] != nil
    }

    private static let labelled: Set<String> = [
        "AXButton", "AXCheckBox", "AXColorWell", "AXComboBox", "AXDateField", "AXDateTimeArea",
        "AXDisclosureTriangle", "AXDockItem", "AXIncrementor", "AXLink", "AXMenuBarItem", "AXMenuButton",
        "AXMenuItem", "AXPopUpButton", "AXRadioButton", "AXSlider", "AXRow", "AXTextArea", "AXTextField"
    ]
    private static let typed: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]
    private static let containers: Set<String> = [
        "AXGroup", "AXUnknown", "AXScrollArea", "AXSplitGroup", "AXList", "AXOutline", "AXTable", "AXColumn",
        "AXToolbar", "AXLayoutArea", "AXWindow", "AXBrowser", "AXGrid", "AXTabGroup", "AXMenuBar"
    ]

    private static func frame(_ place: AnyObject?, _ extent: AnyObject?) -> CGRect? {
        guard let place, let extent, CFGetTypeID(place) == AXValueGetTypeID(), CFGetTypeID(extent) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(place as! AXValue, .cgPoint, &point), AXValueGetValue(extent as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    private func read(_ place: Place, app: AppInfo, items: inout [Element]) throws -> PressPin {
        // While a password is typed, a click, a window or a list has nothing to do with it.
        guard active else { throw Veto.cancelled }
        let guarded = secure()
        let gesture: Bool
        switch place {
        case .point, .held: gesture = true
        default: gesture = false
        }
        switch place {
        case .focus, .text: guard !guarded else { throw Veto.guarded }
        default: guard !guarded || policy.configuration.readsDuringSecureInput else { throw Veto.guarded }
        }
        // A click on the field itself says where it went, and no more.
        let labels = gesture && policy.configuration.readsDuringSecureInput
        let deadline = ContinuousClock.now + .milliseconds(700)
        func isSecret(_ info: [String: AnyObject]) -> Bool {
            [kAXRoleAttribute, kAXSubroleAttribute].contains { info[$0] as? String == kAXSecureTextFieldSubrole }
        }
        func fields(_ element: AXUIElement, _ names: [String], secrets: Bool = false) throws -> [String: AnyObject] {
            guard active else { throw Veto.cancelled }
            guard ContinuousClock.now < deadline else { throw Veto.slow }
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success,
                  owner == app.pid || (work != nil && app.admits(owner)) else { throw Veto.miss }
            AXUIElementSetMessagingTimeout(element, 0.2)
            var raw: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &raw) == .success,
                  let values = raw as? [AnyObject], values.count == names.count else { throw Veto.miss }
            var result = [String: AnyObject]()
            for (name, value) in zip(names, values) where !(value is NSNull) {
                if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError { continue }
                if name == kAXRoleAttribute || name == kAXSubroleAttribute,
                   value as? String == kAXSecureTextFieldSubrole, !secrets { throw Veto.secure }
                result[name] = value
            }
            return result
        }
        func element(_ value: AnyObject?) -> AXUIElement? {
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return (value as! AXUIElement)
        }
        func address(_ value: AnyObject?) -> URL? { SourceClues.address(value) }

        let application = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(application, 0.2)
        let structure = [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute, kAXParentAttribute]
        func pressed(_ point: CGPoint, by owner: pid_t) throws -> AXUIElement {
            let application = owner == app.pid ? application : AXUIElementCreateApplication(owner)
            AXUIElementSetMessagingTimeout(application, 0.2)
            var raw: AXUIElement?
            guard active else { throw Veto.cancelled }
            var status = AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &raw)
            // A provider that builds its tree on demand can answer the first
            // question with nothing.
            if raw == nil, [.success, .noValue, .cannotComplete, .notImplemented].contains(status) {
                guard active else { throw Veto.cancelled }
                status = AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &raw)
            }
            guard status == .success, let hit = raw else { throw Veto.miss }
            return hit
        }
        let settles = policy.configuration.settlesBursts
        func bare(_ element: AXUIElement, _ role: String?) -> Bool {
            guard role == kAXGroupRole || role == kAXUnknownRole else { return false }
            let names = (try? fields(element, [kAXTitleAttribute, kAXDescriptionAttribute])) ?? [:]
            return names.values.allSatisfy { nonemptyTitle($0 as? String) == nil }
        }
        /// The control a point belongs to. A caption, an icon or an unnamed
        /// container stands for the control that contains it.
        func control(around start: AXUIElement) -> AXUIElement? {
            var node = start
            for step in 0..<4 {
                guard let info = try? fields(node, structure), let role = info[kAXRoleAttribute] as? String else { return nil }
                if Self.labelled.contains(role) || (step == 0 && !bare(node, role)) { return node }
                guard let parent = element(info[kAXParentAttribute]) else { return nil }
                node = parent
            }
            return nil
        }
        /// Some native views answer with a container, or with an empty layer
        /// on top of the controls. Follows the frames of the parts down to
        /// the control drawn at the point. A page answers for itself.
        func control(near start: AXUIElement, at point: CGPoint) -> AXUIElement? {
            let end = min(deadline, ContinuousClock.now + .milliseconds(150))
            var budget = 160, caption: AXUIElement?, seen: [AXUIElement] = []
            func search(_ node: AXUIElement, _ depth: Int) -> AXUIElement? {
                guard depth < 10, let parts = (try? fields(node, [kAXChildrenAttribute]))?[kAXChildrenAttribute] as? [AXUIElement] else { return nil }
                for part in parts.reversed() where !seen.contains(part) {
                    guard budget > 0, ContinuousClock.now < end else { return nil }
                    budget -= 1
                    guard let info = try? fields(part, [kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute]),
                          let role = info[kAXRoleAttribute] as? String, role != "AXWebArea", role != kAXColumnRole,
                          let box = Self.frame(info[kAXPositionAttribute], info[kAXSizeAttribute]), box.contains(point) else { continue }
                    if Self.labelled.contains(role) { return part }
                    if let inner = search(part, depth + 1) { return inner }
                    if !Self.containers.contains(role) { caption = caption ?? part }
                }
                return nil
            }
            var node = start
            for _ in 0..<3 {
                if let found = search(node, 0) ?? caption { return found }
                seen.append(node)
                guard let parent = element((try? fields(node, structure))?[kAXParentAttribute]), parent != application else { return nil }
                node = parent
            }
            return nil
        }
        func inPage(_ start: AXUIElement) -> Bool {
            var node = start
            for _ in 0..<60 {
                guard let info = try? fields(node, structure) else { return false }
                if info[kAXRoleAttribute] as? String == "AXWebArea" { return true }
                guard let parent = element(info[kAXParentAttribute]) else { return false }
                node = parent
            }
            return true
        }
        let hit: AXUIElement
        switch place {
        case .point(let point, let owner):
            var found = try pressed(point, by: owner)
            if settles, work != nil {
                for pause in Self.secondLooks where control(around: found) == nil {
                    usleep(pause)
                    guard let next = try? pressed(point, by: owner) else { break }
                    found = next
                }
                if Self.containers.contains((try? fields(found, structure))?[kAXRoleAttribute] as? String ?? ""),
                   control(around: found).map({ $0 == found }) ?? true, !inPage(found),
                   let inner = control(near: found, at: point) { found = inner }
            }
            hit = found
        case .focus(let known):
            guard let focus = known ?? focus(app) else { throw Veto.miss }
            hit = focus
        case .control(let element):
            guard app.isInputMethod || focus(app) != element else { throw Veto.focused }
            hit = element
        case .text(let element), .held(let element): hit = element
        case .window(let named):
            guard let front = try named ?? element(fields(application, [kAXFocusedWindowAttribute])[kAXFocusedWindowAttribute]) else {
                throw Veto.miss
            }
            hit = front
        }
        var chain = [(element: hit, info: try fields(hit, structure, secrets: labels))]
        guard let role = chain[0].info[kAXRoleAttribute] as? String else { throw Veto.miss }

        // The chain first, by its structure alone. It ends at a window, and
        // tells whose control this is where the control itself does not.
        var direct = role == kAXWindowRole ? hit : element(chain[0].info[kAXWindowAttribute])
        func isHosts(_ window: AXUIElement) -> Bool {
            var holder: pid_t = 0
            return AXUIElementGetPid(window, &holder) == .success && holder == app.pid
        }
        // The view of a guest can name a window of its own. The one around it is meant.
        if case .point(_, let owner) = place, owner != app.pid, direct.map(isHosts) != true { direct = nil }
        let scope = policy.websites(for: app.bundle)
        var pages: [URL?] = [], complete = false, outer: AXUIElement?
        while chain.count <= 200 {
            let (node, info) = chain[chain.count - 1]
            if info[kAXRoleAttribute] as? String == "AXWebArea" {
                let page = try fields(node, [kAXTitleAttribute, kAXDescriptionAttribute, kAXURLAttribute])
                for name in [kAXTitleAttribute, kAXDescriptionAttribute] {
                    if let text = nonemptyTitle(page[name] as? String),
                       policy.titles.isPrivate(text, app: app) { throw Veto.title }
                }
                let url = address(page[kAXURLAttribute])
                if let scope, scope.requiresPage, !scope.permits(url) { throw Veto.site }
                pages.append(url)
                outer = node
            }
            guard node != direct, node != application, info[kAXRoleAttribute] as? String != kAXWindowRole || !isHosts(node),
                  let parent = element(info[kAXParentAttribute]), parent != application else { complete = true; break }
            do { chain.append((parent, try fields(parent, structure, secrets: labels))) }
            catch Veto.secure { throw Veto.secure }
            catch { break }
        }
        // An unread ancestor could be a page that must not be recorded.
        guard complete || scope?.requiresPage != true else { throw Veto.site }
        direct = direct ?? chain.last.flatMap { $0.info[kAXRoleAttribute] as? String == kAXWindowRole && isHosts($0.element) ? $0.element : nil }
        // Keys go to the window with the focus. A gesture can have gone to any
        // of them, so none of them may be one that is left out.
        let window = try direct ?? element(fields(application, [kAXFocusedWindowAttribute])[kAXFocusedWindowAttribute])
        if direct == nil, gesture, !app.attached, isWatched(app) {
            guard let all = try fields(application, [kAXWindowsAttribute])[kAXWindowsAttribute] as? [AXUIElement],
                  !all.contains(where: { isRefused($0, app: app) }) else { throw Veto.miss }
        }
        let named = try window.map { try fields($0, [kAXTitleAttribute, kAXIdentifierAttribute]) }
        let title = named?[kAXTitleAttribute] as? String
        guard !policy.titles.isPrivate(title, app: app),
              !TitlePolicy.isPrivate(identifier: named?[kAXIdentifierAttribute] as? String, app: app) else { throw Veto.title }
        var clues: SourceClues?
        if let page = pages.last { clues = SourceClues(page: page) }
        // The page around the control says where it is. Beside a page, or in
        // one that does not say, the window can.
        let page = pages.last ?? nil
        var addresses: [(name: String, url: URL?)] = []
        if let window, pages.isEmpty || (scope != nil && page == nil) {
            let info = try fields(window, [kAXURLAttribute, kAXDocumentAttribute, kAXIdentifierAttribute])
            addresses = [kAXURLAttribute, kAXDocumentAttribute].compactMap { name in info[name].map { (name: name, url: address($0)) } }
            if pages.isEmpty { clues = SourceClues(addresses: addresses, identifier: info[kAXIdentifierAttribute] as? String) }
        }
        if let scope, !scope.permits(page: page, window: addresses.map(\.url)) { throw Veto.site }
        // Beside a page, what the window was seen to hold still says where it is, or that it has gone.
        var moved = false
        if let scope, pages.isEmpty, let window {
            let held = known.pages(of: window), shown = held.compactMap { attribute($0, kAXURLAttribute) }.map(SourceClues.address)
            guard shown.allSatisfy({ scope.permits(page: $0, window: addresses.map(\.url)) }) else { throw Veto.site }
            moved = held.contains { attribute($0, kAXRoleAttribute) == nil }
        }

        // A caption or icon stands for the control that contains it.
        var target = chain[0]
        if place.isPoint, role == kAXStaticTextRole || role == kAXImageRole || (settles && bare(hit, role)) {
            target = chain.prefix(4).first {
                ($0.info[kAXRoleAttribute] as? String).map(Self.labelled.contains) == true
            } ?? target
        }
        // Whatever such a field is made of belongs to it.
        let secret = chain.first { isSecret($0.info) || SecretFields.shared.contains($0.element) }
        if let secret {
            guard labels else { throw Veto.secure }
            target = secret
        }
        var result = Element()
        result["role"] = target.info[kAXRoleAttribute] as? String
        result["subrole"] = target.info[kAXSubroleAttribute] as? String
        /// What an unnamed row, cell or clickable area shows. Only for a
        /// small one. A whole page or pane is not a name.
        var missing: [MissingPart] = []
        func contents(of element: AXUIElement) throws -> String? {
            var queue = [element], next = 0, texts: [String] = []
            while next < queue.count {
                let node = queue[next]
                next += 1
                let info: [String: AnyObject]
                do { info = try fields(node, [kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXTitleAttribute,
                                              kAXDescriptionAttribute, kAXChildrenAttribute]) }
                catch Veto.secure { return nil }
                catch Veto.slow { throw Veto.slow }
                catch { continue }
                let role = info[kAXRoleAttribute] as? String ?? ""
                if Self.typed.contains(role) || role == "AXWebArea" { return nil }
                let name = role == kAXStaticTextRole ? info[kAXValueAttribute] as? String
                    : (info[kAXTitleAttribute] as? String).flatMap(nonemptyTitle) ?? info[kAXDescriptionAttribute] as? String
                if next > 1, let name = name.flatMap(nonemptyTitle) {
                    if texts.last != name { texts.append(name) }
                    continue
                }
                queue += info[kAXChildrenAttribute] as? [AXUIElement] ?? []
                guard queue.count <= 24 else { return nil }
            }
            guard !texts.isEmpty else { return nil }
            let whole = texts.joined(separator: " · "), shown = String(texts.prefix(4).joined(separator: " · ").prefix(200))
            if shown != whole { missing.append(MissingPart("target.title", .overLimit, length: whole.count)) }
            return shown
        }
        func label(_ result: inout Element, of element: AXUIElement, as part: String) throws {
            guard policy.configuration.recordContent else { return }
            // During secure input any field can be the one for the password.
            let withheld = secret != nil || (guarded && result["role"].map(Self.typed.contains) == true)
            let info = try fields(element, [kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute, kAXPlaceholderValueAttribute]
                                    + (withheld ? [] : [kAXValueAttribute]))
            if withheld { missing.append(MissingPart(part + ".value", .excluded)) }
            result["title"] = info[kAXTitleAttribute] as? String
            result["description"] = info[kAXDescriptionAttribute] as? String
            result["identifier"] = info[kAXIdentifierAttribute] as? String
            result["placeholder"] = info[kAXPlaceholderValueAttribute] as? String
            // A long document belongs to the reviewed tree only. Keys keep
            // the short field they were typed into.
            let value = stringValue(info[kAXValueAttribute])
            if let role = result["role"],
               !Self.typed.contains(role) || (value?.utf16.count ?? 0) <= 1024 {
                result["value"] = value
            } else if let value {
                missing.append(MissingPart(part + ".value", .overLimit, length: value.count))
            }
            for (key, text) in result.sorted(by: { $0.key < $1.key }) where key != "role" && key != "subrole" && text.count > 1024 {
                result[key] = String(text.prefix(1024))
                missing.append(MissingPart(part + "." + key, .overLimit, length: text.count))
            }
        }
        try label(&result, of: target.element, as: "target")
        if place.isPoint, settles, policy.configuration.recordContent, secret == nil,
           ["title", "description", "value"].allSatisfy({ nonemptyTitle(result[$0]) == nil }),
           let role = result["role"], Self.labelled.contains(role) || role == kAXCellRole || role == kAXGroupRole,
           !Self.typed.contains(role), let name = try contents(of: target.element) {
            result["title"] = name
        }
        if app.isDock {
            // An item can carry the title of a minimized window, which may
            // be a private one. Whose window it is, the item does not say.
            let titles = result["subrole"] == "AXMinimizedWindowDockItem" ? TitlePolicy(exclusions: policy.titles.exclusions, browsersOnly: false) : policy.titles
            for text in [result["title"], result["description"]].compactMap({ $0 }) where titles.isPrivate(text, app: app) { throw Veto.title }
            // Nor can its site be checked.
            if result["subrole"] == "AXMinimizedWindowDockItem", policy.configuration.restrictsWebsites { throw Veto.site }
        }
        if case .control = place {
            let names = [kAXSelectedChildrenAttribute, kAXSelectedRowsAttribute, kAXSelectedCellsAttribute,
                         kAXSelectedColumnsAttribute]
            let chosen = try fields(hit, names)
            // An empty first list does not hide another kind of selection.
            let nodes = names.lazy.compactMap { (chosen[$0] as? [AnyObject]).flatMap { $0.isEmpty ? nil : $0 } }.first ?? []
            for node in nodes.prefix(Self.itemLimit) {
                guard let node = element(node) else { continue }
                let info = try fields(node, [kAXRoleAttribute, kAXSubroleAttribute])
                var item = Element()
                item["role"] = info[kAXRoleAttribute] as? String
                item["subrole"] = info[kAXSubroleAttribute] as? String
                try label(&item, of: node, as: "selectedItems")
                items.append(item)
            }
            if nodes.count > Self.itemLimit { missing.append(MissingPart("selectedItems", .overLimit, count: nodes.count - Self.itemLimit)) }
        }
        var pin = PressPin(app: app, element: target.element, window: window, owned: direct != nil,
                           title: title, clues: policy.configuration.recordContent ? clues : nil, fields: result)
        pin.missing = missing
        pin.secret = secret != nil
        pin.unplaced = scope != nil && pages.isEmpty && addresses.allSatisfy { $0.url == nil } && !app.attached && TitlePolicy.isBrowser(app)
        pin.moved = moved
        // The focused window only had to be allowed. It is not known to be the
        // one that took the event.
        if place.isPoint, !pin.owned {
            pin.missing.append(MissingPart("window", .unknown))
            if pages.isEmpty { pin.clues = nil }
        }
        if place.isFocus, let role = result["role"], Self.typed.contains(role) {
            let name = NSAccessibility.Attribute.textInputMarkedRangeAttribute.rawValue
            let found = try? fields(target.element, [name, kAXSelectedTextRangeAttribute])
            func range(_ value: AnyObject?) -> NSRange? {
                var range = CFRange()
                guard let value, CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetValue(value as! AXValue, .cfRange, &range),
                      range.location >= 0, range.location != NSNotFound, range.length >= 0 else { return nil }
                return NSRange(location: range.location, length: range.length)
            }
            pin.composing = (range(found?[name])?.length ?? 0) > 0
            pin.caret = range(found?[kAXSelectedTextRangeAttribute])
        }
        // Everything asked before the values were read is asked again. What is
        // gone by now was allowed when they were.
        let kind = try? fields(target.element, [kAXRoleAttribute, kAXSubroleAttribute], secrets: true)
        if secret == nil, secure() != guarded || kind.map(isSecret) == true || SecretFields.shared.contains(target.element) {
            guard labels else { throw kind.map(isSecret) == true ? Veto.secure : Veto.guarded }
            if pin.fields["value"] != nil {
                pin = pin.with(value: nil)
                pin.missing.append(MissingPart("target.value", .excluded))
            }
        }
        if let window {
            guard !isRefused(window, app: app) else { throw Veto.title }
            if let scope, page == nil, let now = try? fields(window, [kAXURLAttribute, kAXDocumentAttribute]),
               !scope.permits(page: nil, window: now.values.map(SourceClues.address)) { throw Veto.site }
        }
        if let scope, let outer, let now = try? fields(outer, [kAXURLAttribute]),
           !scope.permits(page: address(now[kAXURLAttribute]), window: addresses.map(\.url)) { throw Veto.site }
        return pin
    }
}

/// One thread for the whole process. Only event fields are copied here.
private final class PressThread: Thread, @unchecked Sendable {
    private static let shared: PressThread = {
        let thread = PressThread()
        thread.name = "recorder.press.events"
        thread.qualityOfService = .userInteractive
        thread.start()
        thread.ready.wait()
        return thread
    }()
    private let ready = DispatchSemaphore(value: 0)
    private var loop: CFRunLoop?

    override func main() {
        loop = CFRunLoopGetCurrent()
        // Keeps the loop alive while no application is selected.
        RunLoop.current.add(NSMachPort(), forMode: .common)
        ready.signal()
        while true { CFRunLoopRun() }
    }

    // The Mach port has no Swift sendability annotation. Publish a complete,
    // immutable box before the source runs. Only the event thread reenables
    // the retained port. Removal unpublishes it before invalidation.
    private struct Box: @unchecked Sendable {
        let port: CFMachPort
        let pid: pid_t
        let disabled: @Sendable () -> Void
        let receive: @Sendable (CGEventType, CGEvent) -> Void
    }
    private static let callbacks = CallbackRegistry<Box>()

    /// Without a process the port covers the whole login session.
    static func install(pid: pid_t?, mask: CGEventMask, disabled: @escaping @Sendable () -> Void,
                        receive: @escaping @Sendable (CGEventType, CGEvent) -> Void) -> (@Sendable () -> Void)? {
        guard pid ?? 1 > 0, let loop = shared.loop, let id = callbacks.reserve() else { return nil }
        let callback: CGEventTapCallBack = { _, type, event, context in
            let id = UInt(bitPattern: context)
            guard let box = PressThread.callbacks.handler(id) else { return Unmanaged.passUnretained(event) }
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                box.disabled()
                if CFMachPortIsValid(box.port) { CGEvent.tapEnable(tap: box.port, enable: true) }
            } else if box.pid == 0 || event.getIntegerValueField(.eventTargetUnixProcessID) == Int64(box.pid),
                      (type != .otherMouseDown && type != .otherMouseUp) || event.getIntegerValueField(.mouseEventButtonNumber) == 2 {
                box.receive(type, event)
            }
            return Unmanaged.passUnretained(event)
        }
        let context = UnsafeMutableRawPointer(bitPattern: id)
        let made = pid.map {
            CGEvent.tapCreateForPid(pid: $0, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask,
                                    callback: callback, userInfo: context)
        } ?? CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask,
                               callback: callback, userInfo: context)
        guard let port = made else { return nil }
        callbacks.publish(Box(port: port, pid: pid ?? 0, disabled: disabled, receive: receive), for: id)
        return TapRegistration.attach(port, to: loop) { callbacks.remove(id) }
    }
}

extension PressPins.Sample {
    init(_ event: CGEvent, type: CGEventType) {
        self.init(type: type, point: event.location, flags: event.flags,
                  count: Int(event.getIntegerValueField(.mouseEventClickState)),
                  pointerWindow: event.getIntegerValueField(.mouseEventWindowUnderMousePointer),
                  handler: event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent),
                  facts: EventFacts(event))
    }
}

extension PressPins.Key {
    init(_ event: CGEvent) {
        let facts = EventFacts(event)
        var length = 0
        var units = [UniChar](repeating: 0, count: 16)
        event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        let typed = String(utf16CodeUnits: units, count: min(length, units.count))
        self.init(code: code, flags: event.flags, text: KeyLayout.shared.text(code: code, flags: event.flags, typed: typed),
                  delivered: typed, repeated: event.getIntegerValueField(.keyboardEventAutorepeat) != 0, facts: facts)
    }
}

/// What a press at this point would be recorded as. For the diagnostic
/// that reports roles and counts only.
@MainActor
package func pressCheck(pid: pid_t, bundle: String, point: CGPoint, configuration: CaptureConfiguration) -> (element: AXUIElement, role: String, named: Bool)? {
    let app = AppInfo(bundle: bundle, name: bundle, pid: pid, in: configuration)
    let pins = PressPins(policy: .init(configuration: configuration, titles: TitlePolicy(exclusions: [], browsersOnly: true)),
                         ready: {}, report: { _ in })
    return pins.look(at: point, in: app).map { pin in
        (pin.element, pin.fields["role"] ?? "-", ["title", "description", "value"].contains { nonemptyTitle(pin.fields[$0]) != nil })
    }
}
