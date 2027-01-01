import AppKit
import ApplicationServices
import CryptoKit
import Foundation
import RecorderStore

/// One writer on the main run loop. The owner closes the sink after stop().
@MainActor
public final class CaptureSession {
    private let configuration: CaptureConfiguration
    private let sink: EventSink
    private let source: CaptureSource
    private let permissions: () -> CapturePermissions
    private var exclusions: [NSRegularExpression] = []
    private var timer: CaptureTimer?
    private let notifications = CaptureNotifications()
    private let editor = EditorChanges()
    private let mouse = MouseObserver()
    private var inactiveMice: [pid_t: MouseObserver] = [:]
    // Press-time evidence. A gesture the full observation cannot finish
    // is still written, with the target it had and without a tree.
    private var pins: PressPins?
    private let knownPages = KnownPages()
    private var pinnedQueue: [PinnedAction] = []
    private var pinnedSettled: [UInt64] = []
    private var lastRow: Date?
    // The rotation check moves the store and this clock together.
    package var clock: () -> Date = { Date() }
    private var pinnedRetry: CaptureTimer?
    // What the full observation, or a reading of a single control, wrote
    // last. The same selection or window is never written by both.
    private var selections = RecentSelections()
    private var writtenWindows: [(window: WindowKey, pinned: Bool, time: Date)] = []
    private var reviewedWindows: [(window: AXUIElement, title: String, time: Date)] = []
    private var refusedWindows: [AXUIElement] = []
    private var keyboard: KeyboardScope?
    private let activationFocus = ActivationFocus()
    private var activationWatches: [pid_t: ActivationWatch] = [:]
    // Workspace can still name a different process when the selected
    // host actually has key focus. Never promote this to editor access.
    private final class CommandHandoff {
        let recipient: InactiveRecipient
        // The press's AX hit is provisional until the two event window
        // numbers and the receiving window have been verified together.
        var window: AXUIElement
        var focus: AXUIElement?
        var awaitingRelease = false
        var verifiedPointer: SystemNode.PointerWindow?
        // At most one named, non-character command. Never retain a
        // CGEvent, character, key code or activity of ordinary keys.
        var pending: (KeyboardCommand, Moment)?
        // One outcome per route. Diagnostics hold no key or AX payload.
        var sawTab = false
        weak var trackedTab: KeyboardCommand?
        var tabReleased = false
        var tabFinished = false
        let expires: ContinuousClock.Instant
        let number: CGWindowID
        let registration: MouseTapRegistration?
        let generation: UInt64
        var remove: (@Sendable () -> Void)?
        @MainActor init(_ recipient: InactiveRecipient, _ window: AXUIElement, _ focus: AXUIElement?,
                        _ number: CGWindowID, _ registration: MouseTapRegistration?) {
            self.recipient = recipient
            self.window = window
            self.focus = focus
            expires = .now + .seconds(NSEvent.doubleClickInterval)
            self.number = number
            self.registration = registration
            self.generation = registration?.generation ?? 0
        }
        @MainActor var current: Bool {
            ((!awaitingRelease && focus != nil) || ContinuousClock.now < expires) && recipient.current &&
                (registration?.accepts(targetPID: Int64(recipient.app.pid), generation: generation) ?? true)
        }
        deinit { remove?() }
    }
    private var handoff: CommandHandoff?
    package var mouseRegistration: MouseTapRegistration { mouse.registration }
    // AX, the permission provider and EventSink may synchronously run
    // other main-actor code. A resumed or restarted session is running
    // too, but can never authorize the previous stack's work.
    private var revision: UInt64 = 0
    private var reading: UInt64?
    private var observing: Bool {
        get { reading != nil }
        set {
            if !newValue { reading = nil }
            else if reading == nil { reading = revision }
        }
    }
    private var currentRead: Bool { reading == nil || reading == revision }
    // Each reader keeps the permission of the stack that created it.
    // Retained callbacks must never borrow a later session or resume.
    private var readAllowed: () -> Bool {
        { [weak self, revision] in
            guard let self else { return false }
            return self.revision == revision && self.collecting && self.status.state == .running
        }
    }
    /// The state as it is, not as it was when an observation began.
    private var secured: () -> Bool { { [permissions] in permissions().secureInput != false } }
    /// Whether windows may be read under these conditions.
    private func readable(_ state: CapturePermissions) -> Bool { state.secureInput == false || configuration.readsDuringSecureInput }
    /// What the readers of clicks go by. They see no key.
    private var pointerPermissions: () -> CapturePermissions {
        { [permissions, configuration] in
            let state = permissions()
            guard configuration.readsDuringSecureInput else { return state }
            return CapturePermissions(accessibilityTrusted: state.accessibilityTrusted, secureInput: false, inputMonitoring: state.inputMonitoring)
        }
    }
    private var writing = false
    private var deferredEnd: Moment?
    private var deferredStart: (Date, TimeInterval?, Bool)?
    private var stopping = false

    // A window transition, a selection and a published AX tree have different
    // lifetimes. Only successful AX writes can advance the replay baseline.
    private var foreground: AppInfo?
    private var appActivationWritten = false
    private var identities = WindowIdentity()
    private var windowKey: WindowKey?
    private var windowID: Int64?
    /// The last window in front that has a row, and since when it is not in
    /// front any more. The next window's row says so by itself. Only where no
    /// such row may follow does this one get its own.
    private var front: (app: AppInfo, window: Int64)?
    private var left: Moment?
    /// When a window came to the front whose interface is still being collected.
    private var arrived: Moment?
    // AX identities from the last complete tree plus editors individually
    // reported since then. A gap disables supplementation until a new window.
    private var coveredEditors: Set<AnyHashable>?

    private struct PendingWindow {
        static let interval = 0.04
        static let retries = 5
        let app: AppInfo
        let element: AXUIElement
        let ownWindow: NSWindow?
        let frame: Snapshot
        let hint: SelectionHint?
        let time: Moment
        let timer: CaptureTimer
        let deadline = ContinuousClock.now + .seconds(interval * Double(retries))
        var remaining = retries
    }
    private var pendingWindow: PendingWindow?
    // Only the hidden in-process source can supply descriptions. A nil
    // bounds override keeps the real AXPosition and AXSize reads.
    package var ownWindowGeometry: (bounds: (() -> CGRect?)?, descriptions: () -> NSArray?)?
    // A hidden pair has no screen z-order. Only the in-process check
    // can substitute visibility and supply its own launched child.
    package var ownDrag: (child: Process, bundle: String, top: (CGPoint) -> CGWindowID?,
                          windows: () -> NSArray?)?
    // A hidden window is on no screen. The check says what one would show.
    package var ownDisplays: (() -> [CGRect]?)?
    // Hidden-host fault injection runs after a real own-PID AX batch.
    package var ownAXBatch: (([String], [AnyObject]) -> [AnyObject])?
    // Only a real AX element in the hidden test process may model the
    // renderer's PID and signature. Never redirects an AX call.
    package var ownRenderer: ((AXUIElement) -> (pid_t, Bool)?)?
    // A window sample may predate the first interaction by many seconds.
    // A local frame is useful for comparison only, never for an original diff.
    private enum TreeSource { case window, action }
    // Session-wide. A pause, segment boundary or window-ID retry is not
    // another startup. A local observation cannot seed an action diff.
    private enum Startup { case awaitingWindow, observed, complete }
    private var startup = Startup.awaitingWindow
    private var baseline: (source: TreeSource, segment: Int64, pid: pid_t, window: Int64,
                           rows: [String], nodeIDs: [String: [Int64]])?
    // The last tree written for the current window, local snapshots
    // included. A snapshot is stored as its difference from this one.
    private var shown: (segment: Int64, pid: pid_t, window: Int64, rows: [String], nodeIDs: [String: [Int64]])?
    private var trees = CompactTrees()
    private let slow = SlowWindows()
    // Reading lightly: the pages of the window in front, and when it was last
    // walked through as a whole. Applications whose windows take long.
    private var layout: (window: WindowKey, title: String?, pages: WindowLayout, at: ContinuousClock.Instant)?
    private var heavy = Set<pid_t>()
    private var yielding: ContinuousClock.Instant?
    private var pinsDue: ContinuousClock.Instant?
    private var appsWatch: NSKeyValueObservation?
    /// The checks have one window, in this process, which answers at once.
    private var light: Bool { if case .system = source { return configuration.readsLightly } else { return false } }

    /// What the last whole walk found, as long as it can stand for the window.
    private func pages<Node: CaptureNode>(of input: Observation<Node>, app: AppInfo) -> WindowLayout? {
        guard configuration.readsLightly, let layout, layout.window == input.key, ContinuousClock.now - layout.at < .seconds(30),
              configuration.websites(for: app.bundle) == nil || sameText(layout.title, input.title) else { return nil }
        return layout.pages
    }
    private func learn<Node: CaptureNode>(_ frame: Snapshot, of input: Observation<Node>, app: AppInfo, since start: ContinuousClock.Instant? = nil) {
        guard configuration.readsLightly, let pages = frame.layout else { return }
        layout = (input.key, input.title, pages, .now)
        // The next tree of such a window is collected with rests in between.
        if light, let start, ContinuousClock.now - start > .milliseconds(60), case let .system(window) = input.key, slow.reading(of: window) == nil {
            slow.mark(window)
            heavy.insert(app.pid)
        }
    }
    /// The window is worth another look, once whoever acts in it has paused.
    private func hasten(after delay: Duration = .milliseconds(300)) {
        guard case let .system(window)? = windowKey, !slow.isCollecting(window) else { return }
        rest = nil
        nextPassive = min(nextPassive ?? .now + delay, .now + delay)
    }
    private var surfaceScreen: (window: Int64, segment: Int64, digest: SHA256.Digest)?
    private var selectionHint: SelectionHint?
    private var selection: (state: Selection, value: SHA256.Digest?, list: Bool)?
    private var selectionContext: (state: SelectionHint, revision: UInt, name: String)?
    private var blocked = false
    private var candidates: [CandidateWatch] = []
    private var candidateAttempts: [pid_t: Int] = [:]
    // Keep only a comparison digest across interruptions. The old text,
    // AX handles and document identity cannot supply a post-gap frame.
    private var lastScreen: SHA256.Digest?
    private var nextPassive: ContinuousClock.Instant?
    private var passiveRevision: UInt = 0
    /// Between two trees of a page that keeps changing.
    static var streamPause = Duration.seconds(5)
    private var repeats = Repeats()
    /// The last row that holds a tree.
    private var treeTick: Int64 = 0
    private var rest: ContinuousClock.Instant?
    private var looked = ProcessInfo.processInfo.systemUptime
    // A failed focus review can veto an identical editor value on a
    // later sample. No invalidated row or value is held for publication.
    private struct InterruptedEditor {
        let rejected: SHA256.Digest
        var replacementPublished = false
    }
    private var interruptedEditors = [AnyHashable: InterruptedEditor]()
    private var withholdingValue: (slot: Int, digest: SHA256.Digest)?
    private var rejectedValue: ((AnyHashable, String, Bool) -> Bool)? {
        guard !interruptedEditors.isEmpty else { return nil }
        return { [interruptedEditors] key, value, focused in
            guard let interruption = interruptedEditors[key] else { return false }
            // Only this very control may regain eligibility. A successful
            // fresh observation still has to verify its focus before write.
            if focused && interruption.replacementPublished { return false }
            return SHA256.hash(data: Data(value.utf8)) == interruption.rejected
        }
    }

    private func rememberScreen(_ frame: Snapshot, digest: SHA256.Digest) {
        lastScreen = digest
        repeats.wrote(Look(frame, screen: digest), tick: treeTick)
        withholdingValue = frame.projection.map { ($0.index, frame.screenDigest(replacing: $0)) }
        guard !interruptedEditors.isEmpty else { return }
        // Only actual, published values can establish a replacement. An
        // omitted field, failed write or blocked page cannot release X.
        for key in frame.renderedEditors where interruptedEditors[key] != nil {
            if key == frame.focusedEditor {
                interruptedEditors.removeValue(forKey: key)
            } else {
                interruptedEditors[key]?.replacementPublished = true
            }
        }
    }

    private var retry: (after: ContinuousClock.Instant, reason: CaptureDegradation?)?

    public private(set) var status: CaptureStatus
    /// Something is about to be pasted, so what is on the clipboard now counts.
    public var pasting: (@MainActor () -> Void)?

    public init(configuration: CaptureConfiguration, sink: EventSink, source: CaptureSource = .system) {
        notifications.settlesTextSelection = configuration.settlesBursts
        self.configuration = configuration
        self.sink = sink
        self.source = source
        switch source {
        case .system:
            permissions = { CapturePermissions.current(includingKeyboard: configuration.observesKeys) }
        case .inProcess(_, _, let provider):
            permissions = provider ?? {
                CapturePermissions(accessibilityTrusted: false, secureInput: CapturePermissions.secureInputState)
            }
        }
        self.status = CaptureStatus(permissions: permissions())
    }

    /// Pass nil if the CLI drives poll(at:) itself. Direct NSView samples are synchronous.
    public func start(at time: Date = Date(), pollingInterval: TimeInterval? = 1, initiallyPaused: Bool = false) throws {
        guard status.state == .stopped, !stopping else { return }
        if let interval = pollingInterval, !interval.isFinite || interval <= 0 {
            throw CaptureError.invalidPollingInterval
        }
        guard configuration.websiteHostsByBundle.keys.allSatisfy(selected) else {
            throw CaptureError.invalidWebsiteScope
        }
        do {
            exclusions = try configuration.excludedWindowTitlePatterns.map {
                try NSRegularExpression(pattern: $0, options: .caseInsensitive)
            }
        } catch {
            throw CaptureError.invalidExclusionPattern
        }
        if writing {
            deferredStart = (time, pollingInterval, initiallyPaused)
            return
        }
        revision &+= 1
        let opening = revision
        status = CaptureStatus(permissions: status.permissions)
        status.state = initiallyPaused ? .paused : .running
        identities = WindowIdentity(exact: configuration.skipsUnreadableParts)
        lastRow = nil
        startup = .awaitingWindow
        mouseRegistration.resetCounts()
        reviewedWindows.removeAll()
        refusedWindows.removeAll()
        do {
            try writeToSink {
                trees.reset()
                return try sink.append(kind: "session.started", at: time, body: RecordFacts(.session, Moment(time)).fields)
            }
        } catch {
            if revision == opening { status.state = .stopped }
            throw error
        }
        guard revision == opening else { return }
        if !initiallyPaused { refreshPermissions(activating: true) }
        guard revision == opening else { return }
        guard case .system = source else { return }
        if !configuration.observesNothing {
            notifications.watchForeground(activated: { [weak self] in
                if pollingInterval != nil { try? self?.poll() }
            }, deactivated: { [weak self] pid in
                guard let self, self.foreground?.pid == pid else { return }
                self.mouse.stop()
                self.notifications.afterClick = nil
                self.notifications.selectedList = nil
                self.endKeyboard(leavingApp: true)
                self.cancelWindowWait()
                guard self.collecting else { return }
                if self.observing {
                    // An AX call may have pumped the run loop. Invalidate the
                    // in-flight edit even if the app returns before it ends.
                    self.editor.reset(interrupted: true)
                    return
                }
                try? self.transition(to: nil, at: .now)
            })
        }
        // Without an application there is nothing to look for.
        guard let interval = pollingInterval, !configuration.observesNothing else { return }
        let timer = CaptureTimer(interval: interval, repeats: true) { [weak self] fired in
            guard let self, self.timer === fired else { return }
            try? self.poll()
        }
        self.timer = timer
        timer.fireDate = Date()
        timer.schedule()
    }

    public func pause() {
        guard active, !stopping else { return }
        let started = revision
        if !writing {
            settlePinned(all: true, closing: true)
            guard started == revision else { return }
            try? endRepeats()
            guard started == revision else { return }
        }
        stopPins()
        revision &+= 1
        status.state = .paused
        unreadSince = nil
        stopInactiveMice(.tabDropPause)
        invalidate()
        status.reason = nil
        if configuration.observesKeys { status.keyboard = .suspended }
    }

    public func resume() {
        guard status.state == .paused else { return }
        revision &+= 1
        status.state = .running
        refreshPermissions(activating: true)
        timer?.fireDate = Date()
    }

    public func stop(at time: Date = Date()) throws {
        guard status.state != .stopped, !stopping else { return }
        stopping = true
        let flush = Result { if !observing && !writing { try resolveWindow(final: true); try endRepeats() } }
        if !writing { settlePinned(all: true, closing: true) }
        stopPins()
        revision &+= 1
        status.state = .stopped
        status.keyboard = .off
        timer?.invalidate()
        timer = nil
        slow.cancel()
        notifications.stop()
        stopInactiveMice(.tabDropStop)
        invalidate()
        foreground = nil
        front = nil
        left = nil
        appActivationWritten = false
        resetWindow(nil)
        identities = WindowIdentity(exact: configuration.skipsUnreadableParts)
        stopping = false
        try flush.get()
        if writing {
            deferredEnd = Moment(time)
        } else {
            try writeToSink { try sink.append(kind: "session.ended", at: time, body: RecordFacts(.session, Moment(time)).fields) }
        }
    }

    package var polls: Bool { timer != nil }

    /// Poll selection metadata. A selected list item can change its content
    /// in place without changing AX identity or posting a notification.
    public func poll(at time: Date = Date()) throws {
        guard case .system = source else { throw CaptureError.wrongSource }
        guard collecting, !observing else { return }
        let started = revision
        syncPins()
        guard started == revision, collecting else { return }
        let time = Moment(time)
        defer { if started == revision && collecting { refreshInactiveMice() } }
        try observeSystem(at: time)
        guard revision == started else { return }
        try pollContent(ownWindow: nil, at: time)
    }

    /// Only for the .inProcess source. The caller models foreground ownership
    /// explicitly, and whether another application is known to have it.
    public func capture(window: NSWindow, target: NSView? = nil, action: CaptureAction? = nil,
                        isFrontmost: Bool = true, otherInFront: Bool = false, at time: Date = Date()) throws {
        guard case let .inProcess(bundle, name, _) = source else { throw CaptureError.wrongSource }
        guard collecting, !observing else { return }
        guard isFrontmost, selected(bundle), !window.isVisible || NSApp.isActive else {
            try nobodyInFront(at: Moment(time), certain: otherInFront)
            return
        }
        guard accepts(action) else { return }
        let time = Moment(time), app = AppInfo(bundle: bundle, name: name, pid: getpid(), in: configuration)
        try observe(app: app, action: action.map(Activity.init), localWindow: window, at: time) {
            try LocalNode.observation(allowed: readAllowed, window: window, target: target, action: action)
        }
    }

    /// Exercise the actual AXUIElement reader against the host's hidden fixture.
    /// No workspace, WindowServer enumeration or input monitor on this path.
    /// An explicit host action uses the fixture's AX focus as the target.
    public func captureOwnAX(window: NSWindow, action: CaptureAction? = nil, at time: Date = Date()) throws {
        guard case let .inProcess(bundle, name, _) = source else { throw CaptureError.wrongSource }
        guard collecting, !observing, selected(bundle), accepts(action) else { return }
        // These need a verified editor or origin view. Use capture(window:target:action:) instead.
        if case .textInput = action { return }
        if case .drag = action { return }
        let app = AppInfo(bundle: bundle, name: name, pid: getpid(), in: configuration)
        let started = revision, time = Moment(time)
        try observe(app: app, action: action.map(Activity.init), localWindow: window, at: time) {
            try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: app, mouse: nil, ownWindow: window,
                                       notifications: notifications, ownBatch: ownAXBatch, ownRenderer: ownRenderer)
        }
        if action == nil && started == revision { try pollContent(ownWindow: window, at: time) }
    }

    /// Observe real notifications from the hidden host's AX server. The hooks
    /// expose counts and timings to checks without exporting any AX value.
    package func watchOwnAXChanges(window: NSWindow, valueNoticed: (() -> Void)? = nil,
                                   valueSampled: ((Double) -> Void)? = nil,
                                   evidenceSampled: ((Double) -> Void)? = nil,
                                   registrationFailure: ((String) -> AXError?)? = nil,
                                   registration: @escaping (String, AXError) -> Void = { _, _ in },
                                   sampled: @escaping (String) -> Void = { _ in }) throws {
        guard case let .inProcess(bundle, name, _) = source, collecting, !observing, selected(bundle) else {
            throw CaptureError.wrongSource
        }
        let app = AppInfo(bundle: bundle, name: name, pid: getpid(), in: configuration)
        guard app.isCurrent(ownWindow: window) else { throw CaptureError.wrongSource }
        try transition(to: app, at: .now)
        guard status.state == .running else { throw CaptureError.wrongSource }
        notifications.watchAX(app: app, menus: configuration.recordActions, ownWindow: window,
                              registrationFailure: registrationFailure,
                              registration: registration,
                              sameFocus: { [weak self] in self?.sameKeyboardFocus($0) == true },
                              markingBegan: markingHandler,
                              contentChanged: contentHandler(app: app, window: window, noticed: valueNoticed,
                                                             measured: valueSampled, prepared: evidenceSampled),
                              announced: { [weak self] in self?.announced($0, $1, app: app) },
                              changed: { [weak self, weak window] selection in
            guard let self, let window, self.collecting, !self.observing else { return }
            try? self.observe(app: app, action: nil, localWindow: window, selectionNotice: selection != nil, at: .now) {
                try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: app, mouse: nil, ownWindow: window,
                                           notifications: self.notifications, ownBatch: self.ownAXBatch, ownRenderer: self.ownRenderer)
            }
            if let selection { sampled(selection) }
        }, menuOpened: { _ in })
    }

    /// Exercise the native callback path with memory-only values. Only the
    /// hidden host can use these closures. It never installs a system tap.
    package func watchOwnMouse(window: NSWindow) throws -> (event: @MainActor (CGEventType, CGEvent) -> Void,
                                                           menu: @MainActor (AXUIElement) -> Void) {
        if case let .inProcess(bundle, name, _) = source, foreground == nil,
           NSApp.accessibilityFocusedWindow() == nil {
            let app = AppInfo(bundle: bundle, name: name, pid: getpid(), in: configuration)
            guard let observer = watchInactive(InactiveRecipient(app: app, ownWindow: window)) else {
                throw CaptureError.wrongSource
            }
            return (observer.enqueue, observer.menuOpened)
        }
        guard case .inProcess = source, status.state == .running, configuration.recordActions,
              let app = foreground, selected(app.bundle), app.isCurrent(ownWindow: window),
              let key = windowKey, case .system = key, windowID != nil || pendingWindow != nil else {
            throw CaptureError.wrongSource
        }
        watchMouse(app: app, window: key, ownWindow: window)
        return (mouse.enqueue, mouse.menuOpened)
    }

    /// Hidden windows cannot receive global mouse events. Accept synthetic
    /// press/release evidence on the same in-process AX server, using the
    /// production menu, endpoint, privacy and event checks.
    package func captureOwnAX(window: NSWindow, stroke: MouseStroke<AXUIElement>,
                              releasedOver end: AXUIElement? = nil, openedMenu: AXUIElement? = nil,
                              at time: Date) throws {
        guard case let .inProcess(bundle, name, _) = source else { throw CaptureError.wrongSource }
        guard collecting, !observing, selected(bundle), configuration.recordActions,
              let windowKey, case .system = windowKey else { return }
        let app = AppInfo(bundle: bundle, name: name, pid: getpid(), in: configuration)
        let result: MouseStroke<AXUIElement>.Outcome?
        if let openedMenu {
            guard refreshPermissions() else { return }
            guard status.state == .running,
                  let rect = try SystemNode.menuBounds(allowed: self.readAllowed, openedMenu, app: app, window: windowKey,
                                                       ownWindow: window) else { return }
            result = stroke.menuOpened(bounds: rect, at: ProcessInfo.processInfo.systemUptime)
        } else {
            result = stroke.released(button: stroke.button, over: end, count: 1)
        }
        guard let result else { return }
        let event = MouseObservation(pid: app.pid, window: windowKey, stroke: stroke, result: result, menu: openedMenu)
        try observe(app: app, action: event.action, localWindow: window, events: event.events, at: Moment(time)) {
            try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: app, mouse: event, ownWindow: window, notifications: notifications)
        }
    }

    private func accepts(_ action: CaptureAction?) -> Bool {
        if action != nil && !configuration.recordActions { return false }
        if case .textInput = action { return configuration.recordContent }
        return true
    }

    private var active: Bool {
        (status.state == .running || status.state == .degraded) && status.reason != .sinkFailure
    }
    private var collecting: Bool { active && currentRead && !writing }

    private func selected(_ bundle: String) -> Bool {
        configuration.observes(bundle)
    }

    private var unreadSince: (why: Unread, since: ContinuousClock.Instant)?
    /// Only what has lasted a little. While windows and applications change,
    /// a reading fails now and then, and the next one half a second later does not.
    public var unread: Unread? {
        unreadSince.flatMap { active && .now - $0.since >= Self.unreadAfter ? $0.why : nil }
    }
    /// Only the checks make this shorter.
    static var unreadAfter: Duration = .seconds(2)
    private func missed(_ why: Unread) {
        if unreadSince?.why != why { unreadSince = (why, .now) }
    }

    private func observeSystem(at time: Moment, mouse event: MouseObservation? = nil,
                               selectionNotice: Bool = false, ownWindow: NSWindow? = nil) throws {
        var outcome = MouseCount.scopeRejected
        defer {
            if event != nil { mouseRegistration.count(status.reason == .sinkFailure ? .writeFailed : outcome) }
        }
        guard collecting, !observing else { return }
        if let event, event.stamp != 0, pinnedSettled.contains(event.stamp) { outcome = .stale; return }
        defer { if let event, outcome == .written { settled(event.stamp) } }
        guard let app = ownWindow == nil ? AppInfo.frontmost(in: configuration) : foreground else {
            try nobodyInFront(at: time, certain: AppInfo.otherInFront(in: configuration))
            return
        }
        if let event {
            let started = revision
            settleTyped()
            guard started == revision, collecting, event.pid == app.pid, event.window == windowKey else { return }
        }
        outcome = .cancelled
        try observe(app: app, action: event?.action, localWindow: ownWindow, selectionNotice: selectionNotice,
                    events: event?.events ?? [], at: time, mouseResult: event == nil ? nil : { outcome = $0 }) {
            try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: app, mouse: event, ownWindow: ownWindow,
                                       notifications: notifications, ownBatch: ownAXBatch, ownRenderer: ownRenderer,
                                       collected: self.slow.reading, identifyDrag: { start, end in
                guard let drag = event?.drag, let pinned = self.windowID,
                      try self.dragID(start, pointer: drag.downID, app: app, ownWindow: ownWindow) == pinned,
                      let id = try self.dragID(end, pointer: drag.upID, app: app, ownWindow: ownWindow,
                                               landing: drag.landing),
                      (start.key == end.key) == (pinned == id) else { throw ReadFailure.privacy }
                return id
            })
        }
    }

    @discardableResult
    private func refreshPermissions(activating: Bool = false) -> Bool {
        // A matching pending command may arrive during an authorized sink
        // call. It can check permissions and queue, never read or publish
        // through that call. The release must validate its own scope again.
        guard active, activating || currentRead else { return false }
        let started = revision
        let flags = permissions()
        guard started == revision, active, activating || currentRead else { return false }
        status.permissions = flags
        if !readable(flags), flags.secureInput == true {
            degrade(.secureInputActive, activating: activating)
        } else if !readable(flags) {
            degrade(.secureInputUnknown, activating: activating)
        } else if source.requiresAccessibility && !status.permissions.accessibilityTrusted {
            degrade(.accessibilityDenied, activating: activating)
        } else {
            status.state = .running
            status.reason = nil
            if configuration.observesKeys {
                if status.permissions.inputMonitoring != true {
                    activationWatches.removeAll()
                    endHandoff(.tabDropPermissions)
                    endKeyboard()
                    status.keyboard = .inputMonitoringDenied
                } else if flags.secureInput != false {
                    activationWatches.removeAll()
                    endHandoff(.tabDropPermissions)
                    endKeyboard()
                } else if keyboard == nil && handoff == nil && status.keyboard != .registrationFailed {
                    status.keyboard = .waitingForFocus
                }
            }
        }
        return started == revision
    }

    /// Without AX, expose only foreground edges for selected applications.
    /// These two enhancement kinds have no window, title, target or tree.
    private func transition(to app: AppInfo?, at time: Moment) throws {
        guard refreshPermissions(), collecting else { return }
        guard app != foreground else { return }
        slow.cancel()
        activationWatches.removeAll()
        endHandoff(.tabDropForeground)
        mouse.stop()
        endKeyboard(leavingApp: true)
        try finishEditor(at: time, leavingApp: true)
        try endRepeats()
        guard collecting else { return }
        var edge = RecordFacts(.application, time)
        if status.reason == .accessibilityDenied { edge.missing = [MissingPart("window", .noPermission), MissingPart("interface", .noPermission)] }
        if let old = foreground, configuration.websites(for: old.bundle)?.requiresPage != true,
           readable(status.permissions),
           appActivationWritten || (status.reason == .accessibilityDenied && windowID != nil) {
            try append("app.deactivated", edge, body: ["app": old.json])
            // Even without AX we recorded this app leaving. A later
            // return is an actual transition.
            startup = .complete
            front = nil
        }
        if front != nil, left == nil { left = time }
        invalidate()
        resetWindow(nil)
        unreadSince = nil
        foreground = app
        appActivationWritten = false
        guard let app else { return }
        if configuration.settlesBursts, startup != .awaitingWindow, case .system = source { pins?.window(nil, app: app) }
        if status.reason == .accessibilityDenied, configuration.websites(for: app.bundle)?.requiresPage != true {
            try append("app.activated", edge, body: ["app": app.json])
            appActivationWritten = true
        } else if !readable(status.permissions) {
            // One blocked foreground edge, independent of the polling rate.
            try suppress(at: time)
        }
    }

    /// Nothing in front may be recorded. Between two applications there is a
    /// moment without any, so that has to last a little. Another application
    /// that is known to be there does not.
    private func nobodyInFront(at time: Moment, certain: Bool) throws {
        try transition(to: nil, at: time)
        if certain || wasLeft(at: time) { try endFront() }
    }

    private func wasLeft(at time: Moment) -> Bool { left.map { time.tick - $0.tick >= 900_000 } == true }

    /// Says until when the last window was in front, not what came after it.
    private func endFront(next: Bool = false) throws {
        guard let (app, window) = front, let left, collecting else { return }
        try endRepeats()
        front = nil
        self.left = nil
        // Back in the same window, there is a row again.
        if !next {
            windowID = nil
            lastScreen = nil
        }
        try append("local.front_ended", RecordFacts(.application, left), at: max(left.date, lastRow ?? left.date),
                   body: ["app": app.json, "window": .object(["windowID": .int(window)])])
    }

    private func resetWindow(_ key: WindowKey?) {
        slow.cancel()
        arrived = nil
        lastScreen = nil
        repeats = Repeats()
        withholdingValue = nil
        interruptedEditors.removeAll()
        resetPassive()
        notifications.afterClick = nil
        notifications.selectedList = nil
        cancelWindowWait()
        editor.reset()
        if case .inProcess = source, windowKey != nil { notifications.stopAX() }
        windowKey = key
        windowID = nil
        coveredEditors = nil
        baseline = nil
        shown = nil
        selection = nil
        selectionHint = nil
        selectionContext = nil
        blocked = false
        retry = nil
        mouse.stop()
        endKeyboard()
    }

    private func invalidate(keepingAX: Bool = false) {
        slow.cancel()
        resetPassive()
        notifications.afterClick = nil
        notifications.selectedList = nil
        cancelWindowWait()
        editor.reset(interrupted: true)
        coveredEditors = nil
        baseline = nil
        shown = nil
        selection = nil
        selectionHint = nil
        selectionContext = nil
        retry = nil
        if !keepingAX { notifications.stopAX() }
        mouse.stop()
        endKeyboard()
    }

    private func degrade(_ reason: CaptureDegradation, activating: Bool = false) {
        guard active, activating || currentRead else { return }
        switch reason {
        case .accessibilityDenied, .secureInputActive, .secureInputUnknown, .sinkFailure: stopPins()
        case .accessibilityUnavailable, .treeLimit, .notificationUnavailable: break
        }
        stopInactiveMice(reason == .sinkFailure ? .tabDropWrite : .tabDropPermissions)
        invalidate()
        status.state = .degraded
        status.reason = reason
        if configuration.observesKeys { status.keyboard = .suspended }
    }

    private func observe<Node: CaptureNode>(app: AppInfo, action initial: Activity?, localWindow: NSWindow? = nil,
                                             signal: KeyboardCommand? = nil,
                                             captured: (frame: Snapshot, action: Activity)? = nil,
                                             selectionNotice: Bool = false,
                                             firstValueNotice: AXUIElement? = nil,
                                             edit: (timer: CaptureTimer, phase: EditorChanges.Phase, activity: KeyboardScope?)? = nil,
                                             events: [EventFacts] = [],
                                             at time: Moment,
                                             mouseResult: ((MouseCount) -> Void)? = nil,
                                             retryingTitle: Bool = false,
                                             read: () throws -> Observation<Node>) throws {
        // AX calls and host controls can synchronously run callbacks.
        guard collecting else { return }
        if let signal, signal.stamp != 0, pinnedSettled.contains(signal.stamp) { return }
        let previous = observing
        observing = true
        defer { observing = previous }
        SlowReads.expired = false
        var action = initial
        try transition(to: app, at: time)
        guard collecting else { return }
        guard status.state == .running else {
            if action != nil || signal != nil { try suppress(at: time) }
            return
        }
        if let localWindow, Node.self == LocalNode.self, windowKey != .local(localWindow) {
            try endRepeats()
            // Even a hidden secure sibling can prevent a local observation.
            resetWindow(.local(localWindow))
        }
        var candidate = windowID == nil
        var traversing = false
        var provisional: (AnyHashable, SHA256.Digest)?
        var titleScope: (window: WindowKey, focus: Node.Key?, revision: UInt)?
        var walked: (window: WindowKey, sightings: UInt)?
        var hidden = false
        let places = Refusals.places
        do {
            if case .system = source, !blocked, retry == nil { watchAX(app: app) }
            // A drag needs its primary ID even before the release hit is
            // validated. Do not make an action wait for a retry timer.
            if action != nil || signal != nil { notifications.afterClick = nil }
            if action != nil || signal != nil || firstValueNotice != nil {
                try resolveWindow(final: true)
                guard status.state == .running else { return }
                candidate = windowID == nil
            }
            let input = try read()
            guard collecting else { return }
            let focused = input.focused as? SystemNode
            if signal != nil {
                guard let keyboard, input.key == windowKey, keyboard.focus == focused?.key,
                      keyboard.revision == notifications.focusRevision else { return }
            }
            if input.key != windowKey, pendingWindow != nil {
                try resolveWindow(final: true)
                guard status.state == .running else { return }
            }
            if editor.pending != nil && (input.key != windowKey || focused?.key != editor.focus) {
                try finishEditor(at: time)
                guard status.state == .running else { return }
            }
            if let firstValueNotice, firstValueNotice != focused?.key { return }
            if firstValueNotice != nil { candidate = true }
            if let edit, editor.pending !== edit.timer { return }
            if windowKey != input.key {
                try endRepeats()
                resetWindow(input.key)
                candidate = true
            }
            walked = (input.key, Refusals.count)
            guard !isPrivate(input.title, app: app) else { hidden = true; throw ReadFailure.privacy }
            if let drop = input.drop, isPrivate(drop.title, app: drop.app) { throw ReadFailure.privacy }
            if let other = input.accessibilityTitle, !sameText(other, input.title), isPrivate(other, app: app) { hidden = true; throw ReadFailure.privacy }
            try input.preflight?()
            if !light, case let .system(window) = input.key, waits(for: window) {
                // The press or key itself is already held by its own reading.
                // The window follows once it is collected.
                if edit != nil { editor.reset() }
                blocked = false
                retry = nil
                let hint = try input.selectionHint(includeCaret: false)
                if windowID == nil || action != nil || signal != nil || edit != nil || hint != selectionHint {
                    collect(window, app: app)
                }
                if configuration.recordKeyboard || configuration.recordActions { watchAX(app: app) }
                return
            }
            titleScope = (input.key, input.focused?.key, notifications.focusRevision)
            if let signal {
                guard let focused, keyboard != nil else { return }
                let prior = editor.evidence?.focusedValue ?? editor.previousValue
                let segment = try SegmentStore.segmentTime(for: time.date).start
                let editorContext = editor.tracks(focused.key) && baseline?.source == .action &&
                    replayBase(app, windowID, segment) != nil
                action = try captured?.action ?? signal.action(focus: focused, wasNonempty: prior?.isEmpty == false,
                                                              hasEditorContext: editorContext)
                // A marked state can coexist with a newer terminal value.
                // Let Return review both against the live editor below.
                if editor.evidence?.edit != nil && !(signal.name == "return" && editor.preedit != nil) {
                    try finishEditor(at: time)
                    guard status.state == .running else { return }
                }
            }
            if firstValueNotice != nil, windowID != nil {
                // A confirmed value notification beat the focus poll. Do not
                // use the already modified text as its own comparison point.
                _ = try editor.track(focused)
                return
            }
            if let edit {
                guard windowID != nil || pendingWindow != nil, let focused, try focused.isEditableText() else { return }
                if edit.phase == .settled && editor.evidence == nil { return }
                traversing = true
                var frame = try input.snapshot(labelsPasswordFields: configuration.labelsPasswordFields, untitledPages: configuration.privateTitlesInBrowsersOnly,
                                           content: configuration.recordContent, scope: .editor,
                                               rejected: rejectedValue,
                                               websites: configuration.websites(for: app.bundle),
                                               privateTitle: { self.isPrivate($0, app: app) }, layout: pages(of: input, app: app))
                learn(frame, of: input, app: app)
                if let value = frame.focusedValue {
                    provisional = (focused.key, SHA256.hash(data: Data(value.utf8)))
                }
                guard editor.pending === edit.timer, editor.differs(frame.focusedValue),
                      try focused.isEditableText() else { return }
                if edit.phase == .evidence {
                    if let keyboard, keyboard.focus == focused.key, keyboard.revision == notifications.focusRevision,
                       let value = frame.focusedValue {
                        frame.edit = try editor.visibleEdit(after: value, marked: focused.markedRange(),
                                                            keyActivity: edit.activity === keyboard)
                    }
                    guard collecting, try input.stillCurrent(), collecting else { return }
                    guard refreshPermissions() else { return }
                    guard status.state == .running else { return }
                    if keyboard == nil { frame.edit = nil }
                    editor.retain(frame, at: time, for: edit.timer)
                    // Sample the focused edit on its original deadline,
                    // before doing any work to finalize a missing ID.
                    try resolveWindow(final: true)
                    return
                }
                // Re-reading at settlement can confirm a candidate, never
                // replace it. A silent rewrite during a brief focus excursion
                // could otherwise be mistaken for the original change.
                guard let number = windowID, let evidence = editor.evidence, frame.confirmsEditor(evidence) else { return }
                // The marked form can be gone by the time the final value
                // settles. Keep one distinct public observation at its own
                // time. Neither record says how the composition ended.
                if let keyboard, canCompareInput, let mark = editor.preedit,
                   keyboard.focus == focused.key, keyboard.revision == notifications.focusRevision,
                   editor.differs(mark.frame.focusedValue),
                   !sameText(mark.frame.focusedValue, evidence.focusedValue),
                   frame.preservesMarkedContext(of: mark.frame) != nil {
                    try publish(mark.frame, app: app, number: number, action: .editorValue, hint: nil,
                                sameTarget: false, at: mark.at, commandScope: keyboard) {
                        try input.stillCurrent() && self.editor.pending === edit.timer
                    }
                }
                try publish(evidence, app: app, number: number, action: .editorValue, hint: nil,
                            sameTarget: false, at: time) {
                    try input.stillCurrent() && self.editor.pending === edit.timer
                }
                return
            }
            if let retry, action == nil, ContinuousClock.now < retry.after {
                if let reason = retry.reason {
                    status.state = .degraded
                    status.reason = reason
                }
                return
            }
            let includeCaret = selectionContext?.state.range?.length == 0 &&
                selectionContext?.state.target == input.target.map { AnyHashable($0.key) }
            let hint = action == nil ? try input.selectionHint(includeCaret: includeCaret) : nil
            if let wait = pendingWindow {
                if hint == wait.hint && !(selectionNotice && hint != nil) &&
                    (!configuration.recordContent || focused?.key == editor.focus) { return }
                try resolveWindow(final: true)
                guard status.state == .running else { return }
                candidate = windowID == nil
            }
            var prime = try configuration.recordContent && editor.track(focused)
            if canCompareInput, let focused, editor.tracks(focused.key),
               editor.pending == nil && editor.previousValue == nil { prime = true }
            let selectionChanged = hint != selectionHint || (selectionNotice && hint != nil) ||
                (selection?.list == true && hint?.items.isEmpty == false)
            if action == nil && !selectionChanged { selectionContext = nil }
            candidate = candidate || selectionChanged
            let needsTree = windowID == nil || action?.requestsAX == true || needsFirstCommandTree(action)
            let needsEvent = action != nil || candidate
            if light, needsTree, captured == nil, case let .system(window) = input.key, slow.reading(of: window) == nil,
               windowID == nil || slow.contains(window) || heavy.contains(app.pid) {
                // The press or key itself is already held by its own reading.
                // The window follows once it is collected, away from here.
                blocked = false
                retry = nil
                if windowID == nil {
                    arrived = arrived ?? time
                    collect(window, app: app)
                } else { hasten() }
                if configuration.recordKeyboard || configuration.recordActions { watchAX(app: app) }
                if configuration.observesKeys { watchKeyboard(app: app, focus: focused?.key, ownWindow: localWindow) }
                return
            }
            // A valid first tree can precede the page's editor. Use its
            // first verified focus sample even without keyboard permission.
            // Never consume a pending value notification as an initial state.
            var firstEditor: Bool {
                guard action == nil, editor.pending == nil, let focused, editor.tracks(focused.key) else { return false }
                return coveredEditors?.contains(focused.key) == false
            }
            if needsEvent || prime || firstEditor {
                traversing = true
                let scope: SnapshotScope = needsTree ? .tree : (needsEvent ? .selection : .editor)
                let rows = configuration.recordTableRowIndices && action == nil && hint?.items.isEmpty == false
                let rowHit = action?.clickCount != nil
                let start = ContinuousClock.now
                let sample = try input.snapshot(labelsPasswordFields: configuration.labelsPasswordFields, untitledPages: configuration.privateTitlesInBrowsersOnly,
                                           content: captured == nil && configuration.recordContent,
                                               scope: captured == nil ? scope : .selection,
                                               includeRows: rows, pairSelection: action == nil, rowHit: rowHit,
                                               applicationName: app.name, rejected: rejectedValue,
                                               websites: configuration.websites(for: app.bundle),
                                               privateTitle: { self.isPrivate($0, app: app) },
                                               dropWebsites: input.drop.flatMap { configuration.websites(for: $0.app.bundle) },
                                               privateDropTitle: { self.isPrivate($0, app: input.drop?.app ?? app) },
                                               displays: displays(of: input.key), layout: pages(of: input, app: app))
                learn(sample, of: input, app: app, since: scope == .tree ? start : nil)
                guard collecting else { return }
                // A second pass verifies the live structure and privacy,
                // without borrowing text from the following operation.
                if let captured, sample.document.areas != captured.frame.document.areas { return }
                reviewed(input.key, title: input.title)
                learn(input.key, sample.pages)
                if scope == .tree { unreadSince = nil }
                var frame = captured?.frame ?? sample
                if input.target == nil, let removed = input.removedTarget { frame.target = removed }
                // Its name can come from what it shows. The press read that.
                if configuration.settlesBursts, let name = input.pressed?["title"], let target = frame.target,
                   target["role"] == input.pressed?["role"], ["title", "description", "value"].allSatisfy({ nonemptyTitle(target[$0]) == nil }) { frame.target?["title"] = name }
                // Focus can return to the window before its popup vanishes.
                // Only a live member of that exact menu warrants a fresh
                // observation. On exhaustion keep the real Escape and tree.
                if let signal, let keyboard, keyboard.dismissing === signal,
                   signal.popupRetries < 3, !keyboard.popup.isDisjoint(with: frame.popup) {
                    guard try input.stillCurrent() else { throw ReadFailure.privacy }
                    guard permits(keyboard) else { return }
                    signal.popupRetries += 1
                    schedule(signal, in: keyboard, at: time)
                    return
                }
                if captured == nil, let signal, let action, let keyboard,
                   keyboard.dismissing !== signal, notifications.watchingFocus {
                    guard try input.stillCurrent(), permits(keyboard) else { return }
                    confirm(signal, frame: frame, action: action, in: keyboard, at: time)
                    return
                }
                if needsEvent {
                    let sameTarget = input.target.map { AnyHashable($0.key) } == selectionHint?.target
                    let canWait = action == nil && editor.pending == nil
                    if let number = try windowNumber(for: input, app: app, localWindow: localWindow,
                                                     canWait: canWait) {
                        if signal?.name == "return", let keyboard, canCompareInput, let mark = editor.preedit,
                           mark.at <= time, editor.differs(mark.frame.focusedValue),
                           frame.preservesMarkedContext(of: mark.frame) != nil {
                            // Keep the observed mark at its own time. The
                            // command below always uses its own full target.
                            try publish(mark.frame, app: app, number: number, action: .editorValue, hint: nil,
                                        sameTarget: false, at: mark.at, commandScope: keyboard) {
                                try input.stillCurrent() && self.notifications.focusRevision == keyboard.revision
                            }
                        }
                        try publish(frame, app: app, number: number, action: action, hint: hint,
                                    sameTarget: sameTarget, at: time, events: signal.map { [$0.facts] } ?? events,
                                    commandScope: signal == nil ? nil : keyboard,
                                    written: { if let signal { self.settled(signal.stamp) } },
                                    mouseResult: mouseResult, ownWindow: localWindow) {
                            guard try input.stillCurrent() else { return false }
                            if signal == nil { return true }
                            return self.keyboard?.focus == focused?.key && self.keyboard?.revision == self.notifications.focusRevision
                        }
                        if let action { rememberActionContext(action, frame: frame) }
                        if action?.clickCount != nil, mouseResult != nil, configuration.recordContent,
                           !frame.rows.isEmpty, collecting, case .system = input.key {
                            followAction(app: app, window: input.key, focus: focused?.key, title: frame.title,
                                         document: frame.document, ownWindow: localWindow)
                        } else if signal != nil, let keyboard, case .shortcut(_, let modifiers, true) = action,
                                  modifiers.contains(.command), configuration.recordContent,
                                  !frame.rows.isEmpty, collecting, case .system = input.key {
                            followAction(app: app, window: input.key, focus: focused?.key, title: frame.title,
                                         document: frame.document, ownWindow: localWindow, command: keyboard)
                        }
                    } else {
                        try waitForWindow(input, frame: frame, hint: hint, app: app, localWindow: localWindow, at: time)
                    }
                }
                // Re-evaluate after publication. Losing a *different*
                // control's selection can require a read but write nothing.
                if firstEditor, let number = windowID, frame.focusedValue != nil {
                    try publish(frame, app: app, number: number, action: .editorSnapshot, hint: nil,
                                sameTarget: false, at: time, stillCurrent: input.stillCurrent)
                }
                // Never replay text from a pause or permission gap even if
                // the next notification only repeats the current value.
                if prime && editor.pending == nil && (!editor.hasBaseline || (canCompareInput && editor.previousValue == nil)) {
                    guard collecting, try input.stillCurrent(), collecting else { return }
                    guard refreshPermissions() else { return }
                    guard status.state == .running else { return }
                    editor.remember(frame.focusedValue, keepValue: canCompareInput)
                }
            }
            guard collecting else { return }
            blocked = false
            retry = nil
            notifications.cancelRetry()
            // Only a successful AX observation can advance registration
            // recovery. Never spin inside the observer or retry on a veto.
            if Node.self == SystemNode.self, status.state == .running {
                notifications.retryMissing(app: app, ownWindow: localWindow)
                if notifications.registrationExhausted, status.reason == nil {
                    status.reason = .notificationUnavailable
                }
            }
            if case .system = source {
                watchAX(app: app)
                if configuration.recordActions { watchMouse(app: app, window: input.key) }
            }
            if configuration.observesKeys, Node.self == SystemNode.self {
                watchKeyboard(app: app, focus: focused?.key, ownWindow: localWindow)
            }
        } catch let error as ReadFailure {
            if SlowReads.take(), collecting, case let .system(window)? = windowKey {
                slow.mark(window)
                missed(.failing)
                if edit != nil { editor.reset() }
                collect(window, app: app)
                return
            }
            if let walked, walked.sightings != Refusals.count { reviewed(walked.window, refused: true) }
            // An action can have been refused for the place of its drop.
            if places != Refusals.places, action == nil, signal == nil { hidden = true }
            var failure = error
            if case let .changedTitle(title) = error {
                // Never reuse a torn frame or carry an action to a different
                // focus. One new read repeats all ownership and privacy checks.
                let allowed = !isPrivate(title, app: app) && nonemptyTitle(title) != nil
                if allowed, !retryingTitle, let scope = titleScope, collecting,
                   app.isCurrent(ownWindow: localWindow), notifications.focusRevision == scope.revision {
                    try observe(app: app, action: initial, localWindow: localWindow, signal: signal, captured: captured,
                                selectionNotice: selectionNotice, firstValueNotice: firstValueNotice,
                                edit: edit, events: events, at: time, mouseResult: mouseResult, retryingTitle: true) {
                        let next = try read()
                        guard next.key == scope.window, next.focused?.key == scope.focus,
                              self.notifications.focusRevision == scope.revision else { throw ReadFailure.unstable }
                        return next
                    }
                    return
                }
                failure = allowed ? .unstable : .privacy
                hidden = !allowed
            }
            if failure != .privacy { mouseResult?(.readFailed) }
            guard collecting else { return }
            if let edit, editor.pending !== edit.timer { return }
            // One that is left out is not read on purpose.
            switch failure {
            case .privacy, .changedTitle, .denied: unreadSince = nil
            case .noWindow: missed(.noWindow)
            case .unavailable, .unstable, .beyond: missed(.failing)
            }
            if failure == .unstable || failure == .noWindow, app.isCurrent(ownWindow: localWindow) {
                invalidate(keepingAX: true)
                // A focus change inside a provisional editor read cancels
                // the edit. Do not let its recovery poll publish a rewrite
                // of the old editor as a whole-window supplement.
                if let (key, digest) = provisional { interruptedEditors[key] = InterruptedEditor(rejected: digest) }
                guard refreshPermissions() else { return }
                if status.state == .running {
                    // Without a window there is nothing to miss.
                    if failure == .unstable {
                        status.state = .degraded
                        status.reason = .accessibilityUnavailable
                    }
                    notifications.retryUnstableWindow()
                }
                if action != nil || signal != nil { try suppress(at: time) }
                return
            }
            let blockedEdit = editor.pending != nil
            invalidate()
            guard refreshPermissions() else { return }
            if status.state == .running {
                switch failure {
                case .privacy, .changedTitle, .noWindow: break
                case .unavailable, .unstable, .beyond: degrade(.accessibilityUnavailable)
                case .denied: degrade(.accessibilityDenied)
                }
            }
            if hidden {
                if front != nil, left == nil { left = time }
                try endFront()
            }
            // The title veto precedes selectionHint(). Count the delivered
            // batch without reading an excluded selection. Polls do not
            // supply this signal. Overlapping causes count only once.
            let blockedSelection = selectionNotice && failure == .privacy
            if action != nil || signal != nil || blockedSelection || ((candidate || blockedEdit) && !blocked) {
                try suppress(at: time)
                blocked = true
            }
            // A stale focus or incomplete initial frame must not inherit
            // the backoff for expensive or privacy-blocked traversals.
            if case .system = source, traversing, failure == .privacy || windowID != nil,
               readable(status.permissions),
               status.permissions.accessibilityTrusted {
                retry = (.now + .seconds(5), status.reason)
            }
        }
    }

    /// After a scope edge, only a snapshot verified while still in focus can
    /// be published. Revalidate privacy and ownership without reading text.
    private func finishEditor(at time: Moment, leavingApp: Bool = false) throws {
        guard let pending = editor.pending, let element = editor.focus,
              let app = foreground, selected(app.bundle), case let .system(window)? = windowKey,
              let number = windowID, configuration.recordContent, status.state == .running else { return }
        let wasObserving = observing
        observing = true
        defer {
            observing = wasObserving
            if editor.pending === pending { editor.reset() }
        }
        guard refreshPermissions() else { return }
        guard status.state == .running, editor.pending === pending else { return }
        do {
            let input = try SystemNode.editorBoundary(app: app, window: window, element: element,
                                                      ownWindow: editor.ownWindow, leavingApp: leavingApp,
                                                      ownRenderer: ownRenderer, ownBatch: ownAXBatch) {
                self.collecting && self.status.state == .running && self.editor.pending === pending &&
                    self.foreground == app && self.windowKey == .system(window) && self.windowID == number
            }
            guard !isPrivate(input.title, app: app) else { throw ReadFailure.privacy }
            try input.preflight?()
            let metadata = try input.snapshot(labelsPasswordFields: configuration.labelsPasswordFields, untitledPages: configuration.privateTitlesInBrowsersOnly,
                                           content: false, scope: .editor, layout: pages(of: input, app: app))
            // A web window using its page heading as its own title had to
            // prove that match while in focus. Never refresh the heading here.
            if !metadata.document.areas.isEmpty, let title = input.title,
               normalizedTitle(title).contains("privat"), !sameText(title, editor.evidence?.title) {
                throw ReadFailure.privacy
            }
            guard editor.pending === pending, let frame = editor.evidence,
                  frame.document.areas == metadata.document.areas,
                  metadata.target?["role"] == frame.target?["role"],
                  metadata.target?["subrole"] == frame.target?["subrole"],
                  editor.differs(frame.focusedValue) else { return }
            try publish(frame, app: app, number: number, action: .editorValue, hint: nil,
                        sameTarget: false, at: time, stillCurrent: input.stillCurrent)
        } catch let failure as ReadFailure {
            guard collecting, editor.pending === pending else { return }
            guard refreshPermissions() else { return }
            guard status.state == .running else { return }
            switch failure {
            case .privacy, .changedTitle:
                baseline = nil
                shown = nil
                try suppress(at: time)
            case .denied: degrade(.accessibilityDenied)
            case .unavailable, .unstable, .beyond, .noWindow: break
            }
        }
    }

    /// Only for the window in front, once the system confirms it is on a screen.
    private func displays(of key: WindowKey) -> (() -> [CGRect]?)? {
        guard configuration.marksShown, case let .system(window) = key else { return nil }
        if let ownDisplays { return ownDisplays }
        guard case .system = source, let number = identities.exactNumber(window) else { return nil }
        return { ShownRows.displays(with: number) }
    }

    private func dragID(_ node: SystemNode, pointer: Int64, app: AppInfo, ownWindow: NSWindow?,
                        landing: DragLanding? = nil) throws -> Int64? {
        if let landing {
            let peer = landing.recipient
            guard let expected = CGWindowID(exactly: pointer), expected == landing.number,
                  peer.map({ self.selected($0.app.bundle) }) ?? true else { return nil }
            return try identities.verifiedNumber(for: node.key, app: peer?.app ?? app, expected: expected,
                inactive: peer, ownDescriptions: ownWindow == nil ? nil : ownDrag?.windows, bounds: {
                    guard let bounds = try node.bounds(), bounds.contains(landing.point) else { return nil }
                    return bounds
                }, current: {
                    let state = self.permissions()
                    return self.status.state == .running && self.foreground == app && app.isCurrent(ownWindow: ownWindow)
                        && state.accessibilityTrusted && self.readable(state) && landing.current()
                })
        }
        if let ownWindow {
            let host = windowKey == .system(node.key) ? ownWindow : nil
            let id = identities.number(for: node.key, ownWindow: host)
            return pointer == 0 || pointer == id ? id : nil
        }
        guard let expected = CGWindowID(exactly: pointer), expected != kCGNullWindowID else { return nil }
        return try identities.verifiedNumber(for: node.key, app: app, expected: expected, bounds: { try node.bounds() }) {
            let state = self.permissions()
            return self.status.state == .running && self.foreground == app && app.isFrontmost &&
                state.accessibilityTrusted && self.readable(state)
        }
    }

    private func windowNumber<Node: CaptureNode>(for input: Observation<Node>, app: AppInfo,
                                                 localWindow: NSWindow?, canWait: Bool) throws -> Int64? {
        // Pin the ID until a real transition. Never silently promote a
        // published fallback in the middle of an AX replay scope.
        if let windowID { return windowID }
        if case let .local(window) = input.key { return identities.number(for: window) }
        guard case let .system(element) = input.key else { throw ReadFailure.unavailable }
        let own = localWindow == nil ? nil : ownWindowGeometry
        if let localWindow, own == nil {
            return identities.number(for: element, ownWindow: localWindow)
        }
        @MainActor func current() throws -> Bool {
            guard self.status.state == .running, self.foreground == app, self.windowKey == input.key,
                  app.isCurrent(ownWindow: localWindow) else { throw ReadFailure.privacy }
            let state = self.permissions()
            guard localWindow != nil || state.accessibilityTrusted else { throw ReadFailure.denied }
            guard self.readable(state), try input.stillCurrent() else { throw ReadFailure.privacy }
            return true
        }
        if pendingWindow == nil {
            if !canWait, own == nil {
                return try identities.verifiedNumber(for: element, app: app, bounds: { try input.bounds?() },
                                                     current: current) ?? identities.number(for: element, ownWindow: nil)
            }
            _ = try current()
        }
        return try identities.initialNumber(for: element, app: app, bounds: {
            if let bounds = own?.bounds { return bounds() }
            return try input.bounds?()
        }, ownDescriptions: own?.descriptions, final: !canWait)
    }

    /// Keep just the first verified window frame and its original timestamp.
    /// Five more probes at 40 ms intervals leave the main loop free for AX
    /// notifications and mouse callbacks. No retry revisits control values.
    private func waitForWindow<Node: CaptureNode>(_ input: Observation<Node>, frame: Snapshot, hint: SelectionHint?,
                                                  app: AppInfo, localWindow: NSWindow?, at time: Moment) throws {
        guard case let .system(element) = input.key, collecting, try input.stillCurrent(), collecting else {
            throw ReadFailure.privacy
        }
        guard refreshPermissions() else { return }
        guard status.state == .running else { throw ReadFailure.privacy }
        let tick = PendingWindow.interval
        let timer = CaptureTimer(fire: Date().addingTimeInterval(tick), interval: tick, repeats: true) { [weak self] fired in
            guard let self, self.pendingWindow?.timer === fired, !self.observing else { return }
            try? self.resolveWindow(final: false)
        }
        pendingWindow = PendingWindow(app: app, element: element, ownWindow: localWindow,
                                      frame: frame, hint: hint, time: time, timer: timer)
        timer.schedule()
    }

    private func resolveWindow(final: Bool) throws {
        guard let wait = pendingWindow else { return }
        let wasObserving = observing
        observing = true
        defer { observing = wasObserving }
        guard refreshPermissions() else { return }
        guard status.state == .running, pendingWindow?.timer === wait.timer else { return }
        pendingWindow?.remaining -= 1
        let mayRetry = !final && wait.remaining > 1
        // A structural review can be slower than the editor's 70 ms timer.
        // Let the focused sample run first, within the same retry budget.
        if mayRetry, editor.pending != nil, editor.evidence == nil, ContinuousClock.now < wait.deadline { return }
        do {
            let review = try SystemNode.windowReview(allowed: self.readAllowed, app: wait.app, window: wait.element,
                                                     ownWindow: wait.ownWindow, ownBatch: ownAXBatch,
                                                     ownRenderer: ownRenderer)
            // The first frame still belongs to its observation time. Check
            // the current title separately. Never splice it into that frame.
            guard !isPrivate(review.title, app: wait.app) else { throw ReadFailure.privacy }
            guard pendingWindow?.timer === wait.timer else { return }
            let id: Int64
            if review.bounds != nil, let match = try windowNumber(for: review, app: wait.app,
                                                                  localWindow: wait.ownWindow, canWait: true) {
                id = match
            } else {
                // A subsequent window has focus when bounds are absent.
                // Do not borrow its geometry or wait once the budget expires.
                if review.bounds != nil && mayRetry && ContinuousClock.now < wait.deadline { return }
                id = identities.number(for: wait.element, ownWindow: nil)
            }
            // A secure sibling may have appeared since the original read.
            _ = try review.snapshot(labelsPasswordFields: configuration.labelsPasswordFields, untitledPages: configuration.privateTitlesInBrowsersOnly,
                                           content: false, scope: .selection,
                                    websites: configuration.websites(for: wait.app.bundle),
                                    privateTitle: { self.isPrivate($0, app: wait.app) })
            try publish(wait.frame, app: wait.app, number: id, action: nil, hint: wait.hint,
                        sameTarget: false, at: wait.time, ownWindow: wait.ownWindow) {
                try review.stillCurrent() && self.pendingWindow?.timer === wait.timer
            }
            cancelWindowWait()
        } catch let failure as ReadFailure {
            guard pendingWindow?.timer === wait.timer else { return }
            switch failure {
            case .privacy, .changedTitle:
                invalidate()
                try suppress(at: wait.time)
                blocked = true
            case .denied: degrade(.accessibilityDenied)
            case .unavailable, .unstable, .beyond, .noWindow: degrade(.accessibilityUnavailable)
            }
        }
    }

    private func cancelWindowWait() {
        pendingWindow?.timer.invalidate()
        pendingWindow = nil
    }

    private func watchAX(app: AppInfo) {
        notifications.watchAX(app: app, menus: configuration.recordActions,
                              sameFocus: { [weak self] in self?.sameKeyboardFocus($0) == true },
                              markingBegan: markingHandler,
                              contentChanged: contentHandler(app: app),
                              announced: { [weak self] in self?.announced($0, $1, app: app) },
                              changed: { [weak self] selection in
            try? self?.observeSystem(at: .now, selectionNotice: selection != nil)
        }, menuOpened: { [weak self] menu in
            self?.mouse.menuOpened(menu)
        })
    }

    private func watchMouse(app: AppInfo, window: WindowKey, ownWindow: NSWindow? = nil) {
        inactiveMice.removeValue(forKey: app.pid)?.stop()
        mouse.start(for: app, window: window, configuration: configuration, allowed: readAllowed, permissions: pointerPermissions,
                    allowsTitle: { [weak self] in self?.isPrivate($0, app: $1) == false },
                    ownWindow: ownWindow) { [weak self] event in
            guard let self else { return }
            let time = Moment.now
            guard let drag = event.drag, event.window == .system(drag.window) else {
                try? self.observeSystem(at: time, mouse: event, ownWindow: ownWindow)
                return
            }
            // Same-window drop. The two hits are already fixed. Give the
            // host a short turn to handle mouse-up before asking for its
            // updated tree. No delayed hit test or window substitution.
            let generation = self.mouseRegistration.generation
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self] in
                guard let self else { return }
                guard self.mouseRegistration.accepts(targetPID: Int64(event.pid), generation: generation) else {
                    self.mouseRegistration.countStale(generation)
                    return
                }
                try? self.observeSystem(at: time, mouse: event, ownWindow: ownWindow)
            }
        }
        mouse.pinned = { [weak self] stamp in
            guard let self, let pin = self.pins?.pin(for: stamp) else { return nil }
            self.mouseRegistration.recordPin(.pinUsed)
            return pin
        }
        if ownWindow == nil || ownDrag != nil {
            let fixture = ownWindow == nil ? nil : ownDrag
            mouse.routing = DragRouting(top: fixture?.top ?? DragRouting.frontWindow, windows: {
                if let fixture { return fixture.windows() }
                return CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as NSArray?
            }, recipients: { [weak self] in
                guard let self else { return [] }
                if let fixture {
                    guard self.selected(fixture.bundle), fixture.child.isRunning,
                          let process = NSRunningApplication(processIdentifier: fixture.child.processIdentifier),
                          sameText(process.bundleIdentifier, fixture.bundle) else { return [] }
                    let child = AppInfo(bundle: fixture.bundle, name: process.localizedName ?? fixture.bundle,
                                        pid: process.processIdentifier, in: self.configuration)
                    return [InactiveRecipient(app: child, running: process)]
                }
                return self.selectedRecipients()
            })
        }
    }

    // MARK: Press-time evidence

    private func syncPins() {
        // Windows, selections and candidate words also arrive this way.
        guard configuration.recordActions || configuration.recordKeyboardText || configuration.settlesBursts,
              status.state == .running || status.reason == .accessibilityUnavailable,
              status.permissions.accessibilityTrusted, readable(status.permissions) else { stopPins(); return }
        if light {
            // Going through all running applications takes a while. The system says when one comes or goes.
            if appsWatch == nil {
                appsWatch = NSWorkspace.shared.observe(\.runningApplications) { [weak self] _, _ in
                    DispatchQueue.main.async { [weak self] in self?.pinsDue = nil }
                }
            }
            if pins != nil, let pinsDue, ContinuousClock.now < pinsDue { return }
            pinsDue = .now + .seconds(10)
        }
        let started = revision
        if pins == nil { pins = makePins(inline: false) }
        guard let owner = pins else { return }
        if configuration.recordKeyboardText { KeyLayout.shared.start() }
        var apps: [AppInfo] = []
        for process in AppInfo.running(in: configuration) where process.processIdentifier > 0 && !process.isTerminated {
            guard let bundle = process.bundleIdentifier else { continue }
            apps.append(AppInfo(bundle: bundle, name: process.localizedName ?? bundle, pid: process.processIdentifier, in: configuration))
        }
        let attached = AppInfo.attached(in: configuration)
        apps += (attached.dock + attached.surfaces).filter { !apps.contains($0) }
        guard revision == started, pins === owner else { return }
        owner.sync(apps, keys: configuration.observesKeys && status.permissions.inputMonitoring == true)
        guard revision == started, pins === owner else { return }
        // The results below a search field are announced like candidates.
        let lists = attached.methods + attached.surfaces.filter { $0.bundle == "com.apple.Spotlight" || $0.drawsForOthers }
        candidates.removeAll { watch in !lists.contains(watch.app) }
        for method in lists where !candidates.contains(where: { $0.app == method }) && candidateAttempts[method.pid, default: 0] < 5 {
            guard revision == started, pins === owner else { return }
            // An input method that just started may not accept the first request.
            candidateAttempts[method.pid, default: 0] += 1
            let watch = CandidateWatch(method) { [weak self, weak owner] list in
                guard let self, let owner, self.collecting, self.revision == started, self.pins === owner else { return }
                if method.surface {
                    owner.selected(list, app: method)
                    return
                }
                guard !self.blocked, let front = AppInfo.frontmost(in: self.configuration),
                      self.revision == started, self.pins === owner else { return }
                owner.candidate(list, of: method, into: front)
            }
            // Adding the notification can itself process a pause or stop.
            guard revision == started, pins === owner else { return }
            if let watch {
                candidates.append(watch)
                candidateAttempts[method.pid] = 0
            } else if light { pinsDue = .now + .seconds(1) }
        }
    }

    private func makePins(inline: Bool) -> PressPins {
        let generation = revision
        return PressPins(policy: .init(configuration: configuration, titles: TitlePolicy(exclusions: exclusions, browsersOnly: configuration.privateTitlesInBrowsersOnly)),
                         inline: inline, known: knownPages, ready: { [weak self] in
            guard let self, self.revision == generation else { return }
            self.collectPinned()
        }, report: { [weak self] check in
            guard let self, self.revision == generation else { return }
            self.mouseRegistration.recordPin(check)
            // Nobody else has seen it.
            if check == .outOfScope { try? self.suppress(at: .now) }
        }, pasting: { [weak self] in self?.pasting?() }, secure: { if case .system = source { return nil } else { return secured } }())
    }

    private func stopPins() {
        pinsDue = nil
        candidates.removeAll()
        candidateAttempts.removeAll()
        pins?.stop()
        pins = nil
        pinnedRetry?.invalidate()
        pinnedRetry = nil
        pinnedQueue.removeAll()
        selections = RecentSelections()
    }

    /// In-memory gestures for the hidden host. No port is installed.
    /// `queued` reads them on the queues of the installed app, which `hold` keeps back.
    package func watchOwnPress(queued: Bool = false, process: @escaping (CGPoint) -> pid_t? = { _ in getpid() }) throws -> @MainActor (CGEventType, CGEvent) -> Void {
        guard case let .inProcess(bundle, name, _) = source, collecting else { throw CaptureError.wrongSource }
        let reader = makePins(inline: !queued), app = AppInfo(bundle: bundle, name: name, pid: getpid(), in: configuration)
        reader.observe([getpid(): app])
        reader.processAt = process
        reader.windowsAt = { _ in [] }
        pins = reader
        return { type, event in reader.receive(type, event, app: app) }
    }

    /// The same, as seen by the port that covers the whole login session.
    /// `process` stands in for the system's answer about a point, `windows`
    /// for whose windows lie there.
    package func watchOwnSessionPress(queued: Bool = false, layer: Int = 0, windows: @escaping () -> [pid_t] = { [] }, process: @escaping (CGPoint) -> pid_t?) throws -> @MainActor (CGEventType, CGEvent) -> Void {
        guard case let .inProcess(bundle, name, _) = source, collecting else { throw CaptureError.wrongSource }
        let reader = makePins(inline: !queued)
        reader.observe([getpid(): AppInfo(bundle: bundle, name: name, pid: getpid(), in: configuration)])
        reader.processAt = process
        reader.windowsAt = { _ in windows().map { (pid: $0, layer: layer, number: 0) } }
        pins = reader
        return { type, event in reader.receive(type, event, app: nil) }
    }

    package func hold(_ seconds: TimeInterval) { pins?.hold(seconds) }

    /// The hidden host never becomes the front application itself.
    package func announceOwnWindow(_ window: AXUIElement) {
        guard case let .inProcess(bundle, name, _) = source else { return }
        announced(window, .window, app: AppInfo(bundle: bundle, name: name, pid: getpid(), in: configuration))
    }

    /// The hidden host stands in for an input method typing into itself.
    package func watchOwnCandidates() throws -> @MainActor (AXUIElement) -> Void {
        guard case let .inProcess(bundle, name, _) = source, let pins else { throw CaptureError.wrongSource }
        let method = AppInfo(bundle: "invalid.example.inputmethod.Synthetic", name: name, pid: getpid())
        let front = AppInfo(bundle: bundle, name: name, pid: getpid())
        return { pins.candidate($0, of: method, into: front) }
    }

    private func reviewed(_ key: WindowKey, title: String? = nil, refused: Bool = false) {
        guard case let .system(window) = key else { return }
        reviewedWindows.removeAll { $0.window == window }
        refusedWindows.removeAll { $0 == window }
        if refused { refusedWindows.append(window) } else { reviewedWindows.append((window, title ?? "", Date())) }
        if reviewedWindows.count > 64 { reviewedWindows.removeFirst() }
        if refusedWindows.count > 64 { refusedWindows.removeFirst() }
    }

    private func learn(_ key: WindowKey, _ pages: [AnyHashable]) {
        guard case let .system(window) = key else { return }
        knownPages.learn(window, pages.map { $0.base as! AXUIElement })
    }

    /// Its page was read and may be recorded: since the action, or under the
    /// title that the window had then.
    private func placed(_ pin: PressPin, since time: Date) -> Bool {
        !pin.unplaced || reviewedWindows.contains { $0.window == pin.window && ($0.time >= time || (!pin.moved && $0.title == pin.title ?? "")) }
    }

    private func settled(_ stamp: UInt64) {
        guard stamp != 0, !pinnedSettled.contains(stamp) else { return }
        pinnedSettled.append(stamp)
        if pinnedSettled.count > 128 { pinnedSettled.removeFirst() }
    }

    private func announced(_ element: AXUIElement, _ notice: CaptureNotifications.Notice, app: AppInfo) {
        switch notice {
        case .list: pins?.selected(element, app: app)
        case .text: if configuration.settlesBursts { pins?.selectedText(element, app: app) }
        case .window: if configuration.settlesBursts { pins?.window(element, app: app) }
        }
    }

    private func wrote(window: WindowKey, pinned: Bool) {
        guard configuration.settlesBursts else { return }
        writtenWindows.append((window, pinned, Date()))
        if writtenWindows.count > 16 { writtenWindows.removeFirst() }
    }

    private enum Repetition { case written, undecided, new }

    /// Whether the full observation already wrote this reading, or still
    /// may while its window stays in front.
    private func repetition(_ action: PinnedAction, selected: RecentSelections.Sample?, closing: Bool) -> Repetition {
        switch action.kind {
        case .selectedText:
            return selections.matches(selected) ? .written : .new
        case .field:
            // The regular observer reads the focused editor as well.
            guard editor.tracks(action.pin.element) else { return .new }
            if !editor.differs(action.pin.fields["value"]) { return .written }
            return editor.pending != nil && !closing && Date().timeIntervalSince(action.time) < 1.5 ? .undecided : .new
        case .window:
            guard let window = action.pin.window.map(WindowKey.system) else { return .written }
            if windowKey == window && windowID != nil { return .written }
            if writtenWindows.contains(where: { $0.window == window && $0.time > action.time.addingTimeInterval(-1) }) { return .written }
            let reading = windowKey == window || (windowKey == nil && foreground == action.pin.app)
            return reading && !closing && Date().timeIntervalSince(action.time) < 1.5 ? .undecided : .new
        default: return .new
        }
    }

    private func collectPinned(closing: Bool = false, waitingForText: Bool = false) {
        guard let pins else { return }
        // An AppKit ownership check during take can retire the reader.
        let ready = pins.take(closing: closing, waitingForText: waitingForText)
        guard self.pins === pins else { return }
        pinnedQueue += ready
        schedulePinned()
    }

    /// A typed run precedes the press or command that closed it.
    private func settleTyped() {
        guard configuration.recordKeyboardText, let pins else { return }
        collectPinned(waitingForText: true)
        guard self.pins === pins else { return }
        settlePinned(textOnly: true)
    }

    private func schedulePinned() {
        guard pinnedRetry == nil, !pinnedQueue.isEmpty else { return }
        // The regular path already holds this gesture on the main queue.
        // Give it one turn, then keep the reading that cannot go stale.
        let timer = CaptureTimer(interval: 0.35, repeats: false) { [weak self] fired in
            guard let self, self.pinnedRetry === fired else { return }
            self.pinnedRetry = nil
            if self.observing || self.writing { self.schedulePinned() } else { self.settlePinned(all: true) }
        }
        pinnedRetry = timer
        timer.schedule()
    }

    /// Write what the full observation could not. With a window, only
    /// gestures that belong elsewhere and can no longer be matched there.
    private func settlePinned(all: Bool = false, textOnly: Bool = false, closing: Bool = false,
                              before window: WindowKey? = nil) {
        guard let reader = pins else { return }
        let started = revision
        // Both permission providers and AX may deliver a pause, a restart
        // or a revocation. Revocation alone can replace the press reader
        // without starting a new session.
        func current() -> Bool { started == revision && pins === reader && collecting }
        collectPinned(closing: closing)
        guard current(), !pinnedQueue.isEmpty else { return }
        let ready = pinnedQueue.filter {
            textOnly ? $0.isText : all || ($0.pin.window.map(WindowKey.system) != window)
        }
        guard !ready.isEmpty else { return }
        defer { schedulePinned() }
        pinnedQueue.removeAll { action in ready.contains { $0.stamp == action.stamp } }
        for action in ready {
            guard current() else { return }
            // The reading itself checked the title, the site and the control.
            // The review adds password fields elsewhere in the window, which
            // do not withhold it here.
            let checked = configuration.skipsUnreadableParts && configuration.labelsPasswordFields
            func reviewed(_ window: AXUIElement) -> Bool { reviewedWindows.contains { $0.window == window } }
            let refused = ([action.pin] + action.ends).contains { $0.window.map(refusedWindows.contains) == true }
            let labelled = ([action.pin] + action.ends).allSatisfy {
                $0.attached || ($0.window.map { reviewed($0) || (checked && !refusedWindows.contains($0)) } ?? true)
            }
            if !action.needsReview, pinnedSettled.contains(action.stamp) { mouseRegistration.recordPin(.matched); continue }
            // Text or a list can wait for its window's first structural
            // review. Neither is ever reduced to a bare role.
            let placed = ([action.pin] + action.ends).allSatisfy { self.placed($0, since: action.time) }
            if !refused, !placed || (action.needsReview && !labelled) {
                if !closing, Date().timeIntervalSince(action.time) < 5 { pinnedQueue.append(action) }
                else { mouseRegistration.recordPin(.dropUnreviewed) }
                continue
            }
            if !action.needsReview { settled(action.stamp) }
            guard Date().timeIntervalSince(action.time) < 15 else { mouseRegistration.recordPin(.dropExpired); continue }
            let selected: RecentSelections.Sample?
            if case let .selectedText(text, range) = action.kind {
                selected = .init(pid: action.pin.app.pid, tick: action.facts.seen.tick,
                                 control: action.pin.element, text: text, range: range)
            } else { selected = nil }
            switch repetition(action, selected: selected, closing: closing) {
            case .written: mouseRegistration.recordPin(.matched); continue
            case .undecided: pinnedQueue.append(action); continue
            case .new: break
            }
            let flags = permissions()
            guard current() else { return }
            guard flags.accessibilityTrusted, readable(flags) else {
                mouseRegistration.recordPin(.dropPermission)
                continue
            }
            guard !([action.pin] + action.ends).contains(where: { $0.window.map(refusedWindows.contains) == true }) else {
                mouseRegistration.recordPin(.dropSecure)
                continue
            }
            do {
                // Rows stay in time order. A late gesture moves by less
                // than its own delay.
                let time = max(action.time, lastRow ?? action.time)
                let before = status.eventCount
                let body = pinnedBody(action, labelled: labelled)
                var facts = action.facts
                facts.missing = action.pin.missing + action.ends.flatMap(\.missing)
                // A panel of the system is known by the window under the pointer.
                if body["window"] != nil, action.ends.isEmpty { facts.missing.removeAll { $0 == MissingPart("window", .unknown) } }
                // One that has neither a number nor a title, as when a menu has closed again, says nothing of itself.
                if body["window"] == nil, action.isGesture, !facts.missing.contains(where: { $0.part == "window" }) { facts.missing.append(MissingPart("window", .unknown)) }
                if case .scroll = action.kind {} else if !labelled { facts.missing.append(MissingPart("target", .unknown)) }
                // Neither an identity nor a title. Nothing to tell apart.
                if case .window = action.kind, body["window"] == nil { continue }
                // A save panel is already part of the tree of its host.
                if let window = action.pin.window, action.pin.app.surface, !action.pin.app.drawsForOthers, action.pin.app != foreground,
                   let number = identities.exactNumber(window).map(Int64.init),
                   let tree = surfaceTree(action.pin.app, window: window, number: number, at: time) {
                    guard current() else { return }
                    facts.screen = tree.frame.read
                    facts.missing += tree.frame.missing
                    try appendTree(pinnedKind(action), facts, at: time, body: body.merging(tree.fields) { own, _ in own },
                                   app: action.pin.app, window: number)
                } else {
                    // The window moved on before its interface could be read.
                    guard current() else { return }
                    if action.showsInterface { facts.missing.append(MissingPart("interface", configuration.recordContent ? .unknown : .off)) }
                    try append(pinnedKind(action), facts, at: time, body: body)
                }
                guard current() else { return }
                if action.isInput { acted() }
                if status.eventCount != before { selections.remember(selected) }
                if case .field = action.kind, editor.tracks(action.pin.element) {
                    editor.remember(action.pin.fields["value"], keepValue: canCompareInput)
                }
                if case .window = action.kind, let window = action.pin.window { wrote(window: .system(window), pinned: true) }
                if let window = action.pin.window, windowKey == .system(window), slow.contains(window), let foreground {
                    if light { hasten() } else { collect(window, app: foreground) }
                }
                mouseRegistration.recordPin(labelled ? .kept : .keptPlain)
            } catch { return }
        }
    }

    /// What a panel such as Spotlight showed once its input had settled. A
    /// panel that closed again, or did not change, adds nothing.
    private func surfaceTree(_ app: AppInfo, window: AXUIElement, number: Int64, at time: Date) -> (fields: [String: JSONValue], frame: Snapshot)? {
        guard let reader = pins, configuration.recordContent, configuration.compactTrees, !observing, status.permissions.secureInput == false,
              let segment = try? SegmentStore.segmentTime(for: time).start else { return nil }
        observing = true
        defer { observing = false }
        guard let input = try? SystemNode.surface(allowed: readAllowed, app: app, window: window),
              !isPrivate(input.title, app: app),
              let frame = try? input.snapshot(labelsPasswordFields: configuration.labelsPasswordFields,
                                              untitledPages: configuration.privateTitlesInBrowsersOnly, content: true, scope: .tree,
                                              websites: configuration.websites(for: app.bundle),
                                              privateTitle: { self.isPrivate($0, app: app) }),
              !frame.rows.isEmpty, (try? input.stillCurrent()) == true, collecting, refreshPermissions(),
              pins === reader, status.state == .running else { return nil }
        let digest = frame.screenDigest
        if let last = surfaceScreen, last.window == number, last.segment == segment, last.digest == digest { return nil }
        surfaceScreen = (number, segment, digest)
        return (trees.fields(frame, pid: app.pid, window: number, segment: segment), frame)
    }

    private func pinnedKind(_ action: PinnedAction) -> String {
        switch action.kind {
        case .click: return "mouse.click"
        case .contextMenu: return "mouse.context_menu"
        case .drag: return "mouse.drag"
        case .text: return "keyboard.text_input"
        case .field: return "local.editor_edit"
        case .selection, .selectedText: return "selection.changed"
        case .window: return "window.changed"
        case .scroll: return "mouse.scroll"
        case .command(let name):
            // Same rule as a reviewed command: Return in a single-line
            // field submits, unless it only commits a composition.
            return name == "return" && action.modifiers.isEmpty && !action.pin.composing &&
                (action.pin.fields["role"] == kAXTextFieldRole ||
                    (configuration.skipsUnreadableParts && action.pin.fields["role"] != kAXTextAreaRole))
                ? "keyboard.submit" : "keyboard.shortcut"
        }
    }

    private func pinnedBody(_ action: PinnedAction, labelled: Bool) -> [String: JSONValue] {
        /// A gesture without a window of its own does not get the one in front.
        func window(_ pin: PressPin, pointer: Int64, gesture: Bool = false) -> JSONValue? {
            guard let element = pin.window, !gesture || pin.owned else {
                if pin.app.surface, pointer > 0 { return .object(["windowID": .int(pointer)]) }
                return pin.app.isDock && pointer > 0 ? .object(["windowID": .int(pointer), "title": .string("Dock")]) : nil
            }
            var fields = [String: JSONValue]()
            var number = windowKey == .system(element) ? windowID : nil
            number = number ?? identities.known(element) ?? identities.exactNumber(element).map(Int64.init)
            if number == nil, pin.owned, pointer > 0, let id = CGWindowID(exactly: pointer),
               identities.owner(of: id) == nil { number = pointer }
            fields["windowID"] = number.map(JSONValue.int)
            if let title = nonemptyTitle(pin.title) {
                fields["title"] = .string(configuration.recordContent ? title : "")
            }
            fields["url"] = labelled ? pin.url.map(JSONValue.string) : nil
            return fields.isEmpty ? nil : .object(fields)
        }
        func target(_ pin: PressPin) -> JSONValue {
            .object((labelled ? pin.fields : pin.plain).written.mapValues(JSONValue.string))
        }
        var body: [String: JSONValue] = action.pin.unnamed ? [:] : ["app": action.pin.app.json]
        let primary = window(action.pin, pointer: action.pointerWindow, gesture: action.isGesture)
        body["window"] = primary
        if labelled { body["clues"] = action.pin.clues?.json }
        var keyboard: [String: JSONValue] = action.pin.fields.isEmpty ? [:] : ["target": target(action.pin)]
        switch action.kind {
        case .selection(let items):
            var selection: [String: JSONValue] = ["target": target(action.pin)]
            if !items.isEmpty { selection["selectedItems"] = .array(items.map { .object($0.written.mapValues(JSONValue.string)) }) }
            body["selection"] = .object(selection)
            return body
        case .selectedText(let text, let range):
            var selection: [String: JSONValue] = ["target": target(action.pin), "selectedText": .string(text)]
            if let range { selection["selectedRange"] = .object(["location": .int(Int64(range.location)), "length": .int(Int64(range.length))]) }
            body["selection"] = .object(selection)
            return body
        case .window: return body
        case .scroll(let run):
            body["scroll"] = run.json
            return body
        case .field(let delta):
            let named = action.pin.fields.filter { ["role", "subrole", "identifier", "value"].contains($0.key) }
            body["editor"] = .object(named.mapValues(JSONValue.string))
            body["edit"] = .object(["source": .string(VisibleEdit.Source.axValueDelta.rawValue),
                                    "location": .int(Int64(delta.oldRange.location)), "length": .int(Int64(delta.insertedUTF16Length)),
                                    "text": .string(delta.insertedText), "keyActivity": .bool(true)])
            return body
        case .text(let text, let delivered):
            keyboard["text"] = .string(text)
            // A Chinese layout types ； for the key that delivers ; here.
            if delivered != text { keyboard["delivered"] = .string(delivered) }
            body["keyboard"] = .object(keyboard)
            return body
        case .command(let name):
            keyboard["keyEquivalent"] = .string(name)
            if !action.modifiers.isEmpty { keyboard["modifiers"] = .array(action.modifiers.map { .string($0.rawValue) }) }
            body["keyboard"] = .object(keyboard)
            return body
        case .click, .contextMenu, .drag: break
        }
        var mouse: [String: JSONValue] = ["button": .string(action.button.rawValue)]
        if !action.modifiers.isEmpty { mouse["modifiers"] = .array(action.modifiers.map { .string($0.rawValue) }) }
        if case .drag(let end) = action.kind {
            func endpoint(_ pin: PressPin, _ owner: JSONValue?) -> JSONValue? {
                if pin.unnamed { return nil }
                var value: [String: JSONValue] = ["app": pin.app.json, "element": target(pin)]
                value["window"] = owner
                return .object(value)
            }
            mouse["origin"] = endpoint(action.pin, primary)
            mouse["destination"] = endpoint(end, end.owned == action.pin.owned && end.window == action.pin.window ? primary : window(end, pointer: 0, gesture: true))
        } else {
            if !action.pin.unnamed { mouse["target"] = target(action.pin) }
            if case .click = action.kind, action.count > 1 { mouse["clickCount"] = .int(Int64(action.count)) }
        }
        body["mouse"] = .object(mouse)
        return body
    }

    private func stopInactiveMice(_ reason: HandoffCheck = .tabDropScope) {
        activationWatches.removeAll()
        endHandoff(reason)
        for observer in inactiveMice.values { observer.stop() }
        inactiveMice.removeAll()
    }

    private func selectedRecipients() -> [InactiveRecipient] {
        var recipients: [InactiveRecipient] = []
        for process in AppInfo.running(in: configuration) {
            let pid = process.processIdentifier
            guard pid > 0, pid != foreground?.pid, !process.isTerminated,
                  let bundle = process.bundleIdentifier else { continue }
            let app = AppInfo(bundle: bundle, name: process.localizedName ?? bundle, pid: pid, in: configuration)
            let recipient = InactiveRecipient(app: app, running: process)
            if recipient.current { recipients.append(recipient) }
        }
        return recipients
    }

    // Only activation notifications, never background text or key events,
    // are requested on discovery. A received click can also supply proof.
    private func refreshInactiveMice() {
        let activation = foreground == nil && configuration.recordKeyboard && status.permissions.inputMonitoring == true &&
            status.permissions.secureInput == false
        guard configuration.recordActions || activation, status.state == .running, status.permissions.accessibilityTrusted,
              readable(status.permissions) else { stopInactiveMice(); return }
        var live = Set<pid_t>()
        for recipient in selectedRecipients() {
            live.insert(recipient.app.pid)
            if configuration.recordActions { _ = watchInactive(recipient) }
            if activation { watchActivation(recipient) }
        }
        for pid in inactiveMice.keys where !live.contains(pid) { inactiveMice.removeValue(forKey: pid)?.stop() }
        for pid in activationWatches.keys where !live.contains(pid) { activationWatches[pid] = nil }
        if let route = handoff, !route.current || !live.contains(route.recipient.app.pid) ||
            (route.focus != nil && (try? SystemNode.recipientFocus(allowed: self.readAllowed, route.recipient, window: route.window,
                                                                   pointer: route.verifiedPointer)) != route.focus) {
            endHandoff()
        }
    }

    private func watchActivation(_ recipient: InactiveRecipient, beforeAdding: (@Sendable () -> Void)? = nil) {
        let pid = recipient.app.pid
        if let watch = activationWatches[pid], !watch.failed, watch.recipient.current { return }
        let permitted = readAllowed
        activationWatches[pid] = ActivationWatch(recipient, focus: activationFocus, beforeAdding: beforeAdding) { [weak self] watch, hint in
            guard let self else { return }
            // A permission provider or AX read can re-enter this session.
            // Never continue a retired hint on a new watch for the same PID.
            let sequence = watch.sequence
            let current = {
                permitted() && self.foreground == nil && self.activationWatches[pid] === watch &&
                    watch.sequence == sequence
            }
            guard current() else { return }
            if hint == .initialFocus {
                guard self.handoff == nil, !self.observing else { return }
                let flags = self.permissions()
                guard current(), self.handoff == nil, flags.accessibilityTrusted,
                      flags.inputMonitoring == true, flags.secureInput == false else { return }
            }
            if hint == .inactive {
                if self.handoff?.recipient.app == recipient.app { self.endHandoff(.tabDropDeactivated) }
                return
            }
            guard !self.observing else { return }
            guard recipient.current, let window = try? SystemNode.activatedWindow(allowed: current, recipient) else {
                guard current() else { return }
                // Activation can be announced before the AX window is ready.
                // A hint grants nothing; only an existing, confirmed focus
                // is lost here. Explicit deactivation above retires both.
                if self.handoff?.recipient.app == recipient.app,
                   self.handoff?.focus != nil || !recipient.current { self.endHandoff() }
                return
            }
            guard current(), hint != .initialFocus || self.handoff == nil else { return }
            self.recipientAction(recipient, observer: nil, window: window, pointer: 0, click: nil,
                                 activated: current, at: .now)
        }
    }

    package var ownActivationReady: Bool { activationWatches[getpid()]?.ready == true }

    package var ownActivationSettled: Bool { ownActivationReady && !activationFocus.looking }

    package func watchOwnActivation(window: NSWindow, lookup: (@Sendable () -> Bool)? = nil,
                                    beforeAdding: (@Sendable () -> Void)? = nil) throws {
        guard case let .inProcess(bundle, name, _) = source, foreground == nil, status.state == .running,
              selected(bundle), configuration.recordKeyboard, status.permissions.inputMonitoring == true,
              status.permissions.accessibilityTrusted else { throw CaptureError.wrongSource }
        let app = AppInfo(bundle: bundle, name: name, pid: getpid(), in: configuration)
        activationFocus.ownLookup = lookup
        watchActivation(InactiveRecipient(app: app, ownWindow: window), beforeAdding: beforeAdding)
    }

    /// In-memory gestures for the separate, hidden test app. Unlike
    /// watchOwnMouse this keeps ownWindow and ownDescriptions nil.
    package func watchHandoffPeer(_ peer: Process) throws -> @MainActor (CGEventType, CGEvent) -> Void {
        let bundle = "org.example.test.HandoffPeer"
        guard case .inProcess = source, peer.isRunning, AXIsProcessTrusted(),
              let running = NSRunningApplication(processIdentifier: peer.processIdentifier),
              running.bundleIdentifier == bundle, running.activationPolicy == .prohibited,
              running.executableURL?.resolvingSymlinksInPath() == peer.executableURL?.resolvingSymlinksInPath()
        else { throw CaptureError.wrongSource }
        let app = AppInfo(bundle: bundle, name: "HandoffPeer", pid: peer.processIdentifier)
        guard let observer = watchInactive(InactiveRecipient(app: app, running: running, hiddenPeer: peer))
        else { throw CaptureError.wrongSource }
        return observer.enqueue
    }

    private func watchInactive(_ recipient: InactiveRecipient) -> MouseObserver? {
        let app = recipient.app
        guard configuration.recordActions, status.state == .running, selected(app.bundle), recipient.current,
              foreground?.pid != app.pid else { return nil }
        if let existing = inactiveMice[app.pid], existing.matches(recipient) { return existing }
        inactiveMice.removeValue(forKey: app.pid)?.stop()
        let observer = MouseObserver(reportTo: mouseRegistration)
        observer.start(for: app, window: nil, configuration: configuration, allowed: readAllowed, permissions: pointerPermissions,
                       allowsTitle: { [weak self] in self?.isPrivate($0, app: $1) == false },
                       ownWindow: recipient.ownWindow, inactive: recipient) { [weak self, weak observer] event in
            guard let self, let observer, self.inactiveMice[app.pid] === observer else { return }
            guard case .click = event.action, event.pid == app.pid, case .system(let window) = event.window,
                  let pointer = CGWindowID(exactly: event.pointerWindow) else { return }
            self.recipientAction(recipient, observer: observer, window: window, pointer: pointer,
                                 click: event, at: .now)
        }
        guard observer.registration.pid == app.pid else { return nil }
        inactiveMice[app.pid] = observer
        if configuration.recordKeyboard {
            observer.onPress = { [weak self, weak observer] window, id in
                guard let self, let observer, self.handoff == nil, self.foreground == nil,
                      self.inactiveMice[app.pid] === observer else { return nil }
                guard self.refreshPermissions() else { return nil }
                let route = CommandHandoff(recipient, window, nil, id, observer.registration)
                route.awaitingRelease = true
                self.beginHandoff(route)
                return { [weak self, weak route] in
                    if let route, self?.handoff === route, route.awaitingRelease { self?.endHandoff(.tabDropCancelled) }
                }
            }
        }
        return observer
    }

    /// Keep each verified action self-contained. No foreground switch,
    /// selection, editor state or shared diff base is inferred.
    private func recipientAction(_ recipient: InactiveRecipient, observer: MouseObserver?, window: AXUIElement,
                                 pointer: CGWindowID, click: MouseObservation?, signal: KeyboardCommand? = nil,
                                 activated: (() -> Bool)? = nil, at time: Moment) {
        let app = recipient.app
        let route = handoff
        let activation = activated != nil
        let firstTab = signal != nil && route?.trackedTab === signal
        var drop: HandoffCheck = .tabDropScope
        var step = RecipientCheck.vetoPress
        var focusFacts = Set<RecipientCheck>()
        var outcome = MouseCount.scopeRejected
        defer {
            if click != nil { for fact in focusFacts { mouseRegistration.note(fact) } }
            if click != nil { mouseRegistration.count(status.reason == .sinkFailure ? .writeFailed : outcome) }
            if firstTab, let route {
                finishTab(route, outcome == .written ? nil : drop)
            }
            if outcome != .written, handoff?.recipient.app == app, activated?() != false {
                endHandoff(click != nil ? .tabDropClick : activation ? .tabDropActivation : drop)
            }
        }
        if firstTab { mouseRegistration.recordHandoff(.tabReview) }
        if observing { drop = .tabDropBusy }
        if let click, click.stamp != 0, pinnedSettled.contains(click.stamp) { outcome = .stale; return }
        guard collecting, !observing, selected(app.bundle), click == nil || configuration.recordActions,
              foreground?.pid != app.pid, recipient.current else { return }
        observing = true
        defer { observing = false }
        guard refreshPermissions() else { return }
        // Only the bracket inside verifiedNumber contributes to these
        // counters. The preceding observation and final write review share
        // several of the same closures.
        var verifying = false
        func report(_ reason: WindowCheck) {
            if verifying { self.mouseRegistration.recordVerification(reason) }
        }
        func eligible() -> Bool {
            guard collecting, status.state == .running else { report(.stateNotRunning); return false }
            guard status.permissions.accessibilityTrusted else { report(.accessibilityLost); return false }
            if click != nil { return true }
            guard foreground == nil else { report(.foregroundBusy); return false }
            guard configuration.recordKeyboard else { report(.keyboardDisabled); return false }
            guard status.permissions.inputMonitoring == true, status.permissions.secureInput == false else { report(.monitoringLost); return false }
            if let activated {
                guard activated(), let watch = activationWatches[app.pid], watch.ready, watch.recipient.current else {
                    report(.activationExpired)
                    return false
                }
                return true
            }
            guard let route else { report(.routeMissing); return false }
            guard handoff === route else { report(.routeChanged); return false }
            guard route.current else { report(.routeExpired); return false }
            return true
        }
        guard eligible() else { drop = .tabDropPermissions; return }
        let generation = observer?.registration.generation
        let own = recipient.ownWindow == nil ? nil : ownWindowGeometry
        do {
            guard click?.pressAllowed != false else { throw ReadFailure.privacy }
            let directed = click?.handoffPoint != nil
            var pointerOnly = false
            var latestFocus: AXUIElement?
            let evidence = directed && pointer != 0
                ? SystemNode.PointerWindow(number: pointer, ownDescriptions: own?.descriptions)
                : (signal != nil ? route?.verifiedPointer : nil)
            let hitWindow = window
            var candidate: AXUIElement?
            var windowNavigation = false
            func registered() -> Bool {
                if let observer, let generation {
                    guard inactiveMice[app.pid] === observer else { report(.observerChanged); return false }
                    let registration = observer.registration
                    guard registration.accepts(targetPID: Int64(app.pid), generation: generation) else {
                        if registration.pid == nil { report(.registrationMissing) }
                        else if registration.generation != generation { report(.generationChanged) }
                        else { report(.registrationPID) }
                        return false
                    }
                }
                guard collecting else { report(.notCollecting); return false }
                guard recipient.current else { report(.recipientExpired); return false }
                return true
            }
            func current(_ input: Observation<SystemNode>) throws -> Bool {
                guard registered() else { return false }
                guard try input.stillCurrent() else { report(.inputNotCurrent); return false }
                guard refreshPermissions() else { return false }
                guard eligible() else { report(.notEligible); return false }
                return true
            }
            func resolve(_ required: AXUIElement?) throws -> (Observation<SystemNode>, Int64)? {
                pointerOnly = false
                latestFocus = nil
                let input = try SystemNode.recipientObservation(allowed: activated ?? self.readAllowed, window: hitWindow, hit: click?.target, recipient: recipient,
                    ownBatch: ownAXBatch, ownRenderer: ownRenderer, secure: status.permissions.secureInput != false, directed: directed, pointer: evidence,
                    otherHit: click?.otherHit, point: click?.handoffPoint, checkedFocus: { latestFocus = $0 },
                    separateFocus: { pointerOnly = true }, newReceiver: { candidate = $0 },
                    buttonReport: { [weak self] fact in
                        guard let self else { return }
                        self.mouseRegistration.recordButton(fact)
                        if fact == .buttonFirst || fact == .buttonSecond {
                            guard let live = self.handoff, live.recipient.app == app else {
                                self.mouseRegistration.recordButton(.hitNoRoute)
                                return
                            }
                            self.mouseRegistration.recordButton(live.sawTab ? .hitTabArrived : .hitTabNotSeen)
                        }
                    },
                    report: report, step: { phase in
                        switch phase {
                        case .missingKey, .otherKey, .noFocusElement, .focusIsWindow, .focusIsControl, .samePhysicalWindow,
                             .keyListedSeparately, .keyNumberUnknown, .keyNumberDifferent, .keyNumberSame, .keyOwnerMismatch,
                             .focusOwnerHit, .focusOwnerKey, .pointerOnHit, .pointerOnKey, .pointerOnNeither,
                             .focusMoved, .focusLost, .receiverButton:
                            focusFacts.insert(phase)
                        default: step = phase
                        }
                    })
                let window = input.root.key
                guard window == hitWindow || (directed && input.focused != nil &&
                      (input.target == nil || (input.target?.window == window && input.target?.key != click?.target)))
                else { throw ReadFailure.privacy }
                if let required, window != required || input.focused == nil || pointerOnly {
                    mouseRegistration.recordVerification(.receiverChangedAgain)
                    throw ReadFailure.privacy
                }
                step = .vetoTitle
                guard !isPrivate(input.title, app: app) else { throw ReadFailure.privacy }
                // The two hits own the click, even before AXFrontmost turns
                // true. The matching pointer ID and bounds are mandatory below.
                // Never substitute a click target for a keyboard focus.
                if signal != nil, input.focused?.key != route?.focus {
                    // A directed window-level Tab can move focus off the
                    // window itself before deferred review. The new control
                    // must belong to the same active receiver. It cannot
                    // become the command target or replace the pinned scope.
                    guard let signal, signal.name == "tab", signal.modifiers.isEmpty,
                          let route, route.verifiedPointer?.number == pointer,
                          route.window == window, route.focus == window, input.focused != nil else {
                        drop = .tabDropFocus
                        return nil
                    }
                    windowNavigation = true
                    if firstTab { mouseRegistration.recordHandoff(.tabWindowNavigation) }
                }
                verifying = click != nil
                defer { verifying = false }
                // Some direct deliveries have no pointer window number. Always
                // require a unique, stable PID + AX bounds match. A nonzero
                // pointer number must additionally agree with that match.
                report(window == hitWindow ? .rootIsHit : window == click?.otherHit ? .rootIsRelease : .rootIsKey)
                drop = .tabDropNumber
                let number = try identities.verifiedNumber(for: window, app: app,
                    expected: pointer == 0 ? nil : pointer, inactive: recipient, ownDescriptions: own?.descriptions,
                    report: report,
                    bounds: {
                        if own?.bounds != nil { report(.boundsOwn) }
                        let bounds = try own?.bounds.map { $0() } ?? input.bounds?()
                        if bounds == nil { report(.boundsUnavailable) }
                        if let point = click?.handoffPoint, bounds?.contains(point) != true {
                            if bounds != nil { report(.boundsOutside) }
                            focusFacts.insert(bounds == nil ? .geometryMissing : .pointOutside)
                            return nil
                        }
                        return bounds
                    }, current: { try current(input) }, ownerConflict: { focusFacts.insert(.cachedOwnerConflict) })
                return number.map { (input, $0) }
            }
            var verified = try resolve(nil)
            if verified == nil, let next = candidate, directed, next != hitWindow {
                // AX activation caught up during the number probe. The
                // previous input was provisional. Rebuild once from the
                // original gesture and require the independently seen key.
                guard registered(), selected(app.bundle), foreground?.pid != app.pid,
                      click?.pressAllowed == true, pointer != 0 else { return }
                guard refreshPermissions() else { return }
                guard eligible() else { return }
                mouseRegistration.recordVerification(.receiverRebuild)
                verified = try resolve(next)
                if verified != nil { mouseRegistration.recordVerification(.rebuiltVerified) }
            }
            guard let (input, number) = verified else {
                if click != nil, pointer != 0 { mouseRegistration.note(.pointerRejected) }
                return
            }
            let window = input.root.key
            drop = .tabDropValidation
            if click != nil, pointer != 0 { mouseRegistration.note(.pointerMatched) }
            var action = click?.action
            if let signal, let focus = input.focused {
                action = try signal.action(focus: focus, wasNonempty: false, hasEditorContext: false)
            }
            let sites = configuration.websites(for: app.bundle)
            let deny = { (title: String) in self.isPrivate(title, app: app) }
            step = .vetoTree
            var frame = try input.snapshot(labelsPasswordFields: configuration.labelsPasswordFields, untitledPages: configuration.privateTitlesInBrowsersOnly,
                                           content: !activation && configuration.recordContent,
                                           scope: action?.requestsAX == true ? .tree : .selection,
                                           rowHit: click != nil, applicationName: app.name,
                                           websites: sites, privateTitle: deny)
            if windowNavigation { frame.target = nil }
            // A secure sibling can appear while the receiving window is
            // becoming key. Never release a queued command on a failed click.
            if directed, configuration.recordContent {
                step = .vetoReview
                let check = try input.snapshot(labelsPasswordFields: configuration.labelsPasswordFields, untitledPages: configuration.privateTitlesInBrowsersOnly,
                                           content: false, scope: .selection, websites: sites, privateTitle: deny)
                guard check.document.areas == frame.document.areas else { throw ReadFailure.privacy }
            }
            guard try current(input) else { return }
            if pointerOnly {
                // The gesture passed the hit, point, geometry, privacy and
                // full recheck above. Do not inherit a keyboard route.
                guard directed, click != nil, signal == nil else { return }
                if handoff?.recipient.app == app { endHandoff(.tabDropPointerOnly) }
                mouseRegistration.note(.pointerOnly)
            } else if signal == nil, directed || input.focused != nil, let id = CGWindowID(exactly: number) {
                // Retain only the pending named command on this very press.
                // A confirmed keyboard route is never rebound to a new window.
                if window != hitWindow, let route, route === handoff, route.current,
                   route.awaitingRelease, route.focus == nil, route.recipient.app == app,
                   route.registration === observer?.registration, route.window == hitWindow,
                   route.number == id {
                    route.window = window
                }
                let focus = directed ? latestFocus : input.focused?.key
                if directed, focus != input.focused?.key, let route, route === handoff,
                   route.awaitingRelease, route.recipient.app == app, route.number == id,
                   route.pending?.0.name != "tab" {
                    // A control-specific command may have addressed the
                    // previous focus. Never reinterpret it at the new one.
                    route.pending = nil
                }
                beginHandoff(CommandHandoff(recipient, window, focus, id, observer?.registration))
                if directed, let route = handoff, route.window == window, route.number == id,
                   route.recipient.app == app { route.verifiedPointer = evidence }
            } else if click != nil, route?.recipient.app == app {
                endHandoff()
            }
            if let action {
                let (kind, body) = frame.event(action, app: app, windowID: number, previousRows: nil)
                drop = .tabDropWrite
                shown = nil
                var facts = RecordFacts(click == nil ? .keyboard : .mouse, click?.events ?? signal.map { [$0.facts] } ?? [EventFacts]())
                facts.screen = frame.read
                if action.requestsAX { facts.missing = frame.missing }
                try append(kind, facts, at: time.date, body: body)
                if let stamp = click?.stamp ?? signal?.stamp { settled(stamp) }
            }
            if let route, route === handoff, route.awaitingRelease, route.window == window,
               route.number == number, route.recipient.app == app,
               (click != nil && (directed || input.focused != nil)) || (activation && route.pending == nil) {
                route.awaitingRelease = false
                releasePending(route)
            }
            outcome = .written
        } catch ReadFailure.privacy, ReadFailure.changedTitle {
            drop = .tabDropPrivacy
            outcome = .cancelled
            if click != nil { mouseRegistration.note(step) }
            if !activation, collecting { try? suppress(at: time) }
        } catch ReadFailure.denied {
            drop = .tabDropPermissions
            if collecting { degrade(.accessibilityDenied) }
        } catch {
            if drop != .tabDropWrite { drop = .tabDropRead }
            outcome = .readFailed
        }
    }

    private func finishTab(_ route: CommandHandoff, _ reason: HandoffCheck?) {
        guard route.sawTab, !route.tabFinished else { return }
        route.tabFinished = true
        mouseRegistration.recordHandoff(reason == nil ? .tabWritten : .tabDropped)
        if let reason { mouseRegistration.recordHandoff(reason) }
    }

    private func endHandoff(_ reason: HandoffCheck = .tabDropScope) {
        guard let route = handoff else { return }
        if !route.sawTab { mouseRegistration.recordHandoff(.tabRetiredUnseen) }
        finishTab(route, reason)
        handoff = nil
        route.pending = nil
        route.remove?()
        route.remove = nil
        if keyboard == nil, status.keyboard == .listening { status.keyboard = .waitingForFocus }
    }

    private func beginHandoff(_ route: CommandHandoff) {
        let recipient = route.recipient
        guard configuration.recordKeyboard, status.permissions.inputMonitoring == true, status.permissions.secureInput == false,
              status.state == .running, recipient.current, foreground == nil else { return }
        if let current = handoff, current.current, current.recipient.app == recipient.app,
           current.window == route.window, current.number == route.number {
            if current.focus == route.focus { return }
            if current.focus == nil, let focus = route.focus {
                current.focus = focus
                if !current.awaitingRelease { releasePending(current) }
                return
            }
        }
        endHandoff(.tabDropReplaced)
        if recipient.ownWindow == nil && recipient.hiddenPeer == nil {
            route.remove = PassiveTap.install(pid: recipient.app.pid, mask: 1 << CGEventType.keyDown.rawValue) {
                [weak self, weak route] type, event in
                if let route { self?.directedCommand(type, event, route) }
            }
            guard route.remove != nil else {
                mouseRegistration.recordHandoff(.tabInstallFailed)
                status.keyboard = .registrationFailed
                return
            }
        }
        handoff = route
        mouseRegistration.recordHandoff(route.awaitingRelease ? .tabArmedPress : .tabArmedActivation)
        status.keyboard = route.focus == nil ? .waitingForFocus : .listening
        if route.focus == nil {
            // A directed press may precede key-window activation. Bound
            // provisional evidence by one system click interval.
            DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval) { [weak self, weak route] in
                guard let self, let route, self.handoff === route,
                      route.focus == nil || route.awaitingRelease else { return }
                self.endHandoff(.tabDropExpired)
            }
        }
    }

    private func directedCommand(_ type: CGEventType, _ event: CGEvent, _ route: CommandHandoff) {
        guard handoff === route else { return }
        let recipient = route.recipient, pid = recipient.app.pid
        guard type == .keyDown, route.current, event.getIntegerValueField(.eventTargetUnixProcessID) == pid else {
            endHandoff()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput { status.keyboard = .registrationFailed }
            return
        }
        guard refreshPermissions() else { return }
        guard handoff === route else { return }
        let held = route.awaitingRelease || route.focus == nil
        guard let signal = KeyboardCommand(event, allowCharacterEquivalent: !held) else { return }
        let first = !route.sawTab && signal.name == "tab" && signal.modifiers.isEmpty
        if first {
            route.sawTab = true
            route.trackedTab = signal
            mouseRegistration.recordHandoff(.tabArrived)
        }
        if held {
            guard route.pending == nil else {
                if first { finishTab(route, .tabDropOccupied) }
                return
            }
            if first { mouseRegistration.recordHandoff(.tabPending) }
            route.pending = (signal, .now)
            releasePending(route)
            return
        }
        // No ordinary-key activity, value notifications or editor tracking.
        if first { mouseRegistration.recordHandoff(.tabDirect) }
        dispatchCommand(signal, at: .now, in: route)
    }

    private func releasePending(_ route: CommandHandoff) {
        guard handoff === route, !route.awaitingRelease, route.current else { return }
        if route.focus != nil { status.keyboard = .listening }
        guard let (signal, at) = route.pending else { return }
        if signal === route.trackedTab, !route.tabReleased {
            route.tabReleased = true
            mouseRegistration.recordHandoff(.tabReleased)
        }
        dispatchCommand(signal, at: at, in: route, held: true)
    }

    private func dispatchCommand(_ signal: KeyboardCommand, at: Moment, in route: CommandHandoff, held: Bool = false) {
        let recipient = route.recipient
        Self.afterCommand { [weak self, weak route] in
            guard let self, let route, self.handoff === route else { return }
            guard route.current else {
                self.endHandoff(.tabDropExpired)
                return
            }
            if held {
                // Release and activation can both wake the same pending
                // command. Only the first successful review can consume it.
                guard route.pending?.0 === signal else { return }
                if route.focus == nil {
                    do {
                        guard let focus = try SystemNode.recipientFocus(allowed: self.readAllowed, recipient, window: route.window,
                                                                       pointer: route.verifiedPointer) else {
                            if route.trackedTab === signal { self.mouseRegistration.recordHandoff(.tabWaitFocus) }
                            return
                        }
                        route.focus = focus
                    } catch { self.endHandoff(.tabDropFocus); return }
                }
                route.pending = nil
                self.status.keyboard = .listening
            } else if route.focus == nil { return }
            self.recipientAction(recipient, observer: nil, window: route.window, pointer: route.number,
                                 click: nil, signal: signal, at: at)
        }
    }

    // The AX server can replace a label in place without posting any
    // notification. Only review the selection that was actually published.
    private func followList(app: AppInfo, window: WindowKey, number: Int64, hint: SelectionHint,
                            document: Snapshot.Document, ownWindow: NSWindow?) {
        let revision = notifications.focusRevision
        notifications.checkSelectedList { [weak self] timer in
            guard let self, self.collecting, !self.observing, self.foreground == app,
                  self.windowKey == window, self.windowID == number, self.selectionHint == hint,
                  self.selection?.list == true, self.notifications.focusRevision == revision,
                  app.isCurrent(ownWindow: ownWindow) else { return false }
            self.observing = true
            defer { self.observing = false }
            guard self.refreshPermissions() else { return false }
            guard self.status.state == .running else { return false }
            do {
                let input = try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: app, mouse: nil, ownWindow: ownWindow,
                                                      notifications: self.notifications, ownBatch: self.ownAXBatch,
                                                      ownRenderer: self.ownRenderer)
                guard input.key == window, input.focused.map({ AnyHashable($0.key) }) == hint.target,
                      !self.isPrivate(input.title, app: app), try input.selectionHint() == hint else { return false }
                try input.preflight?()
                let sample = try input.snapshot(labelsPasswordFields: configuration.labelsPasswordFields, untitledPages: configuration.privateTitlesInBrowsersOnly,
                                           content: true, scope: .selection, sameDocument: { $0 == document },
                                                websites: self.configuration.websites(for: app.bundle),
                                                privateTitle: { self.isPrivate($0, app: app) })
                guard sample.selectedState == hint, sample.target?["role"] == kAXListRole,
                      try input.stillCurrent(), self.notifications.selectedList === timer else { return false }
                if sample.selection != self.selection?.state {
                    try self.publish(sample, app: app, number: number, action: nil, hint: hint,
                                     sameTarget: true, at: .now) {
                        try input.selectionHint() == hint && input.stillCurrent() && self.notifications.selectedList === timer
                    }
                }
                return true
            } catch ReadFailure.denied {
                if self.collecting { self.degrade(.accessibilityDenied) }
            } catch {
                // A stale optional sample cannot replace the verified list.
            }
            return false
        }
    }

    private func waits(for window: AXUIElement) -> Bool {
        slow.contains(window) && slow.reading(of: window) == nil
    }

    /// Read a slow window away from the main thread, then observe it from
    /// the collected answers.
    private func collect(_ window: AXUIElement, app: AppInfo) {
        let started = revision, generation = passiveRevision
        // AX and either follow-up observation may run nested callbacks. A
        // replacement window (even the same handle) owns its own schedule.
        func current(_ session: CaptureSession, delivering reading: WindowReading? = nil) -> Bool {
            guard session.revision == started, session.passiveRevision == generation, session.collecting,
                  session.foreground == app, session.windowKey == .system(window) else { return false }
            guard let reading else { return true }
            return session.slow.current?.reading === reading && !session.slow.isCollecting(window)
        }
        guard current(self) else { return }
        // Its title may have changed since the window was found to be slow.
        var raw: CFTypeRef?
        AXUIElementSetMessagingTimeout(window, 0.25)
        let status = AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &raw)
        guard current(self) else { return }
        guard [.success, .noValue, .attributeUnsupported].contains(status) else { missed(.failing); return }
        guard !isPrivate(raw as? String, app: app) else { return }
        var name: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXIdentifierAttribute as CFString, &name)
        guard current(self), !TitlePolicy.isPrivate(identifier: name as? String, app: app) else { return }
        slow.collect(window, app: app, gently: light) { [weak self] reading in
            guard let self, current(self) else { return }
            guard !self.observing else {
                if self.light { self.nextPassive = .now + .seconds(1) }
                return
            }
            if self.light {
                if reading.work > .milliseconds(60) { self.slow.mark(window); self.heavy.insert(app.pid) }
                else if reading.complete, reading.work < .milliseconds(40) { self.heavy.remove(app.pid) }
            }
            try? self.observeSystem(at: .now)
            guard current(self, delivering: reading), self.windowID != nil else { return }
            self.nextPassive = nil
            self.rest = nil
            try? self.pollContent(ownWindow: nil, at: .now)
            guard current(self, delivering: reading) else { return }
            if self.light {
                // At most about a twentieth of its time.
                let pause = ContinuousClock.now + max(.seconds(3), reading.work * 20)
                self.nextPassive = max(self.nextPassive ?? pause, pause)
            } else { self.nextPassive = ContinuousClock.now + max(.seconds(5), reading.duration * 9) }
        }
    }

    private func acted() {
        repeats.acted()
        rest = nil
    }

    private func resetPassive() {
        nextPassive = nil
        rest = nil
        passiveRevision &+= 1
    }

    // Rewalk ownership and security after reading content. Do not reuse
    // values, page addresses or remote attachments from the previous read.
    private func confirmSupplement(_ input: Observation<SystemNode>, frame: Snapshot,
                                   app: AppInfo, ownWindow: NSWindow?) throws -> Bool {
        let review = try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: app, mouse: nil, ownWindow: ownWindow,
                                               notifications: notifications, ownBatch: ownAXBatch,
                                               ownRenderer: ownRenderer, collected: slow.reading)
        guard review.key == input.key, review.focused?.key == input.focused?.key,
              sameText(review.title, input.title), !isPrivate(review.title, app: app) else { return false }
        try review.preflight?()
        _ = try review.snapshot(labelsPasswordFields: configuration.labelsPasswordFields, untitledPages: configuration.privateTitlesInBrowsersOnly,
                                           content: false, scope: .selection,
                                sameDocument: { $0 == frame.document },
                                websites: configuration.websites(for: app.bundle),
                                privateTitle: { self.isPrivate($0, app: app) }, layout: configuration.readsLightly ? frame.layout : nil)
        return try review.stillCurrent()
    }

    // A static label or an entire page can change without a selection,
    // editor notification or action. Only an actual poll can initiate this
    // review. Modal loops, notification bursts and repeated poll() calls
    // cannot create a second concurrent scan.
    private func pollContent(ownWindow: NSWindow?, at time: Moment) throws {
        let start = ContinuousClock.now
        if case .system = source {
            let now = ProcessInfo.processInfo.systemUptime
            if Repeats.sinceInput() <= now - looked { acted() }
            looked = now
        }
        guard configuration.recordContent, collecting, !observing, status.state == .running,
              !blocked, retry == nil, editor.pending == nil,
              let app = foreground, selected(app.bundle), let window = windowKey, let number = windowID,
              [nextPassive, rest].allSatisfy({ $0.map { start >= $0 } ?? true }), app.isCurrent(ownWindow: ownWindow) else { return }
        if light, case let .system(element) = window, slow.reading(of: element) == nil {
            // Whoever types or scrolls comes first, though not for ever.
            if Repeats.sinceInput() < 0.6 {
                let since = yielding ?? start
                yielding = since
                if start < since + .seconds(6) { return }
            }
            yielding = nil
            nextPassive = start + .seconds(60)
            collect(element, app: app)
            return
        }
        if case let .system(element) = window, waits(for: element) {
            nextPassive = start + .seconds(60)
            collect(element, app: app)
            return
        }
        let generation = passiveRevision, focus = notifications.focusRevision
        func current() -> Bool {
            collecting && status.state == .running && generation == passiveRevision &&
            focus == notifications.focusRevision && foreground == app && windowKey == window &&
            windowID == number && editor.pending == nil && app.isCurrent(ownWindow: ownWindow)
        }
        observing = true
        var wrote = false
        defer {
            observing = false
            // At most one start per 750 ms. Leave at least nine times
            // the measured scan/write duration idle on expensive pages.
            // A reply that streams in is kept every few seconds and once
            // it stops, not at every word.
            let end = ContinuousClock.now
            if generation == passiveRevision {
                nextPassive = max(start + (wrote && configuration.settlesBursts ? Self.streamPause : .milliseconds(750)), end + (end - start) * 9)
                if configuration.settlesBursts { rest = start + repeats.rest(changed: wrote) }
            }
        }
        let frame: Snapshot
        let screen: SHA256.Digest
        let refusals = Refusals.count, places = Refusals.places
        do {
            guard refreshPermissions() else { return }
            guard current() else { return }
            let input = try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: app, mouse: nil, ownWindow: ownWindow,
                                                  notifications: notifications, ownBatch: ownAXBatch,
                                                  ownRenderer: ownRenderer, collected: slow.reading)
            guard current(), input.key == window, !isPrivate(input.title, app: app) else { return }
            try input.preflight?()
            // This is an independent observation of the currently selected
            // document. Never attribute a new page to an earlier action.
            frame = try input.snapshot(labelsPasswordFields: configuration.labelsPasswordFields, untitledPages: configuration.privateTitlesInBrowsersOnly,
                                           content: true, scope: .tree, applicationName: app.name,
                                       rejected: rejectedValue,
                                       websites: configuration.websites(for: app.bundle),
                                       privateTitle: { self.isPrivate($0, app: app) }, displays: displays(of: input.key))
            reviewed(input.key, title: input.title)
            learn(input.key, frame.pages)
            learn(frame, of: input, app: app)
            guard !frame.rows.isEmpty, current() else { return }
            screen = frame.screenDigest
            let returning = frame.focusedEditor.map { interruptedEditors[$0] != nil && frame.renderedEditors.contains($0) } == true
            guard screen != lastScreen || returning else {
                unreadSince = nil
                if repeats.isStill() { try endRepeats() }
                return
            }
            if configuration.settlesBursts, !returning, repeats.isBack(at: screen, app: app, window: number, seen: frame.read?.lowerBound ?? time) {
                lastScreen = screen
                unreadSince = nil
                return
            }
            if let withholdingValue, frame.withheldSlot == withholdingValue.slot,
               screen == withholdingValue.digest { return }
            guard try input.stillCurrent(), current(),
                  try confirmSupplement(input, frame: frame, app: app, ownWindow: ownWindow) else { return }
            unreadSince = nil
            guard refreshPermissions() else { return }
            guard current() else { return }
            // Kept to be written later, so not before all of the above.
            if configuration.settlesBursts, !returning, screen != lastScreen,
               repeats.ticks(frame, look: Look(frame, screen: screen), app: app, window: number, seen: frame.read?.lowerBound ?? time) {
                lastScreen = screen
                return
            }
        } catch ReadFailure.denied {
            if collecting { degrade(.accessibilityDenied) }
            return
        } catch let failure as ReadFailure {
            switch failure {
            case .privacy, .changedTitle, .denied: unreadSince = nil
            case .noWindow: missed(.noWindow)
            case .unavailable, .unstable, .beyond: missed(.failing)
            }
            // The page can have changed to one that is left out.
            if refusals != Refusals.count { reviewed(window, refused: true) }
            if places != Refusals.places {
                if front != nil, left == nil { left = time }
                try endFront()
            }
            return
        }
        if screen == lastScreen {
            // Focus can return on an otherwise unchanged published draft.
            // Complete the full review above, without writing a duplicate.
            if let key = frame.focusedEditor, frame.renderedEditors.contains(key) {
                interruptedEditors.removeValue(forKey: key)
            }
            return
        }
        // This is evidence only of what is visible now. Never populate
        // an editor change, replay base or earlier timestamp from the gap.
        try appendSnapshot(frame, app: app, number: number, at: time, passive: true)
        wrote = true
        guard current() else { return }
        rememberScreen(frame, digest: screen)
    }

    /// Store only what differs from the last written tree of this window.
    /// The first frame of a segment, window or resumed session stays whole.
    private func appendSnapshot(_ frame: Snapshot, app: AppInfo, number: Int64, at time: Moment,
                                passive: Bool = false, passed: Int? = nil) throws {
        // Written first, as this one is compared with what is on record.
        try endRepeats()
        guard collecting else { return }
        let segment = try SegmentStore.segmentTime(for: time.date).start
        let prior = shown.flatMap { $0.segment == segment && $0.pid == app.pid && $0.window == number ? $0 : nil }
        var (kind, body) = frame.event(.interfaceSnapshot, app: app, windowID: number,
                                       previousRows: prior?.rows, previousNodes: prior?.nodeIDs,
                                       compact: compact(app, number, segment))
        if let passed { body["returned"] = .object(["count": .int(Int64(passed))]) }
        shown = nil
        var facts = RecordFacts(.accessibility, frame.read?.lowerBound ?? time)
        facts.screen = frame.read
        facts.missing = frame.missing
        try appendTree(kind, facts, at: time.date, body: body, app: app, window: number)
        guard collecting else { return }
        shown = frame.rows.isEmpty ? nil : (segment, app.pid, number, frame.rows, frame.nodeIDs)
        // The next action must replay both for readers that include local
        // frames and for those that skip them. Re-send the slots where the
        // two disagree, even if the value reverts.
        if var common = baseline, common.segment == segment, common.pid == app.pid, common.window == number,
           common.rows.count == frame.rows.count {
            for i in common.rows.indices where !sameText(common.rows[i], frame.rows[i]) { common.rows[i] = "" }
            // A passive reading is no longer the result of the last action.
            if passive { common.source = .window }
            baseline = common
        } else {
            baseline = nil
        }
    }

    /// The observed frame and the base shared by both kinds of replay
    /// diverge after a local update. Compare against the actual frame.
    private func followAction(app: AppInfo, window: WindowKey, focus: AXUIElement?,
                             title: String?, document: Snapshot.Document, ownWindow: NSWindow?,
                             command: KeyboardScope? = nil,
                             secondReview: Bool = false) {
        if light {
            hasten()
            let revision = notifications.focusRevision
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
                guard let self, self.windowKey == window, self.notifications.focusRevision == revision else { return }
                self.hasten()
            }
            return
        }
        guard let number = windowID, lastScreen != nil else { return }
        if !secondReview {
            guard let baseline, baseline.source == .action, baseline.pid == app.pid, baseline.window == number else { return }
        }
        let revision = notifications.focusRevision
        let isCommand = command != nil
        var publishedEarly = false
        notifications.checkAfterAction(command: isCommand, secondReview: secondReview) { [weak self, weak command] fired, early in
            guard let self, !self.observing, self.collecting,
                  self.foreground == app, self.windowKey == window, self.notifications.focusRevision == revision,
                  self.windowID == number,
                  app.isCurrent(ownWindow: ownWindow), self.editor.pending == nil else { return }
            if case let .system(element) = window, self.waits(for: element) { self.collect(element, app: app); return }
            self.observing = true
            defer { self.observing = false }
            guard self.refreshPermissions() else { return }
            guard self.status.state == .running else { return }
            if isCommand {
                guard let command, command === self.keyboard, self.permits(command) else { return }
            }
            do {
                let input = try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: app, mouse: nil, ownWindow: ownWindow,
                                                      notifications: self.notifications, ownBatch: self.ownAXBatch,
                                                      ownRenderer: self.ownRenderer)
                guard input.key == window, input.focused?.key == focus,
                      !self.isPrivate(input.title, app: app) else { return }
                // Some hosts mirror the page heading in their window.
                // Require evidence on both sides of a rename, before any
                // body is read. An unrelated window rename still cancels.
                let renamed = !sameText(nonemptyTitle(input.title), title)
                if renamed && (isCommand || !document.mirrors(title)) { return }
                try input.preflight?()
                let frame = try input.snapshot(labelsPasswordFields: configuration.labelsPasswordFields, untitledPages: configuration.privateTitlesInBrowsersOnly,
                                           content: true, scope: .tree, applicationName: app.name,
                                               rejected: self.rejectedValue,
                                               sameDocument: { isCommand ? $0 == document :
                                                   $0.follows(document) && (!renamed || $0.mirrors(input.title)) },
                                               websites: self.configuration.websites(for: app.bundle),
                                               privateTitle: { self.isPrivate($0, app: app) }, displays: self.displays(of: input.key))
                // A poll can observe the change before this timer fires.
                // Compare with the latest published version, not just the action.
                guard !frame.rows.isEmpty else { return }
                let screen = frame.screenDigest
                let changed = screen != self.lastScreen
                // An early result may still be a placeholder at two seconds.
                // Preserve the final review even when this read is identical.
                guard changed || publishedEarly,
                      try input.stillCurrent(), self.notifications.afterClick === fired,
                      self.collecting, self.editor.pending == nil else { return }
                guard try self.confirmSupplement(input, frame: frame, app: app, ownWindow: ownWindow) else { return }
                guard self.refreshPermissions() else { return }
                if isCommand {
                    guard let command, command === self.keyboard, self.permits(command) else { return }
                }
                guard self.status.state == .running, self.notifications.afterClick === fired,
                      self.foreground == app, app.isCurrent(ownWindow: ownWindow),
                      self.windowKey == window, self.windowID == number,
                      self.notifications.focusRevision == revision, self.editor.pending == nil else { return }
                if changed {
                    try self.appendSnapshot(frame, app: app, number: number, at: Moment(self.clock()))
                    guard self.collecting, self.notifications.afterClick === fired else { return }
                    self.rememberScreen(frame, digest: screen)
                    if early { publishedEarly = true }
                }
                if !early && !isCommand && !secondReview {
                    self.followAction(app: app, window: window, focus: focus, title: frame.title,
                                     document: frame.document, ownWindow: ownWindow,
                                     secondReview: true)
                }
            } catch ReadFailure.denied {
                if self.collecting { self.degrade(.accessibilityDenied) }
            } catch {
                // Optional read failed or became stale. append() already
                // propagates a store failure to status.
            }
        }
    }

    private var canCompareInput: Bool {
        configuration.observesKeys && configuration.recordContent && status.state == .running &&
            status.permissions.accessibilityTrusted && status.permissions.inputMonitoring == true && status.permissions.secureInput == false
    }

    private func endKeyboard(leavingApp: Bool = false) {
        // At a verified foreground edge, retire the port immediately but
        // allow finishEditor to review the already captured evidence.
        if !leavingApp, let keyboard, keyboard.focus == editor.focus { editor.forgetInput() }
        // The first selection on a new focus can be published just
        // before watchKeyboard retires the previous control's port.
        if !canCompareInput || selectionHint?.target == keyboard.map({ AnyHashable($0.focus) }) {
            selection?.value = nil
        }
        if selectionContext?.name == "keyboardNavigation" { selectionContext = nil }
        keyboard?.pending.removeAll()
        keyboard?.remove?()
        keyboard?.remove = nil
        keyboard = nil
        if configuration.observesKeys, status.state == .running {
            status.keyboard = status.permissions.inputMonitoring != true ? .inputMonitoringDenied
                : status.permissions.secureInput != false ? .suspended : .waitingForFocus
        }
    }

    private func watchKeyboard(app: AppInfo, focus: AXUIElement?, ownWindow: NSWindow?) {
        guard let focus, selected(app.bundle), app.pid > 0, foreground == app,
              app.isCurrent(ownWindow: ownWindow), status.state == .running,
              status.permissions.accessibilityTrusted, status.permissions.inputMonitoring == true,
              status.permissions.secureInput == false else { endKeyboard(); return }
        if keyboard?.focus == focus, keyboard?.revision == notifications.focusRevision { return }
        endKeyboard()
        let scope = KeyboardScope(app, focus: focus, revision: notifications.focusRevision, ownWindow: ownWindow)
        if ownWindow == nil {
            scope.remove = PassiveTap.install(pid: app.pid, mask: 1 << CGEventType.keyDown.rawValue) {
                [weak self, weak scope] type, event in
                if let scope { self?.command(type, event, in: scope) }
            }
            guard scope.remove != nil else {
                editor.forgetInput()
                status.keyboard = .registrationFailed
                return
            }
        }
        keyboard = scope
        status.keyboard = .listening
    }

    private func sameKeyboardFocus(_ element: AXUIElement) -> Bool {
        // AppKit can send AXFocusedUIElementChanged on the owning window
        // during endEditing, then on the field. A window sender is never
        // the command target. Require the original field to be focused now.
        guard !observing, let scope = keyboard else { return false }
        // A window-level Escape can dismiss its visible popup. Admit only
        // an exact menu or item from the verified context action. The
        // focused window itself must still be the command target below.
        let popup = scope.dismissing != nil && windowKey == .system(scope.focus) &&
            scope.popup.contains(AnyHashable(element))
        guard scope.focus == element || windowKey == .system(element) || popup,
              permits(scope) else { return false }
        // No values here. The command will still need its own current
        // window, focused control, full privacy scan and final review.
        do {
            let input = try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: scope.app, mouse: nil, ownWindow: scope.ownWindow,
                                                   notifications: notifications, ownBatch: ownAXBatch)
            guard input.key == windowKey, input.focused?.key == scope.focus,
                  !isPrivate(input.title, app: scope.app) else { return false }
            try input.preflight?()
            return try input.stillCurrent() && permits(scope)
        } catch { return false }
    }

    private func permits(_ scope: KeyboardScope) -> Bool {
        guard scope === keyboard, collecting else { return false }
        guard scope.app == foreground, scope.revision == notifications.focusRevision,
              scope.app.isCurrent(ownWindow: scope.ownWindow) else { endKeyboard(); return false }
        guard refreshPermissions() else { return false }
        return scope === keyboard && status.state == .running && status.permissions.accessibilityTrusted
    }

    private func command(_ type: CGEventType, _ event: CGEvent, in scope: KeyboardScope) {
        guard scope === keyboard else { return }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            endKeyboard()
            status.keyboard = .registrationFailed
            return
        }
        guard type == .keyDown, event.getIntegerValueField(.eventTargetUnixProcessID) == scope.app.pid,
              permits(scope) else { return }
        guard let signal = KeyboardCommand(event) else {
            if configuration.recordContent, editor.tracks(scope.focus),
               event.flags.intersection([.maskCommand, .maskControl]).isEmpty {
                scope.noteActivity()
            }
            return
        }
        if !observing && !writing { settleTyped() }
        guard configuration.recordKeyboard, scope === keyboard, collecting else { return }
        let time = signal.facts.seen
        if signal.name == "escape", signal.modifiers.isEmpty, windowKey == .system(scope.focus), !scope.popup.isEmpty {
            scope.dismissing = signal
        } else {
            scope.popup.removeAll()
        }
        schedule(signal, in: scope, at: time)
    }

    private func schedule(_ signal: KeyboardCommand, in scope: KeyboardScope, at time: Moment) {
        let attempt = signal.popupRetries
        let sample: @MainActor @Sendable () -> Void = { [weak self, weak scope] in
            guard let self, let scope else { return }
            defer {
                if scope.dismissing === signal && signal.popupRetries == attempt {
                    scope.dismissing = nil
                    scope.popup.removeAll()
                }
            }
            guard !self.observing, self.permits(scope) else { return }
            try? self.observe(app: scope.app, action: nil, localWindow: scope.ownWindow, signal: signal, at: time) {
                try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: scope.app, mouse: nil, ownWindow: scope.ownWindow,
                                           notifications: self.notifications, ownBatch: self.ownAXBatch)
            }
        }
        if attempt == 0 && scope.dismissing !== signal {
            Self.afterCommand(sample)
        } else {
            // A verified popup can take a turn to close. Its existing
            // bounded retries also keep the popup focus witness alive.
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20 << attempt)) { sample() }
        }
    }

    /// Leave the passive callback. Run after the current dispatch batch
    /// but before the run loop returns to its caller. A deadline or a
    /// second dispatch can let a later action overtake the AX observation.
    /// This does not synchronize a different process with the recorder.
    private static func afterCommand(_ sample: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async {
            RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { sample() } }
        }
    }

    /// AX focus notifications can arrive after the first successful read.
    /// Keep the previous notification grace period for release only. A
    /// transient excursion invalidates the scope even if focus is back.
    private func confirm(_ signal: KeyboardCommand, frame: Snapshot, action: Activity,
                         in scope: KeyboardScope, at time: Moment) {
        let key = ObjectIdentifier(signal)
        scope.pending[key] = (frame, action)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(20)) { [weak self, weak scope] in
            guard let self, let scope, let captured = scope.pending.removeValue(forKey: key),
                  !self.observing, self.permits(scope) else { return }
            try? self.observe(app: scope.app, action: nil, localWindow: scope.ownWindow,
                              signal: signal, captured: captured, at: time) {
                try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: scope.app, mouse: nil, ownWindow: scope.ownWindow,
                                           notifications: self.notifications, ownBatch: self.ownAXBatch)
            }
        }
    }

    /// No native port is installed for the hidden source. Retain its
    /// original scope so a stale test callback cannot bind to a new focus.
    package func ownKeyboard() throws -> @MainActor (CGEventType, CGEvent) -> Void {
        if case .inProcess = source, let route = handoff,
           route.recipient.ownWindow != nil || route.recipient.hiddenPeer != nil {
            return { [weak self, weak route] type, event in
                if let route { self?.directedCommand(type, event, route) }
            }
        }
        guard case .inProcess = source, let scope = keyboard, scope.ownWindow != nil else {
            throw CaptureError.wrongSource
        }
        return { [weak self, weak scope] type, event in
            if let scope { self?.command(type, event, in: scope) }
        }
    }

    private var markingHandler: ((AXUIElement) -> Void)? {
        guard configuration.recordContent && configuration.observesKeys else { return nil }
        return { [weak self] element in
            guard let self, !self.observing, let scope = self.keyboard, scope.focus == element,
                  self.permits(scope) else { return }
            self.editor.markingBegan(element)
        }
    }

    private func contentHandler(app: AppInfo, window: NSWindow? = nil, noticed: (() -> Void)? = nil,
                                measured: ((Double) -> Void)? = nil,
                                prepared: ((Double) -> Void)? = nil) -> ((AXUIElement?, String) -> Void)? {
        guard configuration.recordContent else { return nil }
        return { [weak self] element, name in
            guard let self, self.collecting, self.foreground == app else { return }
            let listChange = element.map { item in
                self.selection?.list == true && (self.selectionHint?.target == AnyHashable(item) ||
                    self.selectionHint?.items.contains(AnyHashable(item)) == true)
            } == true
            // A title notice may refresh only the focused list or one of
            // its selected items. Never route it into editor evidence.
            if name == kAXTitleChangedNotification && !listChange { return }
            if name == kAXValueChangedNotification { noticed?() }
            guard app.isCurrent(ownWindow: window) else {
                self.endObservedEdit(leavingApp: true)
                return
            }
            guard self.refreshPermissions() else { return }
            guard self.status.state == .running, case let .system(current)? = self.windowKey else { return }
            if listChange {
                try? self.observeSystem(at: .now, selectionNotice: true, ownWindow: window)
                return
            }
            // An inactive value notification can be the first evidence of
            // focus loss. End the old burst even if the focus poll is late.
            if element == nil || element == self.editor.focus {
                guard let old = self.editor.focus, element != nil || self.editor.pending != nil else { return }
                guard let matches = try? SystemNode.hasFocus(allowed: self.readAllowed, app: app, window: current, element: old, ownWindow: window) else {
                    self.editor.reset(interrupted: true)
                    return
                }
                guard matches else {
                    self.endObservedEdit()
                    return
                }
            } else if let element {
                guard !self.observing else { return }
                try? self.observe(app: app, action: nil, localWindow: window, firstValueNotice: element, at: .now) {
                    try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: app, mouse: nil, ownWindow: window,
                                               notifications: self.notifications, ownBatch: self.ownAXBatch, ownRenderer: self.ownRenderer)
                }
            }
            guard let element, self.status.state == .running, self.editor.tracks(element) else { return }
            // A non-focused loading/status label can also post AXValueChanged.
            // Only a confirmed notice for the current editor retires the read.
            self.notifications.afterClick = nil
            // Bind activity to the actual value notice. A later command
            // during the coalescing interval cannot explain an earlier edit.
            let activity = self.keyboard.flatMap {
                $0.focus == element && $0.revision == self.notifications.focusRevision && $0.recentActivity ? $0 : nil
            }
            self.editor.notice(element, ownWindow: window, active: activity != nil) { [weak self, weak activity] timer, phase in
                guard let self, self.collecting, !self.observing, self.foreground == app else { return }
                guard app.isCurrent(ownWindow: window) else {
                    self.endObservedEdit(leavingApp: true)
                    return
                }
                let start = ProcessInfo.processInfo.systemUptime
                // The editor is already being sampled after its notification
                // burst. Leave one normal review interval before polling
                // the window again. Do not delay an action-triggered check.
                if phase == .settled {
                    let idle = ContinuousClock.now + .milliseconds(750)
                    self.nextPassive = max(self.nextPassive ?? idle, idle)
                }
                try? self.observe(app: app, action: nil, localWindow: window,
                                  edit: (timer, phase, activity), at: .now) {
                    try SystemNode.observation(allowed: self.readAllowed, secure: self.secured, app: app, mouse: nil, ownWindow: window,
                                               notifications: self.notifications, ownBatch: self.ownAXBatch, ownRenderer: self.ownRenderer)
                }
                let report = phase == .settled ? measured : prepared
                report?((ProcessInfo.processInfo.systemUptime - start) * 1000)
            }
        }
    }

    private func endObservedEdit(leavingApp: Bool = false) {
        guard editor.pending != nil else { return }
        if observing {
            editor.reset(interrupted: true)
        } else {
            try? finishEditor(at: .now, leavingApp: leavingApp)
        }
    }

    private func isPrivate(_ value: String?, app: AppInfo) -> Bool {
        TitlePolicy(exclusions: exclusions, browsersOnly: configuration.privateTitlesInBrowsersOnly).isPrivate(value, app: app)
    }

    // Request a standalone tree without changing the command descriptor
    // (in particular the editor title on a normally tree-free Return).
    private func needsFirstCommandTree(_ action: Activity?) -> Bool {
        guard startup != .complete, case .shortcut(_, _, false) = action else { return false }
        return true
    }

    private func replayBase(_ app: AppInfo, _ number: Int64?, _ segment: Int64) -> [String]? {
        guard let baseline, baseline.segment == segment,
              baseline.pid == app.pid, baseline.window == number else { return nil }
        return baseline.rows
    }

    private func publish(_ frame: Snapshot, app: AppInfo, number: Int64, action: Activity?,
                         hint: SelectionHint?, sameTarget: Bool, at time: Moment, events: [EventFacts] = [],
                         commandScope: KeyboardScope? = nil,
                         written: () -> Void = {},
                         mouseResult: ((MouseCount) -> Void)? = nil,
                         ownWindow: NSWindow? = nil,
                         stillCurrent: () throws -> Bool) throws {
        // Converting Date to epoch seconds as a Double can round nextDown
        // into the next bucket. Use exactly the store's integer boundary.
        let segment = try SegmentStore.segmentTime(for: time.date).start
        func facts(for activity: Activity) -> RecordFacts {
            var result: RecordFacts
            switch activity {
            case .window, .interfaceSnapshot, .selection, .observedSelection: result = RecordFacts(.accessibility, time)
            // Written once it settles, observed when it was read.
            case .editorSnapshot, .editorValue: return RecordFacts(.accessibility, frame.read?.upperBound ?? time)
            case .shortcut, .submit, .textInput: result = events.isEmpty ? RecordFacts(.host, time) : RecordFacts(.keyboard, events)
            case .click, .contextMenu, .drag: result = events.isEmpty ? RecordFacts(.host, time) : RecordFacts(.mouse, events)
            }
            result.screen = frame.read
            if activity.requestsAX || needsFirstCommandTree(activity) {
                result.missing = frame.missing
            }
            if result.events.isEmpty, result.route == .host { result.missing.append(MissingPart("input", .unknown)) }
            return result
        }
        func write(_ activity: Activity) throws {
            // Focus, title and permissions can change during AX calls or
            // while the sink persists a preceding event from this sample.
            guard collecting, try stillCurrent(), collecting else { throw ReadFailure.privacy }
            guard refreshPermissions() else { return }
            if action?.isInput == true { acted() }
            guard status.state == .running else { throw ReadFailure.privacy }
            if let commandScope, commandScope !== keyboard { return }
            if activity.requestsAX || needsFirstCommandTree(activity) {
                try endRepeats()
                guard collecting else { return }
            }
            var prior = replayBase(app, number, segment)
            if commandScope != nil, case .shortcut("tab", let flags, true) = activity,
               flags.isEmpty, baseline?.source == .window { prior = nil }
            var output = frame
            if !canCompareInput { output.edit = nil }
            let startTree = needsFirstCommandTree(activity)
            let (kind, body) = output.event(activity, app: app, windowID: number, previousRows: prior,
                                            firstCommandTree: startTree, compact: compact(app, number, segment))
            let tree = activity.requestsAX || startTree
            if tree { shown = nil }
            let facts = facts(for: activity)
            if tree { try appendTree(kind, facts, at: time.date, body: body, app: app, window: number) }
            else { try append(kind, facts, at: time.date, body: body) }
            guard collecting else { return }
            if tree {
                shown = frame.rows.isEmpty ? nil : (segment, app.pid, number, frame.rows, frame.nodeIDs)
                if configuration.recordContent && !frame.rows.isEmpty {
                    rememberScreen(frame, digest: frame.screenDigest)
                    if nextPassive == nil { nextPassive = ContinuousClock.now + .milliseconds(750) }
                }
                if case .interfaceSnapshot = activity {
                    // Keep the original visible state, including typed AX
                    // slots. Readers that skip local rows still need an
                    // independent full tree on the first action.
                    startup = .observed
                    baseline = nil
                } else {
                    startup = .complete
                    let source: TreeSource
                    if case .window = activity { source = .window } else { source = .action }
                    baseline = frame.rows.isEmpty ? nil : (source, segment, app.pid, number, frame.rows, frame.nodeIDs)
                }
                if windowID == nil && frame.rows.isEmpty { return }
                if !frame.rows.isEmpty, configuration.recordContent, windowID == nil || coveredEditors != nil {
                    coveredEditors = frame.renderedEditors
                }
            } else if frame.focusedValue != nil, let focus = editor.focus, editor.tracks(focus) {
                coveredEditors?.insert(focus)
            }
            // The editor and the AX replay tree have independent baselines.
            // An action or a selection can expose the new value before
            // AXValueChanged arrives, or while its burst is still pending.
            switch activity {
            case .window, .interfaceSnapshot, .editorValue, .editorSnapshot:
                editor.remember(frame.focusedValue, keepValue: canCompareInput)
            case .selection, .observedSelection:
                if canCompareInput { editor.observeSelection(frame) }
            default: break
            }
        }
        if windowID == nil {
            // Nobody looked while it was gone for longer than a moment.
            if wasLeft(at: arrived ?? time) { try endFront(next: true) }
            arrived = nil
            guard collecting else { return }
            // A click that opened this window happened before it.
            settlePinned(before: windowKey)
            guard collecting else { return }
            // The change itself may already be on record from the moment it
            // happened. Its tree then follows as an observed state.
            let known = writtenWindows.contains { $0.pinned && $0.window == windowKey && $0.time > Date().addingTimeInterval(-15) }
            try write(startup == .awaitingWindow || known ? .interfaceSnapshot : .window)
            guard collecting else { return }
            if let windowKey { wrote(window: windowKey, pinned: false) }
            if case let .system(element)? = windowKey, let id = CGWindowID(exactly: number) {
                identities.bind(id, to: element)
            }
            windowID = number
            front = (app, number)
            left = nil
            guard collecting else { return }
        }
        // An unchanged ordered set of AX elements can expose a different
        // selectedItems payload. An action may already have read it. Keep
        // that version without claiming the user made a new selection.
        if let action {
            let before = status.eventCount
            try write(action)
            if status.eventCount != before {
                written()
                mouseResult?(.written)
            }
        }
        if selection?.list == true, let prior = selectionHint, !prior.items.isEmpty,
           (frame.selectedState ?? hint) == prior, frame.target?["role"] == kAXListRole,
           let observed = frame.selection, observed != selection?.state {
            try write(.observedSelection("itemContent"))
            selection?.state = observed
            selectionContext = nil
            return
        }
        if action != nil { return }
        // Some AX servers remove the selection attribute when a list is
        // cleared. A different, unselectable control is not a clear event.
        let clearing = sameTarget && selection?.state.nonempty == true
        // The value notification can settle before or after the selection.
        // Compare the actual AX values on its two sides, independently of
        // the timer or a command. Retain no additional control text.
        let compare = canCompareInput && (clearing || frame.selection?.nonempty == true)
        let value = compare ? frame.focusedValue.map { SHA256.hash(data: Data($0.utf8)) } : nil
        let context = selectionContext.flatMap {
            $0.state == frame.selectedState && $0.revision == notifications.focusRevision ? $0 : nil
        }
        selectionContext = nil
        let caret = hint?.range?.length == 0
        if frame.target != nil, frame.selection?.nonempty == true || clearing || (caret && context != nil),
           frame.selection != selection?.state || (!caret && hint != selectionHint) {
            let sample = configuration.settlesBursts ? RecentSelections.Sample(
                pid: app.pid, tick: (frame.read?.upperBound ?? time).tick,
                control: frame.selectedState?.target ?? hint?.target,
                text: frame.selection?.text, range: frame.selection?.range) : nil
            let activity: Activity?
            if let context {
                activity = .observedSelection(context.name)
            } else if clearing, keyboard != nil, let before = selection?.value, let value, before != value {
                activity = .observedSelection("valueChange")
            } else {
                activity = selections.matches(sample) ? nil : .selection
            }
            if let activity {
                let generation = revision, before = status.eventCount
                try write(activity)
                if generation == revision, status.eventCount != before { selections.remember(sample) }
            }
        }
        guard collecting else { return }
        let changedItems = selectionHint != hint
        selectionHint = caret ? nil : hint
        selection = frame.selection.map {
            ($0, $0.nonempty ? value : nil,
             configuration.recordContent && !$0.items.isEmpty && frame.target?["role"] == kAXListRole)
        }
        if changedItems {
            notifications.selectedList = nil
            if selection?.list == true, let hint, frame.selectedState == hint,
               case let .system(window)? = windowKey {
                followList(app: app, window: .system(window), number: number, hint: hint,
                           document: frame.document, ownWindow: ownWindow)
            }
        }
    }

    /// Link only the same range or ordered AX elements already seen in
    /// the action frame. Timing alone cannot establish an association.
    private func rememberActionContext(_ action: Activity, frame: Snapshot) {
        selectionContext = nil
        keyboard?.popup.removeAll()
        if case .contextMenu = action { keyboard?.popup = frame.popup }
        guard let state = frame.selectedState else { return }
        let context: String
        switch action {
        case .shortcut(let key, _, _) where key.hasSuffix("_arrow"):
            context = "keyboardNavigation"
        case _ where action.clickCount != nil:
            context = "rowClick"
        default:
            return
        }
        selectionContext = (state, notifications.focusRevision, context)
    }

    private func compact(_ app: AppInfo, _ window: Int64, _ segment: Int64) -> ((Snapshot) -> [String: JSONValue])? {
        guard configuration.compactTrees else { return nil }
        return { self.trees.fields($0, pid: app.pid, window: window, segment: segment) }
    }

    /// A reader continues only from a stored tree.
    private func appendTree(_ kind: String, _ facts: RecordFacts, at time: Date, body: [String: JSONValue], app: AppInfo, window: Int64) throws {
        let started = revision, reader = pins
        try endRepeats()
        guard started == revision, reader === pins, collecting else { return }
        let count = status.eventCount
        defer {
            if started == revision {
                if status.eventCount != count { treeTick = facts.seen.tick }
                if status.eventCount == count || body["ax"] == nil { trees.forget(pid: app.pid, window: window) }
            }
        }
        try append(kind, facts, at: time, body: body)
    }

    /// Which state of the window on record was last there, before anything else
    /// is written about it or it is left.
    private func endRepeats() throws {
        guard collecting, let back = repeats.take() else { return }
        let date = max(back.seen.date, lastRow ?? back.seen.date)
        switch back.end {
        case .written(let tick):
            try append("local.interface_returned", RecordFacts(.accessibility, back.seen), at: date,
                       body: ["app": back.app.json, "window": .object(["windowID": .int(back.window)]),
                              "returned": .object(["tick": .int(tick), "count": .int(Int64(back.count))])])
        case .ticked(let frame):
            try appendSnapshot(frame, app: back.app, number: back.window, at: Moment(date), passive: true, passed: back.count)
        }
    }

    /// `time` places the row in its segment. The facts say when it happened.
    private func append(_ kind: String, _ facts: RecordFacts, at time: Date? = nil, body: [String: JSONValue]) throws {
        guard collecting else { return }
        let time = time ?? facts.seen.date
        try writeToSink { try sink.append(kind: kind, at: time, body: Redaction.clean(body).merging(facts.fields) { own, _ in own }) }
        lastRow = max(lastRow ?? time, time)
    }

    private func suppress(at time: Moment) throws {
        guard collecting else { return }
        try writeToSink { try sink.recordSuppressed(at: time.date); return nil }
    }

    // The sink owns a write once entered. A nested stop revokes collection
    // immediately, but the end marker must follow that write, including
    // when a forwarding sink calls stop before passing the row to storage.
    private func writeToSink(_ operation: () throws -> Int64?) throws {
        precondition(!writing)
        writing = true
        do {
            if try operation() != nil { status.eventCount += 1 }
            else { status.suppressedEventCount += 1 }
        } catch {
            writing = false
            deferredEnd = nil
            deferredStart = nil
            if active { degrade(.sinkFailure, activating: true) }
            else { status.reason = .sinkFailure }
            throw error
        }
        writing = false
        if let end = deferredEnd {
            deferredEnd = nil
            try writeToSink { try sink.append(kind: "session.ended", at: end.date, body: RecordFacts(.session, end).fields) }
        }
        if let (time, interval, paused) = deferredStart {
            deferredStart = nil
            try start(at: time, pollingInterval: interval, initiallyPaused: paused)
        }
    }
}

private extension CaptureSource {
    var requiresAccessibility: Bool {
        switch self {
        case .system: return true
        case .inProcess(_, _, let provider): return provider != nil
        }
    }
}
