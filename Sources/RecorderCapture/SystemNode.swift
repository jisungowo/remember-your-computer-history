import AppKit
import ApplicationServices
import Foundation
import Security

@MainActor
extension AppInfo {
    static func frontmost(in scope: CaptureConfiguration) -> Self? {
        guard !scope.observesNothing, let app = NSWorkspace.shared.frontmostApplication,
              let bundle = app.bundleIdentifier, scope.observes(bundle),
              // Our own window has a dedicated in-process path.
              !scope.everyApplication || app.processIdentifier != getpid(),
              app.isActive, !app.isTerminated, app.processIdentifier > 0 else { return nil }
        return Self(bundle: bundle, name: app.localizedName ?? bundle, pid: app.processIdentifier, in: scope)
    }

    /// An application is in front, and it is one that is not recorded. False
    /// also for the moment in which the system names none.
    static func otherInFront(in scope: CaptureConfiguration) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication, app.isActive, !app.isTerminated else { return false }
        return !scope.observes(app.bundleIdentifier ?? "") || app.processIdentifier == getpid()
    }

    /// Running processes within the scope. Without a list these are the
    /// applications with a Dock presence, plus a menu bar one while in front.
    static func running(in scope: CaptureConfiguration) -> [NSRunningApplication] {
        guard scope.everyApplication else {
            return scope.bundleIdentifiers.filter(scope.observes).flatMap { bundle in
                NSRunningApplication.runningApplications(withBundleIdentifier: bundle)
                    .filter { sameText($0.bundleIdentifier, bundle) }
            }
        }
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return NSWorkspace.shared.runningApplications.filter { app in
            (app.activationPolicy == .regular || app.processIdentifier == front) &&
                app.processIdentifier != getpid() && app.bundleIdentifier.map(scope.observes) == true
        }
    }

    /// Parts of the system that take input without ever coming to the front.
    static func attached(in scope: CaptureConfiguration) -> (dock: [Self], methods: [Self], surfaces: [Self]) {
        var dock: [Self] = [], methods: [Self] = [], surfaces: [Self] = []
        for process in NSWorkspace.shared.runningApplications where process.processIdentifier > 0 && !process.isTerminated {
            guard let bundle = process.bundleIdentifier, !scope.excludedBundleIdentifiers.containsBundle(bundle) else { continue }
            let app = Self(bundle: bundle, name: process.localizedName ?? bundle, pid: process.processIdentifier, in: scope)
            if app.isDock, scope.observes(bundle) { dock.append(app) }
            // Its words follow the scope of the application being typed into.
            if app.isInputMethod, scope.recordKeyboardText { methods.append(app) }
            // Spotlight, Control Center, notifications and menu bar
            // applications. Engine processes never own what is clicked.
            if scope.skipsUnreadableParts, scope.everyApplication,
               process.activationPolicy == .accessory || app.drawsForOthers,
               app.pid != getpid(), !app.isDock, !app.isInputMethod, !bundle.hasPrefix("com.apple.WebKit."),
               !bundle.hasSuffix(".helper"), scope.observes(bundle) {
                var panel = app
                panel.surface = true
                surfaces.append(panel)
            }
        }
        return (dock, methods, surfaces)
    }

    var isFrontmost: Bool {
        guard let app = NSWorkspace.shared.frontmostApplication else { return false }
        return app.processIdentifier == pid && sameText(app.bundleIdentifier, bundle) &&
            app.isActive && !app.isTerminated
    }

    func isCurrent(ownWindow: NSWindow?) -> Bool {
        guard let ownWindow else { return isFrontmost }
        return pid == getpid() && !NSApp.isActive && NSApp.keyWindow == nil &&
            !ownWindow.isVisible && !ownWindow.isKeyWindow &&
            NSApp.accessibilityFocusedWindow() as? NSWindow === ownWindow
    }
}

/// Selected recipient outside the workspace foreground. Its actual AX
/// activation and window focus are checked separately for each action.
/// Hold the running instance so PID reuse cannot revive a registration.
@MainActor
struct InactiveRecipient {
    let app: AppInfo
    var running: NSRunningApplication?
    var ownWindow: NSWindow?
    // A test-launched, inactive helper has real AX and Quartz identities
    // but no on-screen surface. It never receives an input monitor.
    var hiddenPeer: Process?

    var windowOptions: CGWindowListOption {
        hiddenPeer == nil ? [.optionOnScreenOnly, .excludeDesktopElements] : [.optionAll, .excludeDesktopElements]
    }

    var current: Bool {
        if let ownWindow {
            return app.pid == getpid() && !NSApp.isActive && NSApp.keyWindow == nil &&
                (NSApp.accessibilityFocusedWindow() == nil || NSApp.isAccessibilityFrontmost()) &&
                !ownWindow.isVisible && !ownWindow.isKeyWindow
        }
        if let hiddenPeer, !hiddenPeer.isRunning || hiddenPeer.processIdentifier != app.pid { return false }
        guard let running else { return false }
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        return !running.isTerminated && running.processIdentifier == app.pid &&
            front.processIdentifier != app.pid &&
            sameText(running.bundleIdentifier, app.bundle)
    }
}

/// Hits, focus, targets and values must belong to the selected process.
/// Only a verified WebKit attachment can bridge a structural tree edge.
@MainActor
struct SystemNode: CaptureNode {
    let key: AXUIElement
    private let reader: AXReader
    var nearDeadline: Bool { reader.nearDeadline }
    var skipsUnreadable: Bool { reader.app.tolerating != nil }
    let window: AXUIElement
    var placement: CGRect? { reader.placements?.frames[key] }

    /// Cheap scope check for a notification. Never fetch AXValue here.
    static func hasFocus(allowed: @escaping () -> Bool, app: AppInfo, window: AXUIElement, element: AXUIElement,
                         ownWindow: NSWindow?) throws -> Bool {
        let reader = AXReader(allowed: allowed, app: app, ownWindow: ownWindow)
        let current = try reader.focus()
        return current.0 == window && current.1 == element
    }

    /// Revalidate an already captured window, without reading any more
    /// content. Focus can have moved on within the same foreground process.
    /// A previous window needs live membership, never the new one's bounds.
    static func windowReview(allowed: @escaping () -> Bool, app: AppInfo, window: AXUIElement,
                             ownWindow: NSWindow?, ownBatch: (([String], [AnyObject]) -> [AnyObject])? = nil,
                             ownRenderer: ((AXUIElement) -> (pid_t, Bool)?)? = nil) throws -> Observation<Self> {
        var host: NSWindow?
        if let ownWindow {
            guard !ownWindow.isVisible, !ownWindow.isKeyWindow,
                  let current = NSApp.accessibilityFocusedWindow() as? NSWindow else { throw ReadFailure.privacy }
            host = current
        }
        let reader = AXReader(allowed: allowed, app: app, ownWindow: host, ownBatch: ownBatch, ownRenderer: ownRenderer)
        let (active, focus) = try reader.focus()
        guard let front = active else { throw ReadFailure.privacy }
        var tree = reader
        if front == window { tree.attachments = WebAttachments() }
        let root = Self(key: window, reader: tree, window: window)
        let title = try reader.windowTitle(window)
        func validate() throws -> Bool {
            if front != window {
                let fields = try reader.read(AXUIElementCreateApplication(app.pid), [kAXWindowsAttribute])
                guard let windows = fields[kAXWindowsAttribute] as? [AXUIElement],
                      windows.contains(window), windows.contains(front) else { return false }
            }
            return try sameText(reader.windowTitle(window), title) && reader.isCurrent
        }
        guard try validate() else { throw ReadFailure.privacy }
        // A focused secure control need not appear in AXChildren.
        let control = try app.tolerating != nil && reader.isPassword(focus) ? nil : focus
        let target = front == window ? try reader.reached(control, in: window).map { Self(key: $0, reader: reader.serving($0), window: window) } : nil
        var review = Observation(key: .system(window), title: title, root: root, target: target, origin: nil) {
            try tree.verifyAttachments(in: window)
            let current = try reader.focus()
            return try current.0 == front && (front != window || current.1 == focus) && validate()
        }
        if front == window { review.bounds = { try reader.bounds(of: window) } }
        return review
    }

    /// Only recheck metadata on the old editor. Its current content is no
    /// longer attributable to the formerly focused observation.
    static func editorBoundary(app: AppInfo, window: AXUIElement, element: AXUIElement,
                               ownWindow: NSWindow?, leavingApp: Bool,
                               ownRenderer: ((AXUIElement) -> (pid_t, Bool)?)?,
                               ownBatch: (([String], [AnyObject]) -> [AnyObject])?,
                               valid: @escaping () -> Bool) throws -> Observation<Self> {
        let running = ownWindow == nil ? NSRunningApplication(processIdentifier: app.pid) : nil
        let reader = AXReader(allowed: valid, app: app, ownWindow: ownWindow, ownBatch: ownBatch, ownRenderer: ownRenderer, boundary: (window, {
            guard valid() else { return false }
            if let ownWindow {
                return app.pid == getpid() && !NSApp.isActive && NSApp.keyWindow == nil &&
                    !ownWindow.isVisible && !ownWindow.isKeyWindow
            }
            guard let running, !running.isTerminated, sameText(running.bundleIdentifier, app.bundle) else { return false }
            return leavingApp || app.isFrontmost
        }))
        var tree = reader
        tree.attachments = WebAttachments()
        let root = Self(key: window, reader: tree, window: window)
        let editor = Self(key: element, reader: reader, window: window)
        func validate() throws {
            let fields = try reader.read(element, [kAXWindowAttribute, kAXRoleAttribute, kAXSubroleAttribute])
            guard try axElement(fields[kAXWindowAttribute]) == window, try editor.isEditableText() else {
                throw ReadFailure.unavailable
            }
        }
        let initial = try reader.windowTitle(window)
        return Observation(key: .system(window), title: initial, root: root, target: editor,
                           origin: nil, focused: editor, preflight: validate) {
            try tree.verifyAttachments(in: window)
            try validate()
            return try sameText(reader.windowTitle(window), initial) && reader.isCurrent
        }
    }

    /// The panel of an application that never comes to the front. Only its
    /// own press or key asks for it.
    static func surface(allowed: @escaping () -> Bool, app: AppInfo, window: AXUIElement) throws -> Observation<Self> {
        guard app.surface, let running = NSRunningApplication(processIdentifier: app.pid) else { throw ReadFailure.privacy }
        var reader = AXReader(allowed: allowed, app: app, ownWindow: nil)
        reader.standing = { !running.isTerminated && sameText(running.bundleIdentifier, app.bundle) }
        reader.attachments = WebAttachments()
        let tree = reader, title = try tree.windowTitle(window)
        return Observation(key: .system(window), title: title, root: Self(key: window, reader: tree, window: window),
                           target: nil, origin: nil) {
            try tree.verifyAttachments(in: window)
            return try sameText(tree.windowTitle(window), title) && tree.isCurrent
        }
    }

    /// `secure` says whether secure input is on, or could be.
    static func observation(allowed: @escaping () -> Bool, secure: @escaping () -> Bool, app: AppInfo, mouse: MouseObservation?, ownWindow: NSWindow? = nil,
                            notifications: CaptureNotifications,
                            ownBatch: (([String], [AnyObject]) -> [AnyObject])? = nil,
                            ownRenderer: ((AXUIElement) -> (pid_t, Bool)?)? = nil,
                            collected: ((AXUIElement) -> WindowReading?)? = nil,
                            identifyDrag: ((Self, Self) throws -> Int64)? = nil) throws -> Observation<Self> {
        let revision = notifications.focusRevision
        var reader = AXReader(allowed: allowed, app: app, ownWindow: ownWindow, ownBatch: ownBatch, ownRenderer: ownRenderer)
        if app.placed { reader.placements = Placements() }
        guard reader.isCurrent, mouse?.pressAllowed != false else { throw ReadFailure.privacy }
        let (currentWindow, reported) = try reader.focus()
        guard let window = currentWindow else { throw ReadFailure.noWindow }
        // Whoever types a password has no focused control here, and with it no
        // selection, no edits and no keys. The rest of the window stays.
        let typing = secure()
        if app.tolerating != nil { reader.sees(reported, secure: typing) }
        let guarded = try app.tolerating != nil && (typing || reader.isPassword(reported))
        if typing, reported == nil { reader.focusUnknown = true }
        let focused = guarded ? nil : mouse?.menu == nil ? try reader.reached(reported, in: window) : reported
        if let mouse, mouse.window != .system(window) { throw ReadFailure.privacy }
        var tree = reader
        tree.attachments = WebAttachments()
        // Collected a moment ago, when it could have been private or on another page.
        let earlier = collected?(window)
        guard earlier?.isCurrent(window) != false else { throw ReadFailure.unstable }
        tree.collected = earlier
        let root = Self(key: window, reader: tree, window: window)
        let title = try reader.windowTitle(window)
        let end = mouse?.drag?.window ?? window
        let landing = mouse?.drag?.landing
        let peer = landing?.recipient
        guard landing?.current() != false else { throw ReadFailure.privacy }
        var receiver = peer.map { AXReader(allowed: allowed, app: $0.app, ownWindow: nil, inactive: $0) } ?? reader
        if end != window { receiver.attachments = WebAttachments() }
        let destination = Self(key: end, reader: receiver, window: end)
        let endTitle = end == window ? title : try receiver.windowTitle(end)
        func node(_ key: AXUIElement) -> Self {
            return Self(key: key, reader: reader.serving(key), window: window)
        }
        func validate(_ key: AXUIElement, in window: AXUIElement, menu: AXUIElement? = nil) throws {
            if key == window { return }
            if app.tolerating != nil, menu == nil, peer == nil, mouse?.drag == nil {
                guard try reader.reached(key, in: window) != nil else { throw ReadFailure.privacy }
                return
            }
            let ownerReader = window == end ? receiver : reader
            let fields = try ownerReader.read(key, [kAXWindowAttribute, kAXRoleAttribute, kAXSubroleAttribute])
            let owner = try axElement(fields[kAXWindowAttribute])
            if owner == window { return }
            // A confirmed popup or one of its items may take AX focus
            // without an AXWindow. Only the original click is a target.
            if owner == nil, let menu {
                if key == menu && fields[kAXRoleAttribute] as? String == kAXMenuRole { return }
                if fields[kAXRoleAttribute] as? String == kAXMenuItemRole {
                    let parent = try reader.read(key, [kAXParentAttribute])
                    if try axElement(parent[kAXParentAttribute]) == menu { return }
                }
            }
            throw ReadFailure.privacy
        }
        // The click can remove its own target. Its descriptor was read at
        // the press, so the resulting tree still belongs to this action.
        var removed: Element?
        if let mouse, mouse.drag == nil, let pin = mouse.pin, (try? validate(mouse.target, in: end)) == nil {
            removed = pin.fields
        }
        func validateScope() throws {
            guard landing?.current() != false else { throw ReadFailure.privacy }
            if let focused { try validate(focused, in: window, menu: mouse?.menu) }
            if let mouse {
                if removed == nil { try validate(mouse.target, in: end) }
                if let origin = mouse.origin { try validate(origin, in: window) }
                if end != window {
                    let fields = try reader.read(AXUIElementCreateApplication(app.pid), [kAXWindowsAttribute])
                    guard let windows = fields[kAXWindowsAttribute] as? [AXUIElement], windows.contains(window)
                    else { throw ReadFailure.privacy }
                    if peer != nil {
                        try receiver.requireRecipientWindow(end)
                    } else if !windows.contains(end) { throw ReadFailure.privacy }
                }
            }
        }
        let target = removed != nil ? nil : (mouse?.target ?? focused).map { Self(key: $0, reader: receiver.serving($0), window: end) }
        var drop: (root: Self, title: String?, number: Int64, app: AppInfo)?
        if mouse?.drag != nil {
            guard let identifyDrag else { throw ReadFailure.privacy }
            let number = try identifyDrag(root, destination)
            if end != window { drop = (destination, endTitle, number, peer?.app ?? app) }
        }
        return Observation(key: .system(window), title: title, root: root, target: target,
                           origin: mouse?.origin.map(node), focused: focused.map(node), removedTarget: removed,
                           pressed: mouse?.drag == nil ? mouse?.pin?.fields : nil, drop: drop, guarded: guarded, preflight: validateScope,
                           bounds: { try reader.bounds(of: window) }) {
            guard app.tolerating == nil || secure() == typing, earlier?.isCurrent(window) != false else { throw ReadFailure.unstable }
            try tree.verifyAttachments(in: window)
            let current = try reader.focus()
            guard current.0 == window, current.1 == reported else { throw ReadFailure.unstable }
            try validateScope()
            if end != window {
                try receiver.verifyAttachments(in: end)
                guard try sameText(receiver.windowTitle(end), endTitle) else { return false }
            }
            let now = try reader.windowTitle(window)
            guard revision == notifications.focusRevision else { throw ReadFailure.unstable }
            guard sameText(now, title) else { throw ReadFailure.changedTitle(now) }
            return reader.isCurrent && landing?.current() != false
        }
    }

    /// Exclude static text, read-only documents, disabled controls and other
    /// AXValue producers (sliders, progress indicators, etc.). Query only.
    func isEditableText() throws -> Bool {
        try editableTextRole() != nil
    }

    /// The public AppKit marking attribute can be absent or collapsed,
    /// including after a commit that did not post a marking-end notification.
    func markedRange() throws -> NSRange? {
        let name = NSAccessibility.Attribute.textInputMarkedRangeAttribute.rawValue
        let fields = try reader.read(key, [kAXRoleAttribute, kAXSubroleAttribute, name])
        guard let value = fields[name], CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var raw = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &raw), raw.location >= 0,
              raw.location != NSNotFound, raw.length > 0 else { return nil }
        return NSRange(location: raw.location, length: raw.length)
    }

    /// Return is called a submission everywhere but in a
    /// text area, where it starts a new line.
    func submitsOnReturn() throws -> Bool {
        guard skipsUnreadable else { return false }
        let fields = try reader.read(key, [kAXRoleAttribute, kAXSubroleAttribute])
        guard let role = fields[kAXRoleAttribute] as? String, role != kAXTextAreaRole else { return false }
        return try markedRange() == nil
    }

    func editableTextRole() throws -> String? {
        let fields = try reader.read(key, [kAXRoleAttribute, kAXSubroleAttribute, kAXEnabledAttribute])
        // AppKit NSTextView can omit AXEnabled. An explicit false vetoes
        // the edit, and AXValue must be positively reported settable.
        guard let role = fields[kAXRoleAttribute] as? String,
              role == kAXTextAreaRole || role == kAXTextFieldRole,
              fields[kAXEnabledAttribute] as? Bool != false else { return nil }
        var settable = DarwinBoolean(false)
        let result = AXUIElementIsAttributeSettable(key, kAXValueAttribute as CFString, &settable)
        if result == .attributeUnsupported || result == .noValue { return nil }
        try checked(result)
        return settable.boolValue ? role : nil
    }

    /// Check the press title without keeping it. The release observation
    /// independently checks ownership and privacy for both windows.
    static func hit(allowed: @escaping () -> Bool, app: AppInfo, window: WindowKey?, at point: CGPoint, ownWindow: NSWindow?,
                    inactive: InactiveRecipient? = nil, allowDrop: Bool = false, allowsTitle: ((String?) -> Bool)? = nil,
                    retryEmpty: Bool = false, press: AXUIElement? = nil, progress: ((RecipientCheck) -> Void)? = nil,
                    buttonReport: ((ButtonCheck) -> Void)? = nil,
                    observedHit: ((String, AXUIElement?) -> Void)? = nil)
        throws -> (element: AXUIElement, window: AXUIElement, allowed: Bool, button: Bool) {
        guard point.x.isFinite, point.y.isFinite else { throw ReadFailure.privacy }
        let reader = AXReader(allowed: allowed, app: app, ownWindow: ownWindow, inactive: inactive, buttonReport: buttonReport)
        let application = AXUIElementCreateApplication(app.pid)
        if let inactive {
            guard inactive.app == app, inactive.current, !allowDrop, window == nil else { throw ReadFailure.privacy }
        } else {
            let focus = try reader.read(application, [kAXFocusedWindowAttribute])
            guard case let .system(expected) = window,
                  try axElement(focus[kAXFocusedWindowAttribute]) == expected, reader.isCurrent else {
                throw ReadFailure.privacy
            }
        }
        var result: AXUIElement?
        guard allowed() else { throw ReadFailure.privacy }
        var status = AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &result)
        guard allowed() else { throw ReadFailure.privacy }
        // The window can become key between endpoints. Repeat only a
        // missing response, never a competing hit or a failed validation.
        // AppKit also returned notImplemented for a single nil hit on
        // an app that had just successfully hit the same point on down.
        if retryEmpty, result == nil, [.noValue, .cannotComplete, .notImplemented, .success].contains(status) {
            guard reader.isCurrent, app.tolerating != nil || CapturePermissions.secureInputState == false,
                  ownWindow != nil || AXIsProcessTrusted() else { throw ReadFailure.privacy }
            progress?(.upRetry)
            guard allowed() else { throw ReadFailure.privacy }
            status = AXUIElementCopyElementAtPosition(application, Float(point.x), Float(point.y), &result)
            guard allowed() else { throw ReadFailure.privacy }
        }
        if status == .cannotComplete { progress?(.upBusy) }
        if status == .noValue || status == .notImplemented || (status == .success && result == nil) { progress?(.upEmpty) }
        try checked(status)
        guard let result else { throw ReadFailure.unavailable }
        progress?(.upAttributes)
        let fields = try reader.read(result, [kAXWindowAttribute, kAXRoleAttribute, kAXSubroleAttribute])
        guard let role = fields[kAXRoleAttribute] as? String,
              let owner = role == kAXWindowRole ? result : try axElement(fields[kAXWindowAttribute]) else {
            throw ReadFailure.privacy
        }
        if inactive != nil {
            progress?(.upMembership)
            let members = try reader.requireRecipientWindow(owner)
            if let press, press != owner {
                // Compare both handles in the same AXWindows response. The
                // caller still rejects either kind of ownership conflict.
                progress?(members.contains(press) ? .bothOwnersListed : .firstOwnerGone)
            }
        } else if window != .system(owner) {
            guard allowDrop, try reader.read(owner, [kAXRoleAttribute])[kAXRoleAttribute] as? String == kAXWindowRole
            else { throw ReadFailure.privacy }
        }
        // Inspect only the fields already returned for the PID-scoped
        // hit. A window can omit AXWindow even when it is its own owner.
        if let observedHit {
            observedHit(role, try? axElement(fields[kAXWindowAttribute]))
        }
        progress?(.upTitle)
        return (result, owner, try allowsTitle?(reader.windowTitle(owner)) ?? true, role == kAXButtonRole)
    }

    struct PointerWindow {
        let number: CGWindowID
        let ownDescriptions: (() -> NSArray?)?
    }

    static func recipientFocus(allowed: @escaping () -> Bool, _ recipient: InactiveRecipient, window: AXUIElement,
                               pointer: PointerWindow? = nil) throws -> AXUIElement? {
        let reader = AXReader(allowed: allowed, app: recipient.app, ownWindow: recipient.ownWindow, inactive: recipient)
        return try reader.recipientFocus(window, pointer: pointer)
    }

    static func activatedWindow(allowed: @escaping () -> Bool, _ recipient: InactiveRecipient) throws -> AXUIElement? {
        let reader = AXReader(allowed: allowed, app: recipient.app, ownWindow: recipient.ownWindow, inactive: recipient)
        let fields = try reader.read(AXUIElementCreateApplication(recipient.app.pid),
                                     [kAXFrontmostAttribute, kAXFocusedWindowAttribute])
        guard let flag = fields[kAXFrontmostAttribute], CFGetTypeID(flag) == CFBooleanGetTypeID(),
              flag as? Bool == true else { return nil }
        return try axElement(fields[kAXFocusedWindowAttribute])
    }

    /// A click owns its hit independently of focus. Commands additionally
    /// require current AX activation and focus in this exact window.
    static func recipientObservation(allowed: @escaping () -> Bool, window: AXUIElement, hit: AXUIElement?, recipient: InactiveRecipient,
                              ownBatch: (([String], [AnyObject]) -> [AnyObject])?,
                              ownRenderer: ((AXUIElement) -> (pid_t, Bool)?)?,
                              secure: Bool = false, directed: Bool = false, pointer: PointerWindow? = nil,
                              otherHit: AXUIElement? = nil, point: CGPoint? = nil,
                              checkedFocus: ((AXUIElement?) -> Void)? = nil,
                              separateFocus: (() -> Void)? = nil,
                              newReceiver: ((AXUIElement) -> Void)? = nil,
                              buttonReport: ((ButtonCheck) -> Void)? = nil,
                              report: @escaping (WindowCheck) -> Void = { _ in },
                              step: ((RecipientCheck) -> Void)? = nil) throws -> Observation<Self> {
        guard recipient.current else { throw ReadFailure.privacy }
        var reader = AXReader(allowed: allowed, app: recipient.app, ownWindow: recipient.ownWindow, ownBatch: ownBatch,
                              ownRenderer: ownRenderer, inactive: recipient, stage: step)
        let hitWindow = window
        var pointerOnly = false
        func readFocus() throws -> (AXUIElement, AXUIElement?) {
            var receiver = hitWindow
            let focus = try reader.recipientFocus(hitWindow, allowMissing: hit != nil, directed: directed && hit != nil,
                                                  pointer: pointer, otherHit: otherHit, point: point, separateFocus: {
                pointerOnly = true
                separateFocus?()
            }, eventWindow: { receiver = $0 }, report: report)
            return (receiver, focus)
        }
        let (window, focus) = try readFocus()
        let redirected = window != hitWindow || otherHit != nil
        guard !redirected || (directed && hit != nil && focus != nil) else { throw ReadFailure.privacy }
        // A position hit in a different window is never a target in the
        // receiving window. Do not manufacture a target from keyboard focus.
        var target = redirected ? nil : (hit ?? focus)
        guard redirected || target != nil else { throw ReadFailure.privacy }
        func validate() throws {
            guard let element = hit ?? target, element != hitWindow else { return }
            step?(.vetoTarget)
            let info = try reader.read(element, [kAXWindowAttribute, kAXRoleAttribute, kAXSubroleAttribute])
            guard try axElement(info[kAXWindowAttribute]) == hitWindow else { throw ReadFailure.privacy }
        }
        try validate()
        let title = try reader.windowTitle(window)
        // During activation the app may initially expose only a window.
        // Accept a more specific target only from two actual AX hits in
        // the receiver at the same point. Never infer one from its label,
        // a child rectangle alone, or the focused control.
        if directed, let point, target == nil || target == window {
            var stage = ButtonCheck.buttonLookup
            func buttonHit(_ pass: ButtonCheck) throws -> (AXUIElement, CGRect)? {
                buttonReport?(pass)
                stage = .buttonLookup
                let result = try Self.hit(allowed: allowed, app: recipient.app, window: nil, at: point,
                                          ownWindow: recipient.ownWindow, inactive: recipient, progress: {
                    switch $0 {
                    case .upEmpty: stage = .buttonEmpty
                    case .upBusy: stage = .buttonBusy
                    case .upAttributes: stage = .buttonAttributes
                    case .upMembership: stage = .buttonMembership
                    default: break
                    }
                }, buttonReport: buttonReport, observedHit: { role, owner in
                    switch role {
                    case kAXButtonRole: buttonReport?(.hitRoleButton)
                    case kAXWindowRole: buttonReport?(.hitRoleWindow)
                    case kAXGroupRole: buttonReport?(.hitRoleGroup)
                    case kAXToolbarRole: buttonReport?(.hitRoleToolbar)
                    case kAXStaticTextRole: buttonReport?(.hitRoleStaticText)
                    default: buttonReport?(.hitRoleOther)
                    }
                    buttonReport?(role == kAXButtonRole ? .hitButton : .hitNonButton)
                    guard let owner else { buttonReport?(.hitAXMissing); return }
                    switch (owner == window, owner == hitWindow) {
                    case (true, true): buttonReport?(.hitAXBoth)
                    case (true, false): buttonReport?(.hitAXReceiver)
                    case (false, true): buttonReport?(.hitAXPress)
                    case (false, false): buttonReport?(.hitAXNeither)
                    }
                })
                guard result.window == window else { buttonReport?(.buttonOtherWindow); return nil }
                guard result.button else {
                    buttonReport?(result.element == window ? .buttonWindow : .buttonOtherRole)
                    return nil
                }
                stage = .buttonGeometry
                var geometry = reader
                geometry.buttonReport = buttonReport
                guard let bounds = try geometry.bounds(of: result.element) else { buttonReport?(.buttonBoundsMissing); return nil }
                guard bounds.contains(point) else { buttonReport?(.buttonOutside); return nil }
                return (result.element, bounds)
            }
            do {
                if let first = try buttonHit(.buttonFirst), let second = try buttonHit(.buttonSecond) {
                    if first == second {
                        target = first.0
                        step?(.receiverButton)
                    } else {
                        if first.0 != second.0 { buttonReport?(.buttonDifferentElement) }
                        if first.1 != second.1 { buttonReport?(.buttonBoundsChanged) }
                    }
                }
            } catch let failure as ReadFailure {
                buttonReport?(stage)
                switch failure {
                case .unavailable, .beyond, .noWindow: buttonReport?(.buttonUnavailable)
                case .privacy: buttonReport?(.buttonPrivacy); throw failure
                case .denied: buttonReport?(.buttonDenied); throw failure
                case .unstable, .changedTitle: buttonReport?(.buttonUnstable); throw failure
                }
            }
        } else if hit != nil {
            buttonReport?(directed ? .buttonKeptTarget : .buttonNotDirected)
        }
        // A verified click authorizes this one recipient window. Only its
        // descendant walk can cross the same structural edge as in focus.
        // The focus of this window says nothing yet about where a password goes.
        if secure { reader.focusUnknown = true }
        var tree = reader
        tree.attachments = WebAttachments()
        return Observation(key: .system(window), title: title, root: Self(key: window, reader: tree, window: window),
                           target: target.map { Self(key: $0, reader: reader, window: window) }, origin: nil,
                           focused: focus.map { Self(key: $0, reader: reader, window: window) },
                           bounds: {
            report(.boundsReceiver)
            return try reader.bounds(of: window)
        }) {
            report(.reviewReceiver)
            if hit != nil { report(.reviewHit) }
            if otherHit != nil { report(.reviewSplit) }
            try validate()
            if let target, target != hit, target != window, directed {
                let fields = try reader.read(target, [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute])
                guard fields[kAXRoleAttribute] as? String == kAXButtonRole else {
                    buttonReport?(.buttonRoleLost); report(.reviewTargetRole); return false
                }
                guard try axElement(fields[kAXWindowAttribute]) == window else {
                    buttonReport?(.buttonOwnerLost); report(.reviewTargetOwner); return false
                }
            }
            try tree.verifyAttachments(in: window)
            let (receiver, current) = try readFocus()
            guard receiver == window else {
                report(receiver == hitWindow ? .reviewNowHit : .reviewNewReceiver)
                // Only an unconfirmed press can learn a receiver here.
                // readFocus already checked both windows and required the
                // event number and focused control to agree on this key.
                if directed, hit != nil, otherHit == nil, !pointerOnly,
                   window == hitWindow, focus == nil, current != nil {
                    newReceiver?(receiver)
                }
                return false
            }
            if !pointerOnly && current != focus {
                // Navigation may move focus within the confirmed receiver
                // during the AX/Quartz bracket. A click has its own target.
                // Commands themselves must still keep their exact focus.
                guard hit != nil, focus == nil || (directed && current != nil) else {
                    step?(.focusLost)
                    report(.reviewFocusLost)
                    return false
                }
                step?(.focusMoved)
            }
            checkedFocus?(current)
            guard try sameText(reader.windowTitle(window), title) else { report(.reviewTitleChanged); return false }
            guard reader.isCurrent else { report(.reviewReaderExpired); return false }
            return true
        }
    }

    func bounds() throws -> CGRect? { try reader.bounds(of: window) }

    static func menuBounds(allowed: @escaping () -> Bool, _ element: AXUIElement, app: AppInfo, window: WindowKey,
                           ownWindow: NSWindow? = nil) throws -> CGRect? {
        guard case let .system(expected) = window else { return nil }
        let reader = AXReader(allowed: allowed, app: app, ownWindow: ownWindow)
        let fields = try reader.read(element, [kAXRoleAttribute, kAXWindowAttribute])
        guard fields[kAXRoleAttribute] as? String == kAXMenuRole else { return nil }
        if let owner = try axElement(fields[kAXWindowAttribute]), owner != expected { return nil }
        return try reader.bounds(of: element)
    }

    private func nodes(_ raw: AnyObject?) throws -> [Self] {
        guard let raw else { return [] }
        guard let array = raw as? [AnyObject] else { throw ReadFailure.unavailable }
        return try array.map {
            guard let child = try axElement($0) else { throw ReadFailure.unavailable }
            return Self(key: child, reader: reader.serving(child), window: window)
        }
    }

    func structure(readEnabled: Bool) throws -> (role: String, subrole: String?, children: [Self], enabled: Bool?) {
        try structure(readEnabled: readEnabled, allowPassword: false)
    }

    func other(_ key: AnyHashable) -> Self? {
        guard let base = key.base as AnyObject?, CFGetTypeID(base) == AXUIElementGetTypeID() else { return nil }
        let element = base as! AXUIElement
        return Self(key: element, reader: reader.serving(element), window: window)
    }
    func above() throws -> (role: String, subrole: String?, parent: Self?) {
        let fields = try reader.read(key, [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute, kAXParentAttribute])
        guard let role = fields[kAXRoleAttribute] as? String else { throw ReadFailure.unavailable }
        if let owner = try axElement(fields[kAXWindowAttribute]), owner != window, !reader.isPart(owner, of: window) { throw ReadFailure.unavailable }
        return (role, fields[kAXSubroleAttribute] as? String, try axElement(fields[kAXParentAttribute]).flatMap { other(AnyHashable($0)) })
    }

    func hiding(role: String) -> Hiding { reader.hiding(key, role: role) }
    func keepHidden() { SecretFields.shared.insert(key) }

    func passwordLabel() throws -> Element {
        let fields = try reader.read(key, [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                                           kAXIdentifierAttribute, kAXPlaceholderValueAttribute], allowPassword: true)
        return detail(fields).0
    }

    func structure(readEnabled: Bool, allowPassword: Bool) throws -> (role: String, subrole: String?, children: [Self], enabled: Bool?) {
        if let bridge = reader.attachments?.groups[key] {
            return (kAXGroupRole, nil, bridge.children.map { Self(key: $0, reader: reader, window: window) }, nil)
        }
        var names = [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute, kAXChildrenAttribute]
        // The structural batch already visits each rendered node, including
        // in metadata mode. Don't add a second AX round trip per control.
        if readEnabled { names.append(kAXEnabledAttribute) }
        let fields = try reader.read(key, names, allowPassword: allowPassword)
        guard let role = fields[kAXRoleAttribute] as? String else { throw ReadFailure.unavailable }
        let owner = try axElement(fields[kAXWindowAttribute])
        if skipsUnreadable, let tree = reader.attachments {
            // Reached by descending from the window, so it is part of what
            // is on screen. Sheets and popovers name themselves as owner.
            if key == window, let owner { tree.parts.insert(owner) }
            if [kAXSheetRole, "AXPopover", kAXDrawerRole].contains(role) { tree.parts.insert(key) }
            if let owner, owner != window, !tree.parts.contains(owner) { throw ReadFailure.unavailable }
            if role == kAXWindowRole && key != window { throw ReadFailure.unavailable }
        } else {
            if let owner, owner != window, !(skipsUnreadable && reader.isPart(owner, of: window)) { throw ReadFailure.privacy }
            if role == kAXWindowRole && key != window { throw ReadFailure.privacy }
        }
        let enabled = fields[kAXEnabledAttribute].flatMap {
            CFGetTypeID($0) == CFBooleanGetTypeID() ? $0 as? Bool : nil
        }
        let children = try nodes(fields[kAXChildrenAttribute])
        if let attachments = reader.attachments, role == kAXGroupRole, owner == window {
            for child in children {
                let pid = try reader.process(child.key).pid
                if pid == reader.app.pid { continue }
                if skipsUnreadable, reader.ownWindow == nil, !WebAttachments.signedRenderer(pid) { continue }
                let nested = try reader.webChildren(child.key, pid: pid, parent: key, window: window)
                attachments.groups[child.key] = (pid, key, nested)
            }
        }
        return (role, fields[kAXSubroleAttribute] as? String, children, enabled)
    }

    func content(includeHelp: Bool) throws -> (Element, String?) {
        let (fields, help, _) = try content(includeHelp: includeHelp, webRole: nil)
        return (fields, help)
    }

    private static let contentKeys = [kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
                                      kAXValueAttribute, kAXIdentifierAttribute, kAXPlaceholderValueAttribute]
    private static let selectionKeys = [kAXSelectedTextRangeAttribute, kAXSelectedChildrenAttribute, kAXSelectedRowsAttribute]

    func textSample(includeHelp: Bool) throws -> TextSample<Self>? {
        var names = Self.contentKeys + Self.selectionKeys + [kAXSelectedTextAttribute]
        if includeHelp { names.append(kAXHelpAttribute) }
        let fields = try reader.placing(key, names)
        let (element, help, _) = detail(fields)
        return TextSample(fields: element, help: help, selection: try selection(fields))
    }

    func content(includeHelp: Bool, webRole: String?) throws -> (Element, String?, URL?) {
        if reader.attachments?.groups[key] != nil { return ([:], nil, nil) }
        var names = Self.contentKeys
        if includeHelp { names.append(kAXHelpAttribute) }
        // Read a link's label and destination together. AXDocument could
        // describe the containing document instead of the destination.
        if webRole != nil { names += [kAXWindowAttribute, kAXURLAttribute] }
        let fields = try reader.placing(key, names)
        if let webRole {
            let owner = try axElement(fields[kAXWindowAttribute])
            guard fields[kAXRoleAttribute] as? String == webRole else { throw ReadFailure.privacy }
            guard owner == window || (skipsUnreadable && (owner.map { reader.isPart($0, of: window) } ?? true)) else {
                throw ReadFailure.privacy
            }
        }
        return detail(fields)
    }

    private func detail(_ fields: [String: AnyObject]) -> (Element, String?, URL?) {
        var result = Element()
        result["title"] = fields[kAXTitleAttribute] as? String
        result["description"] = fields[kAXDescriptionAttribute] as? String
        result["value"] = stringValue(fields[kAXValueAttribute])
        result["identifier"] = fields[kAXIdentifierAttribute] as? String
        result["placeholder"] = fields[kAXPlaceholderValueAttribute] as? String
        return (result, fields[kAXHelpAttribute] as? String, address(fields[kAXURLAttribute]))
    }

    /// Only the selected application's own bar and direct, matching
    /// entry. Never inspect extras, submenus, recent documents or values.
    func hasMenuItem(named name: String) throws -> Bool {
        let app = AXUIElementCreateApplication(reader.app.pid)
        do {
            let field = try reader.read(app, [kAXMenuBarAttribute])
            guard let bar = try axElement(field[kAXMenuBarAttribute]) else { return false }
            let info = try reader.read(bar, [kAXRoleAttribute, kAXSubroleAttribute, kAXChildrenAttribute])
            guard info[kAXRoleAttribute] as? String == kAXMenuBarRole,
                  let entries = info[kAXChildrenAttribute] as? [AXUIElement] else { return false }
            for entry in entries {
                let item = try reader.read(entry, [kAXRoleAttribute, kAXSubroleAttribute, kAXParentAttribute, kAXTitleAttribute])
                if item[kAXRoleAttribute] as? String == kAXMenuBarItemRole,
                   try axElement(item[kAXParentAttribute]) == bar, sameText(item[kAXTitleAttribute] as? String, name) {
                    return true
                }
            }
        } catch ReadFailure.unavailable, ReadFailure.unstable, ReadFailure.beyond {
            // Optional presentation only. The window, its target and the
            // final permission/focus checks are still required.
        }
        return false
    }

    func selection(content: Bool) throws -> (range: NSRange?, text: String?, items: [Self]?) {
        var names = [kAXRoleAttribute, kAXSubroleAttribute] + Self.selectionKeys
        if content { names.append(kAXSelectedTextAttribute) }
        return try selection(reader.read(key, names))
    }

    private func selection(_ fields: [String: AnyObject]) throws -> (range: NSRange?, text: String?, items: [Self]?) {
        var range: NSRange?
        if let value = fields[kAXSelectedTextRangeAttribute], CFGetTypeID(value) == AXValueGetTypeID() {
            var raw = CFRange()
            if AXValueGetValue(value as! AXValue, .cfRange, &raw) {
                range = NSRange(location: raw.location, length: raw.length)
            }
        }
        let items = fields[kAXSelectedChildrenAttribute] ?? fields[kAXSelectedRowsAttribute]
        return (range, fields[kAXSelectedTextAttribute] as? String, try items.map(nodes))
    }

    func tableState() throws -> (visible: [Self], selected: [Self]) {
        let info = try reader.read(key, [kAXVisibleRowsAttribute, kAXSelectedRowsAttribute, kAXSelectedCellsAttribute])
        return try (nodes(info[kAXVisibleRowsAttribute]),
                    nodes(info[kAXSelectedRowsAttribute]) + nodes(info[kAXSelectedCellsAttribute]))
    }

    func rowIndices(for items: [Self]) throws -> [Int]? {
        var indices = [Int](), seen = Set<Int>()
        for item in items {
            let fields = try reader.read(item.key, [kAXIndexAttribute, kAXWindowAttribute])
            guard try axElement(fields[kAXWindowAttribute]) == window,
                  let raw = fields[kAXIndexAttribute], CFGetTypeID(raw) == CFNumberGetTypeID(),
                  !CFNumberIsFloatType((raw as! CFNumber)), let index = raw as? Int, index >= 0, index < NSNotFound,
                  seen.insert(index).inserted, try reader.matchesRow(item.key, at: index, in: key) else { return nil }
            indices.append(index)
        }
        // The table may have reordered its rows during the preceding calls.
        let fields = try reader.read(key, [kAXSelectedRowsAttribute, kAXWindowAttribute])
        guard try axElement(fields[kAXWindowAttribute]) == window,
              try nodes(fields[kAXSelectedRowsAttribute]).map(\.key) == items.map(\.key) else { return nil }
        return indices
    }

    func windowURL() throws -> URL? {
        let fields = try reader.read(key, [kAXURLAttribute, kAXDocumentAttribute])
        return address(fields[kAXURLAttribute] ?? fields[kAXDocumentAttribute])
    }

    func windowIdentifier() throws -> String? {
        do { return try reader.read(key, [kAXIdentifierAttribute])[kAXIdentifierAttribute] as? String }
        catch ReadFailure.unavailable { return nil }
    }

    func windowAddresses() throws -> [(name: String, url: URL?)] {
        let keys = [kAXURLAttribute, kAXDocumentAttribute]
        let fields = try reader.read(key, keys)
        return keys.compactMap { name in fields[name].map { (name, address($0)) } }
    }

    private func address(_ field: AnyObject?) -> URL? { SourceClues.address(field) }

    func webPage(includeAddress: Bool) throws -> WebPage {
        var names = [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute, kAXParentAttribute,
                     kAXTitleAttribute, kAXDescriptionAttribute]
        if includeAddress { names.append(kAXURLAttribute) }
        let fields = try reader.read(key, names)
        guard fields[kAXRoleAttribute] as? String == "AXWebArea",
              try axElement(fields[kAXWindowAttribute]) == window,
              let parent = try axElement(fields[kAXParentAttribute]) else { throw ReadFailure.privacy }
        // A detached page can still answer AXWindow and AXURL. Require
        // live membership, including when reviewing after a content read.
        let owner = try reader.read(parent, [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute, kAXChildrenAttribute])
        guard try parent == window || axElement(owner[kAXWindowAttribute]) == window,
              (owner[kAXChildrenAttribute] as? [AXUIElement])?.contains(key) == true else { throw ReadFailure.unstable }
        return WebPage(title: fields[kAXTitleAttribute] as? String, label: fields[kAXDescriptionAttribute] as? String,
                       location: address(fields[kAXURLAttribute]))
    }
}

private func axElement(_ value: AnyObject?) throws -> AXUIElement? {
    guard let value else { return nil }
    guard CFGetTypeID(value) == AXUIElementGetTypeID() else { throw ReadFailure.unavailable }
    return (value as! AXUIElement)
}

private func checked(_ result: AXError) throws {
    switch result {
    case .success: return
    case .apiDisabled: throw ReadFailure.denied
    case .cannotComplete, .invalidUIElement: throw ReadFailure.unstable
    default: throw ReadFailure.unavailable
    }
}

/// Per observation, reachable only by descending from the validated host
/// window. Never an allow-list for another PID, even within this sample.
private final class WebAttachments {
    var groups: [AXUIElement: (pid: pid_t, parent: AXUIElement, children: [AXUIElement])] = [:]
    /// Sheets and popovers met on the way down, with the window itself.
    var parts = Set<AXUIElement>()

    static func signedRenderer(_ pid: pid_t) -> Bool {
        var code: SecCode?, requirement: SecRequirement?
        let query = [kSecGuestAttributePid as String: pid] as CFDictionary
        let expected = #"anchor apple and identifier "com.apple.WebKit.WebContent""# as CFString
        guard SecCodeCopyGuestWithAttributes(nil, query, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(expected, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }
}

@MainActor
private struct AXReader {
    let allowed: () -> Bool
    let app: AppInfo
    let ownWindow: NSWindow?
    var ownBatch: (([String], [AnyObject]) -> [AnyObject])? = nil
    var ownRenderer: ((AXUIElement) -> (pid_t, Bool)?)? = nil
    var attachments: WebAttachments? = nil
    /// Set where the frame of each control is wanted with its content.
    var placements: Placements? = nil
    var inactive: InactiveRecipient? = nil
    var stage: ((RecipientCheck) -> Void)? = nil
    var buttonReport: ((ButtonCheck) -> Void)? = nil
    var boundary: (window: AXUIElement, valid: () -> Bool)? = nil
    /// The process that draws this part of the application's window.
    var guest: pid_t? = nil
    /// Replaces the foreground check for a panel that never comes to the front.
    var standing: (() -> Bool)? = nil
    private static let passwordContent: Set<String> = [kAXValueAttribute, kAXSelectedTextAttribute,
                                                       kAXSelectedTextRangeAttribute, kAXHelpAttribute]
    // A per-message timeout alone can leave the main run loop waiting on
    // thousands of successful but very slow replies. Bound the whole sample.
    private let started = ContinuousClock.now
    // A window that needs longer is collected in the background instead.
    private var deadline: ContinuousClock.Instant { started + (app.tolerating == nil ? .seconds(2) : .seconds(1)) }
    /// Secure input is on, and which control has the focus is not known.
    var focusUnknown = false
    /// Answers already collected for this window.
    var collected: WindowReading? = nil
    // Reserve one message timeout for the mandatory target and final
    // ownership checks. The original hard deadline still governs every read.
    var nearDeadline: Bool { ContinuousClock.now + .milliseconds(250) >= deadline }

    var isCurrent: Bool {
        allowed() && (boundary?.valid() ?? standing?() ?? inactive?.current ?? app.isCurrent(ownWindow: ownWindow)) && allowed()
    }

    /// The reader for one element. Views of another process are read only
    /// where the configuration follows them.
    func serving(_ element: AXUIElement) -> Self {
        var copy = self, owner: pid_t = 0
        guard ownWindow == nil, AXUIElementGetPid(element, &owner) == .success else { return self }
        copy.guest = owner != app.pid && app.admits(owner) ? owner : nil
        return copy
    }

    /// A sheet or popover hangs below its window.
    func isPart(_ owner: AXUIElement, of window: AXUIElement) -> Bool {
        guard app.tolerating != nil else { return false }
        var node = owner
        for _ in 0..<6 {
            if node == window { return true }
            guard let fields = try? serving(node).read(node, [kAXParentAttribute]),
                  let parent = try? axElement(fields[kAXParentAttribute]) else { return false }
            node = parent
        }
        return false
    }

    /// Whether this control says that it holds a password.
    func isPassword(_ element: AXUIElement?) throws -> Bool {
        guard let element else { return false }
        do {
            let fields = try serving(element).read(element, [kAXRoleAttribute, kAXSubroleAttribute], allowPassword: true)
            return SecretFields.shared.contains(element) || [kAXRoleAttribute, kAXSubroleAttribute].contains { fields[$0] as? String == kAXSecureTextFieldSubrole }
        } catch ReadFailure.unavailable, ReadFailure.unstable { return false }
    }

    private static let lines: Set<String> = [kAXTextFieldRole, kAXComboBoxRole]

    /// Some fields for a password only turn on secure input. A field of one
    /// line that has the focus meanwhile is one. A text of many lines, as in a
    /// terminal, does not show it.
    func sees(_ focus: AXUIElement?, secure: Bool) {
        let role = focus.flatMap { (try? serving($0).read($0, [kAXRoleAttribute, kAXSubroleAttribute], allowPassword: true))?[kAXRoleAttribute] as? String }
        SecretFields.shared.sees(role.map(Self.lines.contains) == true ? focus : nil, secure: secure)
    }

    func hiding(_ element: AXUIElement, role: String) -> Hiding {
        SecretFields.shared.contains(element) ? .yes : focusUnknown && Self.lines.contains(role) ? .perhaps : .no
    }

    /// The focused control, if it is known to be in this window. A focus that
    /// cannot be placed leaves the window without one. A password field or
    /// an excluded application still withholds it.
    func reached(_ focus: AXUIElement?, in window: AXUIElement) throws -> AXUIElement? {
        guard let focus, app.tolerating != nil, ownWindow == nil, focus != window else { return focus }
        do {
            let fields = try serving(focus).read(focus, [kAXWindowAttribute, kAXRoleAttribute, kAXSubroleAttribute])
            guard fields[kAXRoleAttribute] is String else { return nil }
            guard let owner = try axElement(fields[kAXWindowAttribute]), owner != window else { return focus }
            return isPart(owner, of: window) || isPart(window, of: owner) ? focus : nil
        } catch let failure as ReadFailure {
            switch failure {
            case .unavailable, .unstable, .beyond, .noWindow: return nil
            default: throw failure
            }
        }
    }

    /// A press can precede the key-window change. Neither the press nor
    /// the hit test alone authorizes a snapshot or command.
    @discardableResult
    func requireRecipientWindow(_ window: AXUIElement) throws -> [AXUIElement] {
        guard inactive?.app == app, isCurrent else { throw ReadFailure.privacy }
        let info = try read(AXUIElementCreateApplication(app.pid), [kAXWindowsAttribute])
        guard let windows = info[kAXWindowsAttribute] as? [AXUIElement],
              windows.contains(window), try read(window, [kAXRoleAttribute])[kAXRoleAttribute] as? String == kAXWindowRole
        else { throw ReadFailure.privacy }
        return windows
    }

    /// Some AX providers can return a second descriptor for the key
    /// window. A same-sized sibling is not sufficient proof. Require
    /// reverse ownership and the same unique live Quartz number on both
    /// paths, without binding the alternate handle to the replay cache.
    private enum WindowRelation { case same, separate, eventAtKey }

    private func windowRelation(_ key: AXUIElement, window: AXUIElement, listed: [AXUIElement],
                                pointer: SystemNode.PointerWindow, commonPoint: CGPoint? = nil) throws -> WindowRelation {
        guard pointer.number != 0 else { throw ReadFailure.privacy }
        if listed.contains(key) { stage?(.keyListedSeparately) }
        let info = try read(key, [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute, kAXTopLevelUIElementAttribute])
        guard info[kAXRoleAttribute] as? String == kAXWindowRole,
              let hitBounds = try bounds(of: window), let keyBounds = try bounds(of: key)
        else { stage?(.keyNumberUnknown); throw ReadFailure.privacy }
        let descriptions: NSArray?
        if ownWindow != nil {
            descriptions = pointer.ownDescriptions?()
        } else {
            guard let inactive else { throw ReadFailure.privacy }
            descriptions = CGWindowListCopyWindowInfo(inactive.windowOptions, kCGNullWindowID) as NSArray?
        }
        guard let descriptions, try bounds(of: key) == keyBounds, try bounds(of: window) == hitBounds,
              let keyID = matchingWindowNumber(pid: app.pid, bounds: keyBounds, windows: descriptions),
              let hitID = matchingWindowNumber(pid: app.pid, bounds: hitBounds, windows: descriptions)
        else { stage?(.keyNumberUnknown); throw ReadFailure.privacy }
        stage?(keyID == hitID ? .keyNumberSame : .keyNumberDifferent)
        if let commonPoint {
            guard keyBounds.contains(commonPoint), hitBounds.contains(commonPoint) else { throw ReadFailure.privacy }
        }
        if keyID != hitID {
            stage?(pointer.number == hitID ? .pointerOnHit : pointer.number == keyID ? .pointerOnKey : .pointerOnNeither)
            guard listed.contains(key) else { throw ReadFailure.privacy }
            if hitID == pointer.number { return .separate }
            guard keyID == pointer.number, keyBounds.intersects(hitBounds) else { throw ReadFailure.privacy }
            return .eventAtKey
        }
        guard hitID == pointer.number, !listed.contains(key),
              try axElement(info[kAXWindowAttribute]) == window,
              try axElement(info[kAXTopLevelUIElementAttribute]) == window
        else { stage?(.keyOwnerMismatch); throw ReadFailure.privacy }
        guard try sameText(windowTitle(key), windowTitle(window)) else { throw ReadFailure.privacy }
        return .same
    }

    func recipientFocus(_ window: AXUIElement, allowMissing: Bool = false, directed: Bool = false,
                        pointer: SystemNode.PointerWindow? = nil, otherHit: AXUIElement? = nil, point: CGPoint? = nil,
                        separateFocus: (() -> Void)? = nil,
                        eventWindow: ((AXUIElement) -> Void)? = nil,
                        report: (WindowCheck) -> Void = { _ in }) throws -> AXUIElement? {
        stage?(.vetoWindow)
        let listed = try requireRecipientWindow(window)
        let application = AXUIElementCreateApplication(app.pid)
        stage?(.vetoActivation)
        let state = try read(application, [kAXFrontmostAttribute])
        guard let flag = state[kAXFrontmostAttribute], CFGetTypeID(flag) == CFBooleanGetTypeID() else {
            throw ReadFailure.privacy
        }
        // An ordinary inactive click needs no focused control. Avoid
        // querying the focus of an unrelated window in this case.
        guard flag as? Bool == true else {
            report(.reviewInactive)
            if otherHit != nil { throw ReadFailure.privacy }
            return nil
        }
        let fields = try read(application, Self.focusKeys)
        guard let front = fields[kAXFrontmostAttribute], CFGetTypeID(front) == CFBooleanGetTypeID(),
              front as? Bool == true else { throw ReadFailure.privacy }
        stage?(.vetoFocus)
        let key = try axElement(fields[kAXFocusedWindowAttribute])
        let focused = try axElement(fields[kAXFocusedUIElementAttribute])
        report(key == nil ? .reviewNoKey : key == window ? .reviewKeyAtHit : .reviewKeyElsewhere)
        if focused == nil { report(.reviewNoControl) }
        if key == nil { stage?(.missingKey) }
        if let key, key != window { stage?(.otherKey) }
        stage?(focused == nil ? .noFocusElement : (focused == window ? .focusIsWindow : .focusIsControl))
        // A missing key window cannot establish a keyboard target. The
        // directed click has two positive AX hits and must still pass a
        // matching nonzero WindowServer number and point-in-bounds test.
        if otherHit != nil && key == nil { throw ReadFailure.privacy }
        if let key, key != window || otherHit != nil {
            guard let pointer else { throw ReadFailure.privacy }
            let comparison: AXUIElement
            if let otherHit {
                guard directed, point != nil, listed.contains(otherHit),
                      key == window || key == otherHit else { throw ReadFailure.privacy }
                comparison = key == window ? otherHit : window
            } else { comparison = window }
            let relation = try windowRelation(key, window: comparison, listed: listed, pointer: pointer,
                                              commonPoint: otherHit == nil ? nil : point)
            if otherHit != nil && relation != .eventAtKey { throw ReadFailure.privacy }
            switch relation {
            case .eventAtKey:
                // Only a completed, directed press/release can resolve the
                // discrepancy. A command alone cannot jump windows.
                guard directed, allowMissing, let eventWindow, let focused else { throw ReadFailure.privacy }
                stage?(.vetoFocusOwner)
                let info = try read(focused, [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute])
                guard info[kAXRoleAttribute] is String, try focused == key || axElement(info[kAXWindowAttribute]) == key
                else { throw ReadFailure.privacy }
                stage?(.focusOwnerKey)
                eventWindow(key)
                return focused
            case .separate:
                // Two physically distinct windows. Neither the foreign
                // focus nor a later focus change can authorize a held key.
                // A directed click may proceed on its own two hits only.
                guard directed, allowMissing, let separateFocus else { throw ReadFailure.privacy }
                if let focused {
                    let fields = try read(focused, [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute])
                    let owner = try axElement(fields[kAXWindowAttribute])
                    guard fields[kAXRoleAttribute] is String,
                          focused == key || focused == window || owner == key || owner == window else {
                        throw ReadFailure.privacy
                    }
                    stage?(focused == window || owner == window ? .focusOwnerHit : .focusOwnerKey)
                }
                separateFocus()
                return nil
            case .same: stage?(.samePhysicalWindow)
            }
        } else if key == nil && !directed { throw ReadFailure.privacy }
        guard let focus = focused else {
            if allowMissing { return nil }
            throw ReadFailure.privacy
        }
        stage?(.vetoFocusOwner)
        // Only the window itself may be normalized. Focused controls
        // still need their own verified link to the actual hit window.
        if focus == key, key != window { return window }
        let info = try read(focus, [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute])
        guard info[kAXRoleAttribute] is String, try focus == window || axElement(info[kAXWindowAttribute]) == window
        else { throw ReadFailure.privacy }
        return key == nil ? nil : focus
    }

    /// A successfully absent attribute (unsupported or no value) is distinct
    /// from an empty string. Transport errors and malformed values fail closed.
    /// A browser can name a private window in its identifier alone.
    func windowTitle(_ window: AXUIElement) throws -> String? {
        let fields = try read(window, TitlePolicy.isBrowser(app) ? [kAXTitleAttribute, kAXIdentifierAttribute] : [kAXTitleAttribute])
        guard !TitlePolicy.isPrivate(identifier: fields[kAXIdentifierAttribute] as? String, app: app) else {
            Refusals.count &+= 1
            Refusals.places &+= 1
            throw ReadFailure.privacy
        }
        guard let raw = fields[kAXTitleAttribute] else { return nil }
        guard let value = raw as? String else { throw ReadFailure.unavailable }
        return value
    }

    private static let focusKeys = [kAXFocusedWindowAttribute, kAXFocusedUIElementAttribute, kAXFrontmostAttribute]

    func focus() throws -> (AXUIElement?, AXUIElement?) {
        let fields = try read(AXUIElementCreateApplication(app.pid), Self.focusKeys)
        if ownWindow == nil, let frontmost = fields[kAXFrontmostAttribute],
           CFGetTypeID(frontmost) != CFBooleanGetTypeID() || frontmost as? Bool != true { throw ReadFailure.privacy }
        return try (axElement(fields[kAXFocusedWindowAttribute]), axElement(fields[kAXFocusedUIElementAttribute]))
    }

    /// The observed WK anomaly is specific to one application-level batch
    /// slot. A direct read is a candidate only, never a default focus.
    /// Panels of another process answer the same way, below a sheet. Where
    /// they are followed, `reached` decides what the direct answer is worth.
    private func recoverFocus(_ application: AXUIElement, fields: [String: AnyObject]) throws -> AXUIElement? {
        if app.tolerating != nil, ownWindow == nil {
            var raw: CFTypeRef?
            guard allowed(), AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &raw) == .success
            else { return nil }
            return try axElement(raw)
        }
        guard let window = try axElement(fields[kAXFocusedWindowAttribute]),
              let front = fields[kAXFrontmostAttribute], CFGetTypeID(front) == CFBooleanGetTypeID(),
              front as? Bool == (ownWindow == nil), application == AXUIElementCreateApplication(app.pid),
              try read(window, [kAXRoleAttribute])[kAXRoleAttribute] as? String == kAXWindowRole,
              isCurrent, CapturePermissions.secureInputState == false,
              ownWindow != nil || AXIsProcessTrusted() else { throw ReadFailure.privacy }
        var raw: CFTypeRef?
        guard allowed() else { throw ReadFailure.privacy }
        try checked(AXUIElementCopyAttributeValue(application, kAXFocusedUIElementAttribute as CFString, &raw))
        guard allowed() else { throw ReadFailure.privacy }
        guard let focused = try axElement(raw) else { throw ReadFailure.unavailable }
        // read() verifies the PID and rejects secure roles before any value.
        let owner = try read(focused, [kAXWindowAttribute, kAXRoleAttribute, kAXSubroleAttribute])
        guard let role = owner[kAXRoleAttribute] as? String, !role.isEmpty,
              try focused == window || axElement(owner[kAXWindowAttribute]) == window else {
            throw ReadFailure.privacy
        }
        let current = try read(application, [kAXFocusedWindowAttribute, kAXFrontmostAttribute])
        guard let flag = current[kAXFrontmostAttribute], CFGetTypeID(flag) == CFBooleanGetTypeID(),
              flag as? Bool == (ownWindow == nil), isCurrent else { throw ReadFailure.privacy }
        guard try axElement(current[kAXFocusedWindowAttribute]) == window else { throw ReadFailure.unstable }
        return focused
    }

    private static let geometryKeys = [kAXPositionAttribute, kAXSizeAttribute]

    /// A frame that cannot be read leaves only the frame out.
    func placing(_ element: AXUIElement, _ names: [String]) throws -> [String: AnyObject] {
        guard let placements else { return try read(element, names) }
        let fields = try read(element, names + Self.geometryKeys)
        placements.frames[element] = Self.frame(fields)
        return fields
    }

    func bounds(of element: AXUIElement) throws -> CGRect? { Self.frame(try read(element, Self.geometryKeys)) }

    private static func frame(_ fields: [String: AnyObject]) -> CGRect? {
        var point = CGPoint.zero, size = CGSize.zero
        guard let p = fields[kAXPositionAttribute], CFGetTypeID(p) == AXValueGetTypeID(),
              let s = fields[kAXSizeAttribute], CFGetTypeID(s) == AXValueGetTypeID(),
              AXValueGetValue(p as! AXValue, .cgPoint, &point),
              AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }

    func process(_ element: AXUIElement) throws -> (pid: pid_t, simulated: Bool?) {
        var owner: pid_t = 0
        try checked(AXUIElementGetPid(element, &owner))
        if ownWindow != nil, app.pid == getpid(), owner == app.pid, let mock = ownRenderer?(element) {
            return (mock.0, mock.1)
        }
        return (owner, nil)
    }

    private static let bridgeFields = [kAXRoleAttribute, kAXSubroleAttribute, kAXParentAttribute,
                                       kAXWindowAttribute, kAXTopLevelUIElementAttribute, kAXChildrenAttribute]

    /// The host's AXChildren is only one direction of the edge. Verify
    /// the signed renderer, the reverse parent and both host-window links.
    func webChildren(_ group: AXUIElement, pid: pid_t, parent: AXUIElement, window: AXUIElement) throws -> [AXUIElement] {
        let owner = try process(group)
        guard attachments != nil, pid > 0, pid != app.pid, owner.pid == pid,
              owner.simulated ?? (ownWindow == nil && AXIsProcessTrusted() && WebAttachments.signedRenderer(pid))
        else { throw ReadFailure.privacy }
        let fields = try read(group, Self.bridgeFields, renderer: pid)
        guard fields[kAXRoleAttribute] as? String == kAXGroupRole,
              try axElement(fields[kAXParentAttribute]) == parent,
              try axElement(fields[kAXWindowAttribute]) == window,
              try axElement(fields[kAXTopLevelUIElementAttribute]) == window,
              let children = fields[kAXChildrenAttribute] as? [AXUIElement] else { throw ReadFailure.privacy }
        // The next hop must be back in the host. A renderer is never
        // allowed to nominate a second process or a different window.
        for child in children {
            let info = try read(child, [kAXRoleAttribute, kAXSubroleAttribute, kAXParentAttribute, kAXWindowAttribute])
            guard try axElement(info[kAXParentAttribute]) == group,
                  try axElement(info[kAXWindowAttribute]) == window else { throw ReadFailure.privacy }
        }
        return children
    }

    func verifyAttachments(in window: AXUIElement) throws {
        guard let attachments else { return }
        for (group, edge) in attachments.groups {
            let host = try read(edge.parent, [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute, kAXChildrenAttribute])
            guard host[kAXRoleAttribute] as? String == kAXGroupRole,
                  try axElement(host[kAXWindowAttribute]) == window,
                  (host[kAXChildrenAttribute] as? [AXUIElement])?.contains(group) == true,
                  try webChildren(group, pid: edge.pid, parent: edge.parent, window: window) == edge.children
            else { throw ReadFailure.privacy }
        }
    }

    private func prepare(_ element: AXUIElement, renderer: pid_t? = nil) throws {
        guard ContinuousClock.now < deadline else {
            if app.tolerating != nil { SlowReads.expired = true }
            throw ReadFailure.unavailable
        }
        guard isCurrent else { throw ReadFailure.privacy }
        guard app.tolerating != nil || CapturePermissions.secureInputState == false else {
            buttonReport?(.buttonSecure)
            throw ReadFailure.privacy
        }
        guard try process(element).pid == (renderer ?? guest ?? app.pid) else {
            buttonReport?(.buttonProcess)
            stage?(.vetoProcess)
            throw ReadFailure.privacy
        }
        guard allowed() else { throw ReadFailure.privacy }
        try checked(AXUIElementSetMessagingTimeout(element, 0.25))
    }

    /// Query just the selected slot. Do not fetch other rows' data or
    /// substitute the position among visible children for AXIndex.
    func matchesRow(_ row: AXUIElement, at index: Int, in table: AXUIElement) throws -> Bool {
        guard boundary == nil else { throw ReadFailure.privacy }
        try prepare(table)
        var result: CFArray?
        guard allowed() else { throw ReadFailure.privacy }
        let status = AXUIElementCopyAttributeValues(table, kAXRowsAttribute as CFString, index, 1, &result)
        guard allowed() else { throw ReadFailure.privacy }
        if status == .noValue || status == .attributeUnsupported { return false }
        try checked(status)
        guard let values = result as? [AnyObject], values.count == 1 else { return false }
        return try axElement(values[0]) == row
    }

    /// Geometry alone is optional. Only the attribute query can fail soft,
    /// never preparation, revoked access, a stale handle or a structural read.
    func read(_ element: AXUIElement, _ names: [String], renderer: pid_t? = nil,
              allowPassword: Bool = false) throws -> [String: AnyObject] {
        guard !allowPassword || !names.contains(where: Self.passwordContent.contains) else { throw ReadFailure.privacy }
        guard renderer == nil || names == Self.bridgeFields else { throw ReadFailure.privacy }
        if let boundary {
            // Explicitly exclude values, selected text, descriptions and URLs,
            // even if a caller accidentally asks for a content snapshot.
            for name in names {
                switch name {
                case kAXTitleAttribute, kAXIdentifierAttribute: guard element == boundary.window else { throw ReadFailure.privacy }
                // Added on a bridged structural walk.
                // A boundary never calls webPage() to read a page header.
                case kAXTopLevelUIElementAttribute:
                    guard attachments != nil else { throw ReadFailure.privacy }
                case kAXParentAttribute, kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute, kAXEnabledAttribute,
                     kAXChildrenAttribute, kAXSelectedTextRangeAttribute, kAXSelectedChildrenAttribute,
                     kAXSelectedRowsAttribute: break
                default: throw ReadFailure.privacy
                }
            }
        }
        try prepare(element, renderer: renderer)
        func missingGeometry(_ error: AXError?) -> Bool {
            names == Self.geometryKeys && error != .success && error != .apiDisabled && error != .invalidUIElement
        }
        var raw: CFArray?
        guard allowed() else { throw ReadFailure.privacy }
        let status: AXError
        if let answer = collected?.answer(element, names) {
            status = answer.status
            raw = answer.values as CFArray
        } else if let collected, !collected.complete, !collected.contains(element) {
            throw ReadFailure.beyond
        } else { status = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &raw) }
        guard allowed() else { throw ReadFailure.privacy }
        if missingGeometry(status) { return [:] }
        try checked(status)
        guard var values = raw as? [AnyObject], values.count == names.count else {
            throw ReadFailure.unavailable
        }
        if let ownBatch, ownWindow != nil, app.pid == getpid() {
            values = ownBatch(names, values)
            guard allowed() else { throw ReadFailure.privacy }
            guard values.count == names.count else { throw ReadFailure.unavailable }
        }
        var fields = [String: AnyObject]()
        var retryFocus = false, unknownKind = false
        for (name, value) in zip(names, values) {
            if value is NSNull { continue }
            if CFGetTypeID(value) == AXValueGetTypeID() {
                let wrapped = value as! AXValue
                if AXValueGetType(wrapped) == .axError {
                    var rawCode: Int32 = 0
                    guard AXValueGetValue(wrapped, .axError, &rawCode) else { throw ReadFailure.unavailable }
                    if rawCode == -25238, name == kAXFocusedUIElementAttribute, names == Self.focusKeys {
                        retryFocus = true
                        continue
                    }
                    let error = AXError(rawValue: rawCode)
                    // Still examine the other slot, which may signal revocation.
                    if missingGeometry(error) || (names != Self.geometryKeys && Self.geometryKeys.contains(name) && error != .apiDisabled) { continue }
                    guard let code = error, code != .success else { throw ReadFailure.unavailable }
                    if code == .noValue || code == .attributeUnsupported { continue }
                    // AppKit NSTextView can return .failure for these absent
                    // annotations even while delivering a valid role and value.
                    if code == .failure && (name == kAXDescriptionAttribute || name == kAXIdentifierAttribute) {
                        continue
                    }
                    if app.tolerating != nil, ![.apiDisabled, .invalidUIElement, .cannotComplete].contains(code) {
                        if name == kAXSubroleAttribute { unknownKind = true }
                        continue
                    }
                    try checked(code)
                    continue
                }
            }
            if (name == kAXRoleAttribute || name == kAXSubroleAttribute),
               value as? String == kAXSecureTextFieldSubrole, !allowPassword {
                Refusals.count &+= 1
                stage?(.vetoSecure)
                buttonReport?(.buttonSecure)
                throw ReadFailure.privacy
            }
            fields[name] = value
        }
        // Without a subrole, a text field might hold a password.
        if unknownKind {
            let role = fields[kAXRoleAttribute] as? String
            guard let role, ![kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXUnknownRole].contains(role) else {
                throw ReadFailure.unavailable
            }
        }
        if retryFocus { fields[kAXFocusedUIElementAttribute] = try recoverFocus(element, fields: fields) }
        return fields
    }
}

/// For `--check-window`. How long a full reading takes and which rule ends
/// it. Returns no title, value or other recorded text.
@MainActor
package func readingCheck(pid: pid_t, bundle: String, configuration: CaptureConfiguration) -> String {
    var app = AppInfo(bundle: bundle, name: bundle, pid: pid, in: configuration)
    app.surface = true
    var value: CFTypeRef?
    AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as CFString, &value)
    guard let window = try? axElement(value) else { return "no focused window" }
    let start = ContinuousClock.now
    var step = "window"
    do {
        let input = try SystemNode.surface(allowed: { true }, app: app, window: window)
        step = "tree"
        let frame = try input.snapshot(labelsPasswordFields: true, untitledPages: true, content: true, scope: .tree)
        step = "final check"
        return "rows \(frame.rows.count) current \(try input.stillCurrent()) after \(ContinuousClock.now - start)"
    } catch {
        if SlowReads.take() { return "slow, the recorder reads it in the background" }
        return "\(step) failed: \(error is ReadFailure ? "\(error)".prefix(12) : "other") after \(ContinuousClock.now - start)"
    }
}
