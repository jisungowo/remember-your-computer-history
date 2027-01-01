import AppKit
import ApplicationServices

/// Selection changes inside an input method's own windows.
@MainActor
final class CandidateWatch {
    let app: AppInfo
    private let observer: AXSubscription
    private let changed: (AXUIElement) -> Void

    init?(_ app: AppInfo, changed: @escaping (AXUIElement) -> Void) {
        self.app = app
        self.changed = changed
        guard let port = AXSubscription(app.pid) else { return nil }
        let application = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(application, 0.2)
        var subscribed = false
        for name in [kAXSelectedChildrenChangedNotification, kAXSelectedRowsChangedNotification, kAXSelectedCellsChangedNotification]
        where port.add(name, to: application) == .success {
            subscribed = true
        }
        guard subscribed else { return nil }
        observer = port
        port.attach { [weak self] element, _ in self?.changed(element) }
    }
}

/// Workspace callbacks can already be queued when a session ends. They
/// belong to this specific subscription, even after a restart in place.
@MainActor
private final class ForegroundWatch {
    private final class Tokens {
        let center: NotificationCenter
        var values: [NSObjectProtocol] = []
        init(_ center: NotificationCenter) { self.center = center }
        deinit { for token in values { center.removeObserver(token) } }
    }

    private let tokens: Tokens
    init(activated: @escaping @MainActor @Sendable () -> Void,
         deactivated: @escaping @MainActor @Sendable (pid_t) -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        tokens = Tokens(center)
        tokens.values.append(center.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self != nil { activated() } }
        })
        tokens.values.append(center.addObserver(forName: NSWorkspace.didDeactivateApplicationNotification,
                                                object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.processIdentifier
            MainActor.assumeIsolated { if self != nil { deactivated(pid) } }
        })
    }
}

/// Notifications are hints only. Every delivery goes back through eligibility
/// and focus checks. Polling can recover focus and selection, but never
/// manufactures a value-change hint for an editor.
@MainActor
final class CaptureNotifications {
    private var foreground: ForegroundWatch?
    private var observer: AXSubscription?
    private var app: AppInfo?
    // Registration can pump the run loop. Stopping or starting again for
    // the same application retires the earlier attempt, even before a port exists.
    private var attempt: UInt64 = 0
    private var missing: [String] = []
    private var attempts = 0
    private var registration: ((String, AXError) -> Void)?
    private var registrationFailure: ((String) -> AXError?)?
    var registrationExhausted: Bool { !missing.isEmpty && attempts == 0 }
    var watchingFocus: Bool { observer != nil }
    private var batch: CaptureTimer?
    private var selectionDeadline: Date?
    var settlesTextSelection = false
    private var retry: CaptureTimer?
    // The delayed timer identifies the entire action. Replacing it or
    // leaving the verified scope retires both observations together.
    private var earlyClick: CaptureTimer?
    var afterClick: CaptureTimer? {
        didSet {
            oldValue?.invalidate()
            earlyClick?.invalidate()
            earlyClick = nil
        }
    }
    var selectedList: CaptureTimer? { didSet { oldValue?.invalidate() } }

    // Fill only the first normal polling interval after a new selection.
    // No timer is sustained by its own samples or by an unchanged poll.
    func checkSelectedList(_ sample: @escaping (CaptureTimer) -> Bool) {
        let deadline = ContinuousClock.now + .seconds(1)
        var remaining = 4
        let timer = CaptureTimer(interval: 0.2, repeats: true) { [weak self] fired in
            guard let self, self.selectedList === fired else { fired.invalidate(); return }
            let keep = ContinuousClock.now < deadline && sample(fired)
            remaining -= 1
            if self.selectedList === fired && (!keep || remaining == 0) { self.selectedList = nil }
        }
        timer.fireDate = Date().addingTimeInterval(0.2)
        selectedList = timer
        timer.schedule()
    }

    // A short-lived result and the slower page load have independent
    // deadlines. The first sample never shifts or replaces the second.
    func checkAfterAction(command: Bool, secondReview: Bool, _ sample: @escaping (CaptureTimer, Bool) -> Void) {
        let start = ContinuousClock.now
        let deadline = start + .milliseconds(command ? 500 : 3000)
        let timer = CaptureTimer(fire: Date().addingTimeInterval(command ? 0.15 : 2), interval: 0, repeats: false) { [weak self] fired in
            guard let self, self.afterClick === fired else { return }
            if ContinuousClock.now <= deadline { sample(fired, false) }
            if self.afterClick === fired { self.afterClick = nil }
        }
        afterClick = timer
        timer.schedule()
        guard !command, !secondReview else { return }
        let early = CaptureTimer(fire: Date().addingTimeInterval(0.25), interval: 0, repeats: false) { [weak self] fired in
            guard let self, self.earlyClick === fired, let action = self.afterClick else { return }
            self.earlyClick = nil
            if ContinuousClock.now <= start + .milliseconds(750) { sample(action, true) }
        }
        earlyClick = early
        early.schedule()
    }
    private var retryIndex = 0
    private var retryDeadline: ContinuousClock.Instant?
    private(set) var focusRevision: UInt = 0
    private var pendingSelection: String?
    private var changed: ((String?) -> Void)?
    private var sameFocus: ((AXUIElement) -> Bool)?
    private var menuOpened: ((AXUIElement) -> Void)?
    private var contentChanged: ((AXUIElement?, String) -> Void)?
    private var markingBegan: ((AXUIElement) -> Void)?
    /// What the control that announced a change did, focused or not.
    enum Notice { case list, text, window }
    private var announced: ((AXUIElement, Notice) -> Void)?
    private static let listNames: Set<String> = [
        kAXSelectedChildrenChangedNotification, kAXSelectedRowsChangedNotification, kAXSelectedColumnsChangedNotification,
        kAXSelectedCellsChangedNotification, kAXSelectedChildrenMovedNotification
    ]
    private let markingName = NSAccessibility.Notification.NSAccessibilityTextInputMarkingSessionBegan.rawValue

    func watchForeground(activated: @escaping @MainActor @Sendable () -> Void,
                         deactivated: @escaping @MainActor @Sendable (pid_t) -> Void) {
        foreground = ForegroundWatch(activated: activated, deactivated: deactivated)
    }

    func watchAX(app: AppInfo, menus: Bool, ownWindow: NSWindow? = nil,
                 registrationFailure: ((String) -> AXError?)? = nil,
                 registration: ((String, AXError) -> Void)? = nil,
                 sameFocus: ((AXUIElement) -> Bool)? = nil,
                 markingBegan: ((AXUIElement) -> Void)? = nil,
                 contentChanged: ((AXUIElement?, String) -> Void)? = nil,
                 announced: ((AXUIElement, Notice) -> Void)? = nil, changed: @escaping (String?) -> Void,
                 menuOpened: @escaping (AXUIElement) -> Void) {
        if self.app != app { stopAX() }
        guard observer == nil else { return }
        attempt &+= 1
        let started = attempt
        guard app.isCurrent(ownWindow: ownWindow), attempt == started else { return }
        // A starting application can reject registration. Keep the bounded
        // poll usable and retry registration on the next fresh observation.
        self.app = app
        self.changed = changed
        guard let created = AXSubscription(app.pid, report: registration), attempt == started else { return }
        self.observer = created
        self.sameFocus = sameFocus
        self.menuOpened = menuOpened
        self.contentChanged = contentChanged
        self.markingBegan = markingBegan
        self.announced = announced
        self.registration = registration
        self.registrationFailure = ownWindow == nil ? nil : registrationFailure
        missing = [kAXFocusedWindowChangedNotification, kAXFocusedUIElementChangedNotification,
                   kAXLoadCompleteNotification, kAXLayoutCompleteNotification,
                   kAXSelectedTextChangedNotification, kAXSelectedChildrenChangedNotification,
                   kAXSelectedRowsChangedNotification]
        if announced != nil {
            missing += [kAXSelectedColumnsChangedNotification, kAXSelectedCellsChangedNotification,
                        kAXSelectedChildrenMovedNotification]
        }
        if menus { missing.append(kAXMenuOpenedNotification) }
        if contentChanged != nil { missing += [kAXValueChangedNotification, kAXTitleChangedNotification] }
        if markingBegan != nil { missing.append(markingName) }
        attempts = 4 // Initial registration, then up to three independently successful AX observations.
        retryMissing(app: app, ownWindow: ownWindow)
        if observer === created {
            created.attach { [weak self] element, name in self?.receive(name, element: element) }
        }
    }

    func retryMissing(app: AppInfo, ownWindow: NSWindow?) {
        guard !missing.isEmpty, attempts > 0, let observer, self.app == app,
              app.isCurrent(ownWindow: ownWindow), self.observer === observer else { return }
        let application = AXUIElementCreateApplication(app.pid)
        let names = missing
        missing.removeAll()
        attempts -= 1
        for name in names {
            let status = registrationFailure?(name) ?? observer.add(name, to: application)
            guard self.observer === observer else { return }
            registration?(name, status)
            guard self.observer === observer else { return }
            // A running but busy host can fail just one request. Preserve
            // successes and never keep probing an unsupported notification.
            if status == .cannotComplete || status == .failure || status == .invalidUIElement {
                missing.append(name)
            }
        }
    }

    /// Only a fresh observation can replace an unstable first sample.
    /// Load/layout notifications may advance a scheduled check, never add
    /// more work to the budget or become evidence of an edit.
    func retryUnstableWindow() {
        guard changed != nil, retry == nil else { return }
        let delays = [0.04, 0.12, 0.25]
        if retryIndex == 0 { retryDeadline = .now + .milliseconds(600) }
        guard let deadline = retryDeadline, retryIndex < delays.count,
              ContinuousClock.now + .seconds(delays[retryIndex]) <= deadline else { return }
        let timer = CaptureTimer(fire: Date().addingTimeInterval(delays[retryIndex]), interval: 0, repeats: false) {
            [weak self] fired in
            guard let self, self.retry === fired else { return }
            self.retry = nil
            if ContinuousClock.now <= deadline { self.changed?(nil) }
        }
        retryIndex += 1
        retry = timer
        timer.schedule()
    }

    func cancelRetry() {
        retry?.invalidate()
        retry = nil
        retryIndex = 0
        retryDeadline = nil
    }

    private func receive(_ name: String, element: AXUIElement) {
        if name == kAXLoadCompleteNotification || name == kAXLayoutCompleteNotification {
            // Application-wide load hints can come from an unrelated
            // frame. Never let one consume a pending post-click check.
            retry?.fireDate = Date()
            return
        }
        if name == kAXValueChangedNotification || name == kAXTitleChangedNotification {
            contentChanged?(element, name)
            return
        }
        if name == markingName {
            markingBegan?(element)
            return
        }
        let newFocus = name == kAXFocusedWindowChangedNotification || name == kAXFocusedUIElementChangedNotification
        // Only a revalidated control within the same window can keep its
        // scope. A focused-window change always invalidates the old one.
        // The focus check can itself run AX and deliver a new scope. An
        // older notification must not touch a successor's timers or editor.
        let started = attempt
        let unchanged = name == kAXFocusedUIElementChangedNotification && sameFocus?(element) == true
        guard started == attempt else { return }
        if newFocus && !unchanged {
            afterClick = nil
            selectedList = nil
            focusRevision &+= 1
            // Cancel before batching. Even a brief focus excursion ends an edit.
            contentChanged?(nil, name)
            guard started == attempt else { return }
        }
        if name == kAXMenuOpenedNotification {
            menuOpened?(element)
            return
        }
        let now = Date()
        if Self.listNames.contains(name) { announced?(element, .list) }
        else if name == kAXSelectedTextChangedNotification { announced?(element, .text) }
        else if name == kAXFocusedWindowChangedNotification { announced?(element, .window) }
        guard started == attempt else { return }
        if name == kAXSelectedTextChangedNotification || Self.listNames.contains(name) {
            pendingSelection = name
            // Bound postponement during a continuous drag. Read the live
            // selection on each batch, never replay an old control's value.
            // Text selected by dragging settles once, instead of every quarter second of the drag.
            let dragging = settlesTextSelection && name == kAXSelectedTextChangedNotification
            if selectionDeadline == nil { selectionDeadline = now.addingTimeInterval(dragging ? 1.5 : 0.25) }
        }
        // Revalidate a new focus on the next run-loop turn. A selection
        // burst cannot postpone that check. Coalesce the rest for the same
        // short interval as the focused editor's evidence read.
        let quiet = settlesTextSelection && name == kAXSelectedTextChangedNotification ? 0.3 : 0.07
        let desired = now.addingTimeInterval(newFocus ? 0 : quiet)
        let fire = min(desired, selectionDeadline ?? desired)
        if let batch {
            if batch.fireDate > now { batch.fireDate = fire }
            return
        }
        let timer = CaptureTimer(fire: fire, interval: 0, repeats: false) { [weak self] fired in
            guard let self, self.batch === fired else { return }
            self.batch = nil
            self.selectionDeadline = nil
            let selection = self.pendingSelection
            self.pendingSelection = nil
            self.changed?(selection)
        }
        batch = timer
        timer.schedule()
    }

    func stopAX() {
        attempt &+= 1
        selectedList = nil
        afterClick = nil
        cancelRetry()
        observer?.invalidate()
        observer = nil
        missing.removeAll()
        attempts = 0
        registration = nil
        registrationFailure = nil
        app = nil
        changed = nil
        sameFocus = nil
        menuOpened = nil
        contentChanged = nil
        markingBegan = nil
        announced = nil
        batch?.invalidate()
        batch = nil
        selectionDeadline = nil
        pendingSelection = nil
    }

    func stop() {
        stopAX()
        foreground = nil
    }
}
