import AppKit
import ApplicationServices
import Foundation

/// Set when a tolerant reading ran out of time, as opposed to failing a rule.
@MainActor
enum SlowReads {
    static var expired = false
    static func take() -> Bool {
        defer { expired = false }
        return expired
    }
}

/// Raw answers of one window, collected away from the main thread because
/// its application needs milliseconds for each control. Finder is one. They
/// are only a cache. Every rule about ownership, passwords, titles and
/// sites is applied to them exactly as to a direct answer.
final class WindowReading: @unchecked Sendable {
    private struct Part {
        var status = AXError.success
        var values = [String: AnyObject]()
    }
    private var parts = [AXUIElement: Part]()
    private(set) var complete = false
    private(set) var duration = Duration.zero

    /// What tells a window, and whether it may be recorded, from another state of it.
    private struct Mark: Equatable {
        private var texts = [String?]()
        init?(_ window: AXUIElement, cancelled: () -> Bool = { false }) {
            guard !cancelled() else { return nil }
            AXUIElementSetMessagingTimeout(window, 0.25)
            for name in [kAXTitleAttribute, kAXIdentifierAttribute, kAXURLAttribute, kAXDocumentAttribute] {
                guard !cancelled() else { return nil }
                var raw: CFTypeRef?
                AXUIElementCopyAttributeValue(window, name as CFString, &raw)
                texts.append(raw as? String ?? (raw as? URL)?.absoluteString)
            }
        }
    }
    private let before: Mark?
    private var after: Mark?
    /// Whether the window is still, or again, what it was from the first answer to the last.
    func isCurrent(_ window: AXUIElement) -> Bool {
        guard let before, let after else { return false }
        return before == after && after == Mark(window)
    }

    private static let header = [kAXRoleAttribute, kAXSubroleAttribute, kAXWindowAttribute, kAXChildrenAttribute,
                                 kAXEnabledAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute,
                                 kAXPlaceholderValueAttribute, kAXPositionAttribute, kAXSizeAttribute]
    /// Containers have no value of their own.
    private static let plain: Set<String> = [kAXGroupRole, kAXScrollAreaRole, kAXSplitGroupRole, kAXListRole, kAXToolbarRole,
                                             kAXRowRole, kAXColumnRole, kAXOutlineRole, kAXTableRole, kAXWindowRole]
    private static let editable: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, kAXUnknownRole]
    private static let limit = 4000, gentleLimit = 20_000
    static let budget = Duration.seconds(15), gentleBudget = Duration.seconds(40)
    /// How long the application was at work for it, without the rests in between.
    private(set) var work = Duration.zero

    /// Reads on the caller's thread until done, cancelled or out of time.
    /// `gently`: a rest after every few milliseconds, several times as long, and
    /// none of it while somebody types. The application stays at hand.
    init(window: AXUIElement, app: AppInfo, gently: Bool = false, cancelled: () -> Bool) {
        let start = ContinuousClock.now
        before = Mark(window, cancelled: cancelled)
        guard before != nil else { return }
        var pending = [window], next = 0, seen: Set<AXUIElement> = [window]
        let limit = gently ? Self.gentleLimit : Self.limit, budget = gently ? Self.gentleBudget : Self.budget
        var lap = ContinuousClock.now, waited = 0
        while next < pending.count {
            guard !cancelled(), next < limit, ContinuousClock.now - start < budget else { break }
            if gently, case let busy = ContinuousClock.now - lap, busy > .milliseconds(3) {
                work += busy
                let micros = Double(busy.components.attoseconds) / 1e12 + Double(busy.components.seconds) * 1e6
                usleep(useconds_t(min(micros * 5, 60_000)))
                while waited < 100, !cancelled(), CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < 0.4 {
                    waited += 1
                    usleep(40_000)
                }
                guard !cancelled() else { return }
                lap = .now
            }
            let element = pending[next]
            next += 1
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == app.pid || app.admits(owner) else { continue }
            AXUIElementSetMessagingTimeout(element, 0.25)
            var part = Part()
            guard !cancelled() else { return }
            ask(element, Self.header, into: &part)
            let role = part.values[kAXRoleAttribute] as? String, subrole = part.values[kAXSubroleAttribute]
            // A password field has no children, value or help here either.
            let secure = role == kAXSecureTextFieldSubrole || subrole as? String == kAXSecureTextFieldSubrole
            let unknown = Self.failed(subrole) && role.map(Self.editable.contains) != false
            if part.status == .success, !secure, !unknown, let role {
                var rest = [kAXHelpAttribute]
                if Self.plain.contains(role) { part.values[kAXValueAttribute] = kCFNull } else { rest.append(kAXValueAttribute) }
                if role == "AXWebArea" || role == "AXLink" { rest += [kAXURLAttribute, kAXParentAttribute] }
                guard !cancelled() else { return }
                if rest != [kAXHelpAttribute] { ask(element, rest, into: &part) }
                for child in part.values[kAXChildrenAttribute] as? [AXUIElement] ?? [] where seen.insert(child).inserted {
                    pending.append(child)
                }
            }
            parts[element] = part
        }
        after = Mark(window, cancelled: cancelled)
        complete = after != nil && next == pending.count
        duration = ContinuousClock.now - start
        work += gently ? ContinuousClock.now - lap : duration
    }

    private func ask(_ element: AXUIElement, _ names: [String], into part: inout Part) {
        var raw: CFArray?
        part.status = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &raw)
        guard part.status == .success else { return }
        guard let values = raw as? [AnyObject], values.count == names.count else { part.status = .failure; return }
        for (name, value) in zip(names, values) { part.values[name] = value }
    }

    private static func failed(_ value: AnyObject?) -> Bool {
        guard let value, CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError else { return false }
        var code: Int32 = 0
        return !AXValueGetValue(value as! AXValue, .axError, &code) ||
            (code != AXError.noValue.rawValue && code != AXError.attributeUnsupported.rawValue)
    }

    /// The collected answer, or nil for a question that was not asked.
    func answer(_ element: AXUIElement, _ names: [String]) -> (status: AXError, values: [AnyObject])? {
        guard let part = parts[element] else { return nil }
        guard part.status == .success else { return (part.status, []) }
        var values = [AnyObject]()
        for name in names {
            // Help is only worth a question where a value was read as well.
            guard let value = part.values[name] ?? (name == kAXHelpAttribute ? kCFNull : nil) else { return nil }
            values.append(value)
        }
        return (.success, values)
    }
    func contains(_ element: AXUIElement) -> Bool { parts[element] != nil }
    /// By subrole, or role where there is none.
    var askedForValue: [String: Bool] {
        var result = [String: Bool]()
        for part in parts.values {
            let name = part.values[kAXSubroleAttribute] as? String ?? part.values[kAXRoleAttribute] as? String ?? "-"
            result[name] = result[name] == true || part.values[kAXValueAttribute] != nil || part.values[kAXHelpAttribute] != nil
        }
        return result
    }
}

/// Windows that could not be read in time, and the one being collected.
@MainActor
final class SlowWindows {
    private var windows: [AXUIElement] = []
    private(set) var current: (window: AXUIElement, reading: WindowReading, until: ContinuousClock.Instant)?
    // Keep delivery on the main actor. Only the cancellation flag and
    // the window being read need to cross to the worker.
    private final class Job {
        let window: AXUIElement, stop: Stop
        let done: @MainActor (WindowReading) -> Void
        init(_ window: AXUIElement, stop: Stop, done: @escaping @MainActor (WindowReading) -> Void) {
            self.window = window
            self.stop = stop
            self.done = done
        }
        deinit { stop.set() }
    }
    private var job: Job?
    private var again = false
    private let queue = DispatchQueue(label: "recorder.window", qos: .utility)

    private final class Stop: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    func mark(_ window: AXUIElement) {
        guard !windows.contains(window) else { return }
        windows.append(window)
        if windows.count > 32 { windows.removeFirst() }
    }

    func contains(_ window: AXUIElement) -> Bool { windows.contains(window) }
    func isCollecting(_ window: AXUIElement) -> Bool { job?.window == window }

    /// Collected a moment ago. Older answers never describe the screen.
    func reading(of window: AXUIElement) -> WindowReading? {
        guard let current, current.window == window, ContinuousClock.now < current.until else { return nil }
        return current.reading
    }

    func cancel() {
        job?.stop.set()
        job = nil
        again = false
        current = nil
    }

    /// One collection at a time. A request during one asks for another, since
    /// the window may have changed behind it.
    func collect(_ window: AXUIElement, app: AppInfo, gently: Bool = false, done: @escaping @MainActor (WindowReading) -> Void) {
        if let job {
            // One that is gentle comes round again by itself.
            if job.window == window { again = !gently; return }
            cancel()
        }
        let stop = Stop()
        job = Job(window, stop: stop, done: done)
        again = false
        nonisolated(unsafe) let target = window
        let read: @Sendable () -> Void = { [weak self] in
            guard !stop.isSet else { return }
            let reading = WindowReading(window: target, app: app, gently: gently) { stop.isSet }
            guard !stop.isSet else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !stop.isSet, let job = self.job, job.stop === stop else { return }
                self.job = nil
                self.current = (target, reading, .now + .seconds(2))
                // An application that answers quickly again is read directly.
                if reading.complete, gently ? reading.work < .milliseconds(40) : reading.duration < .milliseconds(400) { self.windows.removeAll { $0 == target } }
                let repeats = self.again
                job.done(reading)
                // Delivery can cancel collection, move to a new window or
                // finish another job. Never clear or reschedule over it.
                guard self.current?.reading === reading else { return }
                self.current = nil
                if repeats && self.job == nil { self.collect(target, app: app, gently: gently, done: job.done) }
            }
        }
        // Give the application time to draw without occupying the queue.
        if gently { queue.asyncAfter(deadline: .now() + .milliseconds(150), execute: read) }
        else { queue.async(execute: read) }
    }
}

/// For the synthetic checks: which roles of the process's own focused window
/// were asked for a value.
@MainActor
package func collectedValues(bundle: String, configuration: CaptureConfiguration) -> (complete: Bool, roles: [String: Bool])? {
    let app = AppInfo(bundle: bundle, name: bundle, pid: getpid(), in: configuration)
    var raw: CFTypeRef?
    AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXFocusedWindowAttribute as CFString, &raw)
    guard let raw, CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
    let reading = WindowReading(window: raw as! AXUIElement, app: app) { false }
    return (reading.complete, reading.askedForValue)
}
