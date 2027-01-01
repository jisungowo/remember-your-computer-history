import AppKit
import ApplicationServices

/// Fixed labels only. Counts span re-registration, pause and stop, until
/// the next session starts. No event data goes into the diagnostic channel.
package enum MouseCount: String, CaseIterable {
    case installed, installFailed, removed, disabled
    case down, up, moved, pidRejected, scopeRejected, queued, stale, received
    case downMiss, upMiss, differentTarget, invalid, reset
    case click, drag, menu, readFailed, cancelled, writeFailed, written
}

/// Extra counters only for a selected recipient outside Workspace focus.
/// No identifiers, positions, text or key details leave the callback.
enum RecipientCheck: String, CaseIterable {
    case downWindow, downButton, downOther, upWindow, upButton, upOther
    case upEmpty, upBusy, upLookup, upAttributes, upMembership, upTitle, upOtherWindow, upRetry
    case vetoPress, vetoTarget, vetoWindow, vetoActivation, vetoFocus, vetoFocusOwner
    case vetoTitle, vetoTree, vetoReview, vetoSecure, vetoProcess
    case bothOwnersListed, firstOwnerGone, missingKey, otherKey, noFocusElement, focusIsWindow, focusIsControl
    case pointerMatched, pointerRejected, samePhysicalWindow
    case keyListedSeparately, keyNumberUnknown, keyNumberDifferent, keyNumberSame, keyOwnerMismatch
    case focusOwnerHit, focusOwnerKey, pointerOnly
    case pointerOnHit, pointerOnKey, pointerOnNeither
    case splitHit, focusMoved, focusLost, pointOutside, geometryMissing, cachedOwnerConflict, receiverButton
}

/// Diagnostic labels only. Neither the element nor its attributes leave
/// the verification path. Each attempt has a first and optional second hit.
enum ButtonCheck: String, CaseIterable {
    case buttonFirst, buttonSecond, buttonKeptTarget, buttonNotDirected
    case buttonWindow, buttonOtherRole, buttonOtherWindow
    case buttonBoundsMissing, buttonOutside, buttonDifferentElement, buttonBoundsChanged
    case buttonEmpty, buttonBusy, buttonLookup, buttonAttributes, buttonMembership, buttonGeometry
    case buttonPrivacy, buttonSecure, buttonProcess, buttonDenied, buttonUnavailable, buttonUnstable
    case buttonRoleLost, buttonOwnerLost
    // Independent observations before the receiver-window rejection.
    case hitRoleButton, hitRoleWindow, hitRoleGroup, hitRoleToolbar, hitRoleStaticText, hitRoleOther
    case hitButton, hitNonButton
    case hitAXReceiver, hitAXPress, hitAXBoth, hitAXNeither, hitAXMissing
    case hitTabArrived, hitTabNotSeen, hitNoRoute
}

/// Lifecycle of the first unmodified Tab per directed registration.
/// These fixed counts are never part of a stored event.
enum HandoffCheck: String, CaseIterable {
    case tabArmedPress, tabArmedActivation, tabInstallFailed
    case tabArrived, tabPending, tabReleased, tabDirect, tabReview, tabWindowNavigation, tabWritten, tabDropped
    case tabDropOccupied, tabDropExpired, tabDropCancelled, tabDropReplaced
    case tabDropDeactivated, tabDropForeground, tabDropPermissions, tabDropScope
    case tabDropBusy, tabDropClick, tabDropFocus, tabDropNumber, tabDropValidation
    case tabDropPrivacy, tabDropRead, tabDropWrite, tabDropActivation
    case tabDropPause, tabDropStop, tabDropPointerOnly, tabWaitFocus, tabRetiredUnseen
}

struct MouseObservation {
    let pid: pid_t
    let window: WindowKey
    let action: Activity
    let target: AXUIElement
    let origin: AXUIElement?
    let menu: AXUIElement?
    let pressAllowed: Bool
    let pointerWindow: Int64
    // A directed pair needing a second, independent receiver check.
    // Transient: verify the point against the independently matched bounds.
    let handoffPoint: CGPoint?
    let otherHit: AXUIElement?
    // Identity of the press, shared with the press reader's evidence.
    let stamp: UInt64
    let events: [EventFacts]
    let pin: PressPin?
    // Only a completed gesture with two PID-scoped hit tests supplies this.
    let drag: (window: AXUIElement, downID: Int64, upID: Int64, landing: DragLanding?)?

    init(pid: pid_t, window: WindowKey, stroke: MouseStroke<AXUIElement>,
         result: MouseStroke<AXUIElement>.Outcome, menu: AXUIElement? = nil,
         release: (window: AXUIElement, id: Int64)? = nil, landing: DragLanding? = nil) {
        self.pid = pid
        self.window = window
        self.menu = menu
        pressAllowed = stroke.pressAllowed
        stamp = stroke.stamp
        events = stroke.events
        pin = stroke.pin
        handoffPoint = stroke.handoffPoint
        if stroke.handoffPoint != nil, let release, window != .system(release.window) {
            otherHit = release.window
        } else { otherHit = nil }
        pointerWindow = stroke.downID != 0 ? stroke.downID : (release?.id ?? 0)
        switch result {
        case let .click(element, count):
            drag = nil
            action = .click(stroke.button, count, stroke.flags)
            target = element
            origin = nil
        case let .drag(start, end):
            drag = release.map { ($0.window, stroke.downID, $0.id, landing) }
            action = .drag(stroke.button, stroke.flags, count: stroke.clickCount)
            origin = start
            target = end
        case let .contextMenu(element):
            drag = nil
            action = .contextMenu(stroke.button, stroke.flags,
                                  clickCount: menu == nil && stroke.button == .left ? stroke.clickCount : nil)
            target = element
            origin = nil
        }
    }
}

/// Right and Control-left are context gestures. An AX menu can also
/// complete a pending gesture before the app returns mouse-up.
package struct MouseStroke<Element: Equatable> {
    package enum Outcome: Equatable {
        case click(Element, Int)
        case drag(Element, Element)
        case contextMenu(Element)
    }

    let button: CaptureAction.Button
    let flags: [CaptureAction.Modifier]
    fileprivate let element: Element
    private let point: CGPoint
    private let time: TimeInterval
    fileprivate let downID: Int64
    fileprivate let number: Int64
    fileprivate let clickCount: Int
    fileprivate var handlerWindow: Int64 = 0
    fileprivate var handoffPoint: CGPoint?
    fileprivate var pressAllowed = true
    fileprivate private(set) var moved = false
    fileprivate var stamp: UInt64 { events.first?.stamp ?? 0 }
    // The press, then the release once it has arrived.
    fileprivate var events: [EventFacts] = []
    fileprivate var pin: PressPin?

    package init(button: CaptureAction.Button, flags: [CaptureAction.Modifier], element: Element,
                 point: CGPoint, time: TimeInterval, downID: Int64 = 0, number: Int64 = 0, clickCount: Int = 0) {
        self.button = button
        self.flags = flags
        self.element = element
        self.point = point
        self.time = time
        self.downID = downID
        self.number = number
        self.clickCount = clickCount
    }

    var menuCandidate: Bool { !moved && (button == .right || (button == .left && flags.contains(.control))) }

    /// Quartz documents matching numbers for a native pair. Two observed
    /// directed activations had distinct nonzero numbers. Only allow these
    /// to proceed to the second hit with independent endpoint evidence.
    fileprivate func directedRelease(at end: CGPoint, time now: TimeInterval, flags: CGEventFlags,
                                     count: Int, number up: Int64, pointer: Int64, handler: Int64) -> Bool {
        button == .left && !moved && self.flags.isEmpty && CaptureAction.modifiers(flags).isEmpty &&
            number != 0 && up != 0 && downID > 0 && downID == pointer &&
            (handlerWindow == 0 || handlerWindow == pointer) && (handler == 0 || handler == pointer) &&
            clickCount == 1 && count == 1 && end == point && time > 0 && now >= time &&
            now - time <= NSEvent.doubleClickInterval
    }

    package mutating func dragged(to point: CGPoint) {
        if hypot(point.x - self.point.x, point.y - self.point.y) >= PressPins.dragDistance { moved = true }
    }

    package func released(button: CaptureAction.Button, over end: Element?, count: Int) -> Outcome? {
        guard self.button == button else { return nil }
        // The control under the press owns the gesture. It may already be
        // gone or replaced when the release is examined. Only distance
        // separates a click from a drag.
        if moved { return end.map { .drag(element, $0) } }
        guard count > 0 else { return nil }
        if menuCandidate { return .contextMenu(element) }
        return .click(element, count)
    }

    package func menuOpened(bounds: CGRect, at now: TimeInterval) -> Outcome? {
        guard menuCandidate, (0...1).contains(now - time),
              !bounds.isInfinite, !bounds.isEmpty,
              bounds.insetBy(dx: -32, dy: -32).contains(point) else { return nil }
        return .contextMenu(element)
    }

    /// Mouse-up and AXMenuOpened compete for a single press. Consume it
    /// before delivering to a potentially reentrant sink.
    package static func consume(_ result: Outcome?, from pressed: inout Self?) -> (Self, Outcome)? {
        defer { pressed = nil }
        guard let pressed, let result else { return nil }
        return (pressed, result)
    }
}

/// A single passive, PID-scoped registration. The installer is replaceable
/// for lifecycle checks without creating or delivering input events.
@MainActor
package final class MouseTapRegistration {
    private static let mask: CGEventMask = [
        CGEventType.leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .rightMouseDown, .rightMouseUp, .rightMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged
    ].reduce(0) { $0 | (CGEventMask(1) << $1.rawValue) }
    // Ordinary clicks only. A drag signal cancels an inactive press.
    private static let inactiveMask: CGEventMask = [
        CGEventType.leftMouseDown, .leftMouseUp, .leftMouseDragged,
        .otherMouseDown, .otherMouseUp, .otherMouseDragged
    ].reduce(0) { $0 | (CGEventMask(1) << $1.rawValue) }

    package private(set) var pid: pid_t?
    package private(set) var generation: UInt64 = 0
    private var remove: (@Sendable () -> Void)?
    package private(set) var counts: [MouseCount: Int] = [:]
    private var sessionStart: UInt64 = 0
    private let reportTo: MouseTapRegistration?
    private var checks = [RecipientCheck: Int]()
    private var verification = [WindowCheck: Int]()
    private var buttonChecks = [ButtonCheck: Int]()
    private var handoffChecks = [HandoffCheck: Int]()
    private var pinChecks = [PinCheck: Int]()
    private var inactive = false

    init(reportTo: MouseTapRegistration? = nil) { self.reportTo = reportTo }

    func resetCounts() {
        counts.removeAll()
        checks.removeAll()
        verification.removeAll()
        buttonChecks.removeAll()
        handoffChecks.removeAll()
        pinChecks.removeAll()
        sessionStart = generation
    }
    func count(_ key: MouseCount) {
        if let reportTo { reportTo.count(key) }
        else { counts[key, default: 0] += 1 }
    }
    func note(_ key: RecipientCheck) {
        if let reportTo { reportTo.note(key) }
        else { checks[key, default: 0] += 1 }
    }
    func recordVerification(_ key: WindowCheck) {
        if let reportTo { reportTo.recordVerification(key) }
        else { verification[key, default: 0] += 1 }
    }
    func recordButton(_ key: ButtonCheck) {
        if let reportTo { reportTo.recordButton(key) }
        else { buttonChecks[key, default: 0] += 1 }
    }
    func recordHandoff(_ key: HandoffCheck) {
        if let reportTo { reportTo.recordHandoff(key) }
        else { handoffChecks[key, default: 0] += 1 }
    }
    func recordPin(_ key: PinCheck) {
        if let reportTo { reportTo.recordPin(key) }
        else { pinChecks[key, default: 0] += 1 }
    }
    /// Every nonzero counter by its fixed name, for the health record.
    package var totals: [String: Int] {
        var result = [String: Int]()
        for (key, n) in counts { result[key.rawValue] = n }
        for (key, n) in checks { result[key.rawValue] = n }
        for (key, n) in pinChecks { result[key.rawValue] = n }
        return result
    }
    func countStale(_ queuedAt: UInt64) {
        if queuedAt >= sessionStart { count(.stale) }
    }

    package var summary: String {
        let common = MouseCount.allCases.map { "\($0.rawValue)=\(counts[$0, default: 0])" }
        let extra = RecipientCheck.allCases.compactMap { key in checks[key].map { "\(key.rawValue)=\($0)" } }
        let trace = WindowCheck.allCases.compactMap { key in verification[key].map { "\(key.rawValue)=\($0)" } }
        let buttons = ButtonCheck.allCases.compactMap { key in buttonChecks[key].map { "\(key.rawValue)=\($0)" } }
        let commands = HandoffCheck.allCases.compactMap { key in handoffChecks[key].map { "\(key.rawValue)=\($0)" } }
        let pins = PinCheck.allCases.compactMap { key in pinChecks[key].map { "\(key.rawValue)=\($0)" } }
        return "MOUSE " + (common + extra + trace + buttons + commands + pins).joined(separator: " ")
    }

    @discardableResult
    package func update(pid: pid_t, selected: Bool, frontmost: Bool, inactive: Bool = false, actions: Bool,
                        permissions: CapturePermissions,
                        install: (pid_t, CGEventTapOptions, CGEventMask) -> (@Sendable () -> Void)?) -> Bool {
        guard pid > 0, selected, frontmost != inactive, actions, permissions.accessibilityTrusted,
              permissions.secureInput == false else {
            stop()
            return false
        }
        if self.pid == pid, self.inactive == inactive { return true }
        stop()
        let mask = inactive ? Self.inactiveMask : Self.mask
        guard let remove = install(pid, .listenOnly, mask) else { count(.installFailed); return false }
        count(.installed)
        self.pid = pid
        self.inactive = inactive
        self.remove = remove
        return true
    }

    package func accepts(targetPID: Int64, generation: UInt64) -> Bool {
        guard let pid else { return false }
        return self.generation == generation && Int64(pid) == targetPID
    }

    fileprivate func discardQueued() { generation &+= 1 }

    package func stop() {
        if pid != nil { count(.removed) }
        generation &+= 1
        pid = nil
        let cleanup = remove
        remove = nil
        cleanup?()
    }

    deinit { remove?() }
}

/// One selected application. The run-loop callback copies only
/// mouse fields. AX hit tests and tree work run outside the tap callback.
@MainActor
final class MouseObserver {
    private typealias Stroke = MouseStroke<AXUIElement>
    let registration: MouseTapRegistration
    init(reportTo: MouseTapRegistration? = nil) { registration = MouseTapRegistration(reportTo: reportTo) }
    private var active: AppInfo?
    private var allowed: () -> Bool = { false }
    private var scope: WindowKey?
    private var inactive: InactiveRecipient?
    private var pressWindow: AXUIElement?
    private var ownWindow: NSWindow?
    private var pressed: Stroke?
    var routing: DragRouting?
    var pinned: ((UInt64) -> PressPin?)?
    private var resolve: ((CGPoint, CGWindowID) -> DragLanding?)?
    private var receivedMove = false
    private var awaitingPopup: CaptureTimer? { didSet { oldValue?.invalidate() } }
    private var permissions: (() -> CapturePermissions)?
    private var allowsTitle: ((String?, AppInfo) -> Bool)?
    private var deliver: ((MouseObservation) -> Void)?
    // Only the selected PID's verified press can prepare a handoff.
    // Every abandonment path ends the provisional registration.
    var onPress: ((AXUIElement, CGWindowID) -> (() -> Void)?)?
    private var cancelPress: (() -> Void)?

    func matches(_ recipient: InactiveRecipient) -> Bool {
        guard let inactive else { return false }
        return inactive.app == recipient.app && inactive.current && registration.pid == recipient.app.pid &&
            inactive.running == recipient.running && inactive.ownWindow === recipient.ownWindow
    }

    func start(for app: AppInfo, window: WindowKey?, configuration: CaptureConfiguration,
               allowed: @escaping () -> Bool, permissions: @escaping () -> CapturePermissions,
               allowsTitle: @escaping (String?, AppInfo) -> Bool,
               ownWindow: NSWindow? = nil, inactive: InactiveRecipient? = nil,
               deliver: @escaping @MainActor (MouseObservation) -> Void) {
        if active != app || scope != window { stop() }
        guard allowed() else { return }
        self.allowed = allowed
        active = app
        scope = window
        self.inactive = inactive
        self.ownWindow = ownWindow
        self.permissions = permissions
        self.allowsTitle = allowsTitle
        self.deliver = deliver
        let flags = permissions()
        guard allowed() else { return }
        let installed = registration.update(pid: app.pid,
                                            selected: configuration.observes(app.bundle),
                                            frontmost: window != nil && inactive == nil && app.isCurrent(ownWindow: ownWindow),
                                            inactive: window == nil && inactive?.app == app && inactive?.current == true,
                                            actions: configuration.recordActions,
                                            permissions: flags, install: install)
        if !installed { stop() }
    }

    private func install(pid: pid_t, options: CGEventTapOptions, mask: CGEventMask) -> (@Sendable () -> Void)? {
        // The hidden own-process fixture calls enqueue directly, with no tap.
        if ownWindow != nil || inactive?.hiddenPeer != nil { return {} }
        guard options == .listenOnly else { return nil }
        return PassiveTap.install(pid: pid, mask: mask) { [weak self] type, event in self?.enqueue(type, event) }
    }

    private func permitted(_ app: AppInfo) -> Bool {
        guard active == app, inactive?.current ?? app.isCurrent(ownWindow: ownWindow), let state = permissions?(),
              state.accessibilityTrusted, state.secureInput == false else {
            registration.count(.scopeRejected)
            stop()
            return false
        }
        return true
    }

    func enqueue(_ type: CGEventType, _ event: CGEvent) {
        let endpoint: Bool
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // Reinstallation requires a fresh eligibility check.
            registration.count(.disabled)
            stop()
            return
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            registration.count(.down)
            endpoint = true
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            registration.count(.up)
            endpoint = true
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            registration.count(.moved)
            endpoint = false
        default: return
        }
        guard let app = active, permitted(app) else { return }
        let generation = registration.generation
        let target = event.getIntegerValueField(.eventTargetUnixProcessID)
        guard registration.accepts(targetPID: target, generation: generation) else {
            registration.count(.pidRejected)
            // A down in the main queue must not resurrect this gesture.
            registration.discardQueued()
            reset()
            return
        }
        let button: CaptureAction.Button
        switch type {
        case .leftMouseDown, .leftMouseUp, .leftMouseDragged: button = .left
        case .rightMouseDown, .rightMouseUp, .rightMouseDragged: button = .right
        case .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            guard event.getIntegerValueField(.mouseEventButtonNumber) == 2 else { registration.count(.invalid); return }
            button = .middle
        default: return
        }
        let point = event.location
        // A release can be delivered to the source underneath an overlay.
        // Take the top window at receipt, before the source handles the up.
        let top = endpoint && receivedMove ? routing?.top(point) : nil
        receivedMove = !endpoint
        let flags = event.flags
        let count = Int(event.getIntegerValueField(.mouseEventClickState))
        let pointerWindow = endpoint ? event.getIntegerValueField(.mouseEventWindowUnderMousePointer) : 0
        let handler = endpoint && inactive != nil
            ? event.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent) : 0
        let number = endpoint ? event.getIntegerValueField(.mouseEventNumber) : 0
        let facts = EventFacts(event)
        registration.count(.queued)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            guard self.registration.accepts(targetPID: target, generation: generation) else {
                self.registration.countStale(generation)
                return
            }
            guard self.permitted(app) else { return }
            self.receive(type, button: button, point: point, flags: flags, count: count, facts: facts,
                         app: app, pointerWindow: pointerWindow, handler: handler, number: number, top: top)
        }
    }

    private func receive(_ type: CGEventType, button: CaptureAction.Button, point: CGPoint, flags: CGEventFlags,
                         count: Int, facts: EventFacts, app: AppInfo,
                         pointerWindow: Int64, handler: Int64, number: Int64, top: CGWindowID?) {
        registration.count(.received)
        let stamp = facts.stamp, time = Double(stamp) / 1_000_000_000
        if inactive != nil && (button == .right || flags.contains(.maskControl) ||
            type == .leftMouseDragged || type == .otherMouseDragged) {
            reset()
            registration.count(.invalid)
            return
        }
        switch type {
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            reset()
            let generation = registration.generation
            let pin = inactive == nil ? pinned?(stamp) : nil
            // Resolving ownership can reenter AppKit and retire this tap.
            guard registration.accepts(targetPID: facts.target, generation: generation) else {
                registration.countStale(generation)
                return
            }
            let hit: (element: AXUIElement, window: AXUIElement, allowed: Bool, button: Bool)
            if let pin {
                // Already read at the press, with its title and site
                // verified. A menu or another window is not in this scope.
                guard pin.app == app, pin.owned, !pin.secret, let window = pin.window, scope == .system(window) else {
                    registration.count(.downMiss)
                    return
                }
                hit = (pin.element, window, true, pin.fields["role"] == kAXButtonRole)
            } else {
                guard let allowsTitle,
                      let live = try? SystemNode.hit(allowed: allowed, app: app, window: scope, at: point, ownWindow: ownWindow,
                                                     inactive: inactive, allowsTitle: { allowsTitle($0, app) }) else {
                    registration.count(.downMiss)
                    return
                }
                guard registration.accepts(targetPID: facts.target, generation: generation) else {
                    registration.countStale(generation)
                    return
                }
                hit = live
            }
            pressWindow = hit.window
            if inactive != nil { registration.note(hit.element == hit.window ? .downWindow : hit.button ? .downButton : .downOther) }
            pressed = Stroke(button: button, flags: CaptureAction.modifiers(flags), element: hit.element, point: point, time: time,
                             downID: pointerWindow, number: number, clickCount: count)
            // Retain just the decision. Count a blocked gesture only if it
            // completes and passes the ownership and gesture checks.
            pressed?.pressAllowed = hit.allowed
            pressed?.events = [facts]
            pressed?.pin = pin
            pressed?.handlerWindow = handler
            if inactive != nil, hit.allowed, button == .left, count == 1, number != 0,
               CaptureAction.modifiers(flags).isEmpty, let id = CGWindowID(exactly: pointerWindow),
               id != 0, handler == 0 || handler == pointerWindow {
                cancelPress = onPress?(hit.window, id)
            }
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            guard pressed?.button == button, awaitingPopup == nil else { registration.count(.invalid); reset(); return }
            pressed?.dragged(to: point)
            if pressed?.moved == true, resolve == nil { resolve = routing?.prepare(source: app) }
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            guard awaitingPopup == nil else { registration.count(.invalid); return }
            guard pressed?.button == button else { registration.count(.invalid); reset(); return }
            pressed?.events.append(facts)
            guard let stroke = pressed else { return }
            // For Control-left without a verified popup, two explicit
            // conflicting pointer windows cannot prove a single hit.
            let requireSameWindow = inactive != nil || (stroke.button == .left && stroke.menuCandidate)
            guard !requireSameWindow || stroke.downID == 0 || pointerWindow == 0 || stroke.downID == pointerWindow else {
                registration.count(.invalid); reset(); return
            }
            if number != stroke.number && (stroke.moved || inactive != nil) {
                guard inactive != nil, stroke.directedRelease(at: point, time: time, flags: flags, count: count,
                    number: number, pointer: pointerWindow, handler: handler) else {
                    registration.count(.invalid); reset(); return
                }
                pressed?.handoffPoint = point
            }
            var landing: DragLanding?
            if stroke.moved, routing != nil {
                guard let top, let verified = resolve?(point, top) else {
                    registration.count(.scopeRejected); reset(); return
                }
                landing = verified
            }
            if inactive == nil && !stroke.moved, let result = stroke.released(button: button, over: nil, count: count) {
                // The pressed window also vouches for the release only while
                // the window server names the same one for both.
                let same = stroke.downID == 0 || pointerWindow == 0 || stroke.downID == pointerWindow
                finish(result, release: same ? pressWindow.map { ($0, pointerWindow) } : nil)
                return
            }
            let peer = landing?.recipient
            let endApp = peer?.app ?? app
            let checkTitle: ((String?) -> Bool)? = stroke.moved || inactive != nil
                ? { [allowsTitle] in allowsTitle?($0, endApp) == true } : nil
            var step = RecipientCheck.upLookup
            var bothListed = false
            let hit = try? SystemNode.hit(allowed: allowed, app: peer?.app ?? app, window: peer == nil ? scope : nil, at: point,
                                          ownWindow: peer == nil ? ownWindow : nil, inactive: peer ?? inactive,
                                          allowDrop: stroke.moved && peer == nil,
                                          allowsTitle: checkTitle,
                                          retryEmpty: pressed?.handoffPoint != nil,
                                          press: peer == nil ? pressWindow : nil, progress: { phase in
                switch phase {
                case .bothOwnersListed:
                    bothListed = true
                    self.registration.note(phase)
                case .upRetry, .firstOwnerGone: self.registration.note(phase)
                default: step = phase
                }
            })
            if inactive != nil {
                if let hit { registration.note(hit.element == hit.window ? .upWindow : hit.button ? .upButton : .upOther) }
                guard let hit else {
                    registration.note(step)
                    registration.count(.upMiss); reset(); return
                }
                if hit.window != pressWindow {
                    registration.note(.upOtherWindow)
                    // A transient overlay can change which *window* AX
                    // returns for one fixed point. Only two window-level
                    // hits with an independently paired directed gesture
                    // can proceed to receiver verification. Neither is
                    // sufficient evidence for a control target.
                    guard bothListed, stroke.directedRelease(at: point, time: time, flags: flags, count: count,
                                                 number: number, pointer: pointerWindow, handler: handler),
                          stroke.pressAllowed, hit.allowed,
                          stroke.element == pressWindow, hit.element == hit.window else {
                        registration.count(.upMiss); reset(); return
                    }
                    pressed?.handoffPoint = point
                    registration.note(.splitHit)
                    finish(.click(stroke.element, count), release: (hit.window, pointerWindow))
                    return
                }
            }
            if hit?.allowed == false { pressed?.pressAllowed = false }
            let end = hit?.element
            let result = stroke.released(button: button, over: end, count: count)
            if let end {
                if result == nil { registration.count(end == stroke.element ? .invalid : .differentTarget) }
            } else {
                registration.count(.upMiss)
            }
            // A popup can intercept the release. Preserve the existing
            // late AX confirmation opportunity only for an unresolved hit.
            // Expiry discards it. A verified pair never waits on this timer.
            if result == nil, stroke.button == .left, stroke.menuCandidate {
                let timer = CaptureTimer(interval: 0.3, repeats: false) { [weak self] fired in
                    guard self?.awaitingPopup === fired else { return }
                    self?.reset()
                }
                timer.fireDate = Date().addingTimeInterval(0.3)
                awaitingPopup = timer
                timer.schedule()
                return
            }
            finish(result, release: hit.map { ($0.window, landing.map { Int64($0.number) } ?? pointerWindow) },
                   landing: landing)
        default: break
        }
    }

    func menuOpened(_ menu: AXUIElement) {
        guard let app = active, let scope, let stroke = pressed, stroke.menuCandidate,
              permitted(app), let rect = try? SystemNode.menuBounds(allowed: allowed, menu, app: app, window: scope, ownWindow: ownWindow),
              let result = stroke.menuOpened(bounds: rect, at: ProcessInfo.processInfo.systemUptime)
        else { return }
        finish(result, menu: menu)
    }

    private func finish(_ result: Stroke.Outcome?, menu: AXUIElement? = nil,
                        release: (window: AXUIElement, id: Int64)? = nil, landing: DragLanding? = nil) {
        let owner = scope ?? pressWindow.map(WindowKey.system)
        let resolution = Stroke.consume(result, from: &pressed)
        let cancel = cancelPress
        cancelPress = nil
        defer { cancel?() }
        reset()
        guard let (current, result) = resolution else { return }
        switch result {
        case .click: registration.count(.click)
        case .drag:
            guard release != nil else { registration.count(.invalid); return }
            registration.count(.drag)
        case .contextMenu: registration.count(.menu)
        }
        guard let app = active, let owner, permitted(app) else { return }
        deliver?(MouseObservation(pid: app.pid, window: owner, stroke: current, result: result, menu: menu,
                                  release: release, landing: landing))
    }

    private func reset() {
        cancelPress?()
        cancelPress = nil
        pressWindow = nil
        awaitingPopup = nil
        resolve = nil
        if pressed != nil { registration.count(.reset) }
        pressed = nil
    }

    func stop() {
        reset()
        registration.stop()
        routing = nil
        receivedMove = false
        allowed = { false }
        active = nil
        scope = nil
        inactive = nil
        ownWindow = nil
        permissions = nil
        allowsTitle = nil
        onPress = nil
        pinned = nil
        deliver = nil
    }
}
