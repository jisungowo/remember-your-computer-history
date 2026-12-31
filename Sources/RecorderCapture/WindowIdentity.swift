import AppKit
import ApplicationServices

/// Closed vocabulary for the mouse summary. No AX data or identifiers.
package enum WindowCheck: String, CaseIterable {
    case numberInvalidPID, numberAttempt, numberExhausted
    case currentInitial, currentBeforeWait, currentAfterWait, currentAfterProbe
    case boundsFirstNil, boundsSecondNil, boundsUnstable, boundsInvalid, windowsNil
    case matchMissing, matchAmbiguous, matchUnique, matchRefused, expectedMismatch, ownerConflict
    case listAppMismatch, listLocalRecipient, listInactiveExpired, listNotFrontmost
    case listSecureActive, listSecureUnknown, listQuartzNil, listOwnNil, listQuartz, listOwn
    case observerChanged, registrationMissing, registrationPID, generationChanged
    case notCollecting, recipientExpired, inputNotCurrent, notEligible, stateNotRunning, accessibilityLost
    case rootIsHit, rootIsRelease, rootIsKey, boundsOwn, boundsReceiver, boundsUnavailable, boundsOutside
    case reviewTargetRole, reviewTargetOwner, reviewNowHit, reviewNewReceiver, reviewFocusLost
    case reviewTitleChanged, reviewReaderExpired, reviewReceiver, reviewHit, reviewSplit
    case reviewInactive, reviewNoKey, reviewNoControl, reviewKeyAtHit, reviewKeyElsewhere
    case receiverRebuild, receiverChangedAgain, rebuiltVerified
    case foregroundBusy, keyboardDisabled, monitoringLost, activationExpired, routeMissing, routeChanged, routeExpired
}

/// The public AX API has no window-number attribute. Quartz and AX use the
/// same screen points (origin at the top left of the main display).
package func matchingWindowNumber(pid: pid_t, bounds: CGRect, windows: NSArray) -> CGWindowID? {
    if case let .unique(number) = windowMatch(pid: pid, bounds: bounds, windows: windows) { return number }
    return nil
}

private enum WindowMatch {
    case missing, ambiguous, unique(CGWindowID)
}

private func windowMatch(pid: pid_t, bounds: CGRect, windows: NSArray) -> WindowMatch {
    guard pid > 0, bounds.isUsable else { return .missing }
    var match: CGWindowID?
    // Keep the list in Foundation form. Pull only the PID for other owners,
    // without bridging whole dictionaries (which may include window names).
    for case let info as NSDictionary in windows {
        guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
              let raw = info[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: raw as CFDictionary), rect.isUsable,
              abs(rect.minX - bounds.minX) <= 1, abs(rect.minY - bounds.minY) <= 1,
              abs(rect.maxX - bounds.maxX) <= 1, abs(rect.maxY - bounds.maxY) <= 1 else { continue }
        // Equal frames are common for tabs or overlapping windows. Never
        // break ties by z-order, title, or any other content.
        guard match == nil, let id = info[kCGWindowNumber as String] as? CGWindowID,
              id != kCGNullWindowID else { return .ambiguous }
        match = id
    }
    return match.map(WindowMatch.unique) ?? .missing
}

/// Every attempt uses two live AX frames around the same Quartz query.
/// A missing candidate, moving frame or reserved neighbour can settle.
/// Multiple matching windows are terminal, even if one is already known.
@MainActor
private func probeWindow(pid: pid_t, bounds: () throws -> CGRect?, windows: () -> NSArray?,
                         report: (WindowCheck) -> Void = { _ in },
                         available: (CGWindowID) -> Bool) rethrows -> WindowMatch {
    guard let before = try bounds() else { report(.boundsFirstNil); return .missing }
    guard before.isUsable else { report(.boundsInvalid); return .missing }
    guard let list = windows() else { report(.windowsNil); return .missing }
    guard let after = try bounds() else { report(.boundsSecondNil); return .missing }
    guard before == after else { report(.boundsUnstable); return .missing }
    let match = windowMatch(pid: pid, bounds: after, windows: list)
    switch match {
    case .missing: report(.matchMissing)
    case .ambiguous: report(.matchAmbiguous)
    case let .unique(id):
        report(.matchUnique)
        if !available(id) { report(.matchRefused); return .missing }
    }
    return match
}

/// The synchronous path for actions retains the original 48 ms wait budget.
@MainActor
package func stableWindowNumber(pid: pid_t, current: () throws -> Bool, bounds: () throws -> CGRect?,
                                windows: () -> NSArray?, available: (CGWindowID) -> Bool,
                                report: (WindowCheck) -> Void = { _ in },
                                wait: (TimeInterval) -> Void) rethrows -> CGWindowID? {
    guard pid > 0 else { report(.numberInvalidPID); return nil }
    for delay in [0.0, 0.016, 0.032] {
        if delay > 0 {
            guard try current() else { report(.currentBeforeWait); return nil }
            wait(delay)
        }
        guard try current() else { report(delay == 0 ? .currentInitial : .currentAfterWait); return nil }
        report(.numberAttempt)
        switch try probeWindow(pid: pid, bounds: bounds, windows: windows, report: report, available: available) {
        case .ambiguous: return nil
        case .missing: continue
        case .unique(let number):
            guard try current() else { report(.currentAfterProbe); return nil }
            return number
        }
    }
    report(.numberExhausted)
    return nil
}

private extension CGRect {
    var isUsable: Bool {
        size.width > 0 && size.height > 0 && !isInfinite && !isNull &&
            [minX, minY, maxX, maxY].allSatisfy(\.isFinite)
    }
}

@MainActor
final class WindowIdentity {
    private let local = NSMapTable<NSWindow, NSNumber>.weakToStrongObjects()
    private var fallback: [AXUIElement: Int64] = [:]
    private var owners: [CGWindowID: AXUIElement] = [:]
    private let exact: Bool

    init(exact: Bool = false) { self.exact = exact }

    /// The system is asked which window an element is.
    /// The call is not public, so its absence leaves the matching below.
    private static let lookup: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError).self)
    }()

    func exactNumber(_ element: AXUIElement) -> CGWindowID? {
        var id = CGWindowID(0)
        guard exact else { return nil }
        if Self.lookup?(element, &id) == .success, id != kCGNullWindowID { return id }
        return desktopNumber(element)
    }

    /// The desktop is a scroll area of Finder and has no window in the
    /// accessibility tree, but the window server does number it.
    private func desktopNumber(_ element: AXUIElement) -> CGWindowID? {
        var pid: pid_t = 0, role: CFTypeRef?, position: CFTypeRef?, size: CFTypeRef?, frame = CGRect.zero
        guard AXUIElementGetPid(element, &pid) == .success,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.finder",
              AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              role as? String == kAXScrollAreaRole,
              AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              let position, CFGetTypeID(position) == AXValueGetTypeID(), AXValueGetValue(position as! AXValue, .cgPoint, &frame.origin),
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let size, CFGetTypeID(size) == AXValueGetTypeID(), AXValueGetValue(size as! AXValue, .cgSize, &frame.size),
              let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return nil }
        var desktops: [(id: CGWindowID, bounds: CGRect)] = []
        for info in list {
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  info[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.desktopIconWindow)),
                  let id = info[kCGWindowNumber as String] as? CGWindowID, let raw = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw) else { continue }
            desktops.append((id, bounds))
        }
        // One scroll area can span every display. The main one then stands
        // for it.
        return (desktops.first { $0.bounds == frame } ?? desktops.first { $0.bounds.origin == .zero })?.id
    }

    // Above the UInt32 WindowServer range, still exact in a JSON double.
    private func syntheticNumber() -> Int64 {
        .random(in: (1 << 32)...((1 << 53) - 1))
    }

    func number(for window: NSWindow) -> Int64 {
        if window.windowNumber > 0 { return Int64(window.windowNumber) }
        if let cached = local.object(forKey: window) { return cached.int64Value }
        let number = syntheticNumber()
        local.setObject(NSNumber(value: number), forKey: window)
        return number
    }

    private func descriptions(_ app: AppInfo, inactive: InactiveRecipient? = nil,
                              report: (WindowCheck) -> Void = { _ in }) -> NSArray? {
        if let inactive {
            guard inactive.app == app else { report(.listAppMismatch); return nil }
            guard inactive.ownWindow == nil else { report(.listLocalRecipient); return nil }
            guard inactive.current else { report(.listInactiveExpired); return nil }
        } else if !app.isFrontmost { report(.listNotFrontmost); return nil }
        // Which windows there are does not depend on what is typed. Callers
        // that stop during secure input have checked it themselves.
        switch app.tolerating != nil ? false : CapturePermissions.secureInputState {
        case true: report(.listSecureActive); return nil
        case nil: report(.listSecureUnknown); return nil
        case false: break
        }
        let list = CGWindowListCopyWindowInfo(inactive?.windowOptions ?? [.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as NSArray?
        report(list == nil ? .listQuartzNil : .listQuartz)
        return list
    }

    /// A nil result requests another main-loop turn. Ambiguity commits the
    /// fallback immediately. A hidden host supplies only its own descriptions.
    func initialNumber(for element: AXUIElement, app: AppInfo, bounds: () throws -> CGRect?,
                       ownDescriptions: (() -> NSArray?)?, final: Bool) rethrows -> Int64? {
        if ownDescriptions == nil, let id = exactNumber(element) { return Int64(id) }
        let match = try probeWindow(pid: app.pid, bounds: bounds, windows: {
            if let ownDescriptions { return ownDescriptions() }
            return descriptions(app)
        }, available: { owners[$0] == nil || owners[$0] == element })
        switch match {
        case .missing where !final: return nil
        case .missing, .ambiguous: return number(for: element, ownWindow: nil)
        // A later privacy check can still reject the frame. Reserve the
        // number only once the session has written its window event.
        case .unique(let id): return Int64(id)
        }
    }

    /// A drag must match the pointer window independently of event routing.
    /// Never return a fallback or bind a conflicting number to the AX handle.
    func verifiedNumber(for element: AXUIElement, app: AppInfo, expected: CGWindowID? = nil,
                        inactive: InactiveRecipient? = nil, ownDescriptions: (() -> NSArray?)? = nil,
                        report: (WindowCheck) -> Void = { _ in },
                        bounds: () throws -> CGRect?, current: () throws -> Bool,
                        ownerConflict: () -> Void = {}) rethrows -> Int64? {
        if ownDescriptions == nil, let id = exactNumber(element) {
            guard expected == nil || expected == id, try current() else { return nil }
            bind(id, to: element)
            return Int64(id)
        }
        let id = try stableWindowNumber(pid: app.pid, current: current, bounds: bounds,
                                    windows: {
            if let ownDescriptions {
                let list = ownDescriptions()
                report(list == nil ? .listOwnNil : .listOwn)
                return list
            }
            return descriptions(app, inactive: inactive, report: report)
        }, available: {
            guard expected == nil || expected == $0 else { report(.expectedMismatch); return false }
            if let owner = owners[$0], owner != element {
                report(.ownerConflict)
                ownerConflict()
                return false
            }
            return true
        }, report: report, wait: Thread.sleep(forTimeInterval:))
        guard let id else { return nil }
        bind(id, to: element)
        return Int64(id)
    }

    /// A number already published for this window, without another query.
    func known(_ element: AXUIElement) -> Int64? {
        fallback[element] ?? owners.first { $0.value == element }.map { Int64($0.key) }
    }

    func owner(of id: CGWindowID) -> AXUIElement? { owners[id] }

    func bind(_ id: CGWindowID, to element: AXUIElement) {
        guard owners[id] == nil else { return }
        if owners.count >= 128, let old = owners.keys.first { owners[old] = nil }
        owners[id] = element
    }

    /// Off-screen host windows may have no Quartz number. Bind a session
    /// number to the actual AXWindow, including a first hit before focus.
    func number(for element: AXUIElement, ownWindow: NSWindow?) -> Int64 {
        if let cached = fallback[element] { return cached }
        if ownWindow == nil, let id = exactNumber(element) { return Int64(id) }
        let number = ownWindow.map { self.number(for: $0) } ?? syntheticNumber()
        if fallback.count >= 128, let old = fallback.keys.first { fallback[old] = nil }
        fallback[element] = number
        return number
    }
}
