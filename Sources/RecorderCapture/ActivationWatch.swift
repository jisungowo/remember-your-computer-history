import AppKit
import ApplicationServices

/// A hint, never proof of focus. Only the main run loop can attach an
/// observer or deliver a hint to the session. A slow application must
/// not stall that loop while other applications register.
@MainActor
final class ActivationWatch {
    let recipient: InactiveRecipient
    enum Hint { case active, inactive, initialFocus }
    private let changed: (ActivationWatch, Hint) -> Void
    private let focus: ActivationFocus
    private(set) var sequence: UInt64 = 0
    private let registration: ActivationRegistration
    private var observer: AXObserver?
    private(set) var failed = false
    var ready: Bool { observer != nil }

    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "Activation notifications"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 6
        return queue
    }()

    init(_ recipient: InactiveRecipient, focus: ActivationFocus, beforeAdding: (@Sendable () -> Void)? = nil,
         changed: @escaping (ActivationWatch, Hint) -> Void) {
        self.recipient = recipient
        self.focus = focus
        self.changed = changed
        registration = ActivationRegistration(pid: recipient.app.pid, beforeAdding: beforeAdding)
        registration.listener = self
        Self.queue.addOperation(registration)
    }

    fileprivate func attach(_ port: AXObserver?) {
        guard let port, recipient.current else { failed = true; return }
        observer = port
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(port), .commonModes)
        focus.check(self)
    }

    fileprivate func checkInitialFocus() {
        // The session verifies the recipient after checking permissions.
        guard sequence == 0, ready else { return }
        changed(self, .initialFocus)
    }

    fileprivate func receive(_ port: AXObserver, _ name: CFString) {
        guard observer === port else { return }
        sequence &+= 1
        changed(self, name as String == kAXApplicationDeactivatedNotification ? .inactive : .active)
    }

    deinit {
        registration.cancel()
        if let observer { CFRunLoopSourceInvalidate(AXObserverGetRunLoopSource(observer)) }
    }
}

/// Focus can change before the first subscription takes effect. Check
/// only the PID macOS reports as focused, never poll each application's
/// windows. Concurrent subscriptions share a lookup. Only the original
/// watch can receive the hint, and any actual notification supersedes it.
@MainActor
final class ActivationFocus {
    private struct Pending { weak var watch: ActivationWatch? }
    private var pending: [pid_t: Pending] = [:]
    private(set) var looking = false
    var ownLookup: (@Sendable () -> Bool)?

    func check(_ watch: ActivationWatch) {
        pending[watch.recipient.app.pid] = Pending(watch:watch)
        guard !looking else { return }
        looking = true
        Task {
            defer { looking = false }
            while !pending.isEmpty {
                let batch = pending
                pending = [:]
                guard batch.values.contains(where: { $0.watch != nil }) else { continue }
                let pid: pid_t?
                let own = batch[getpid()]?.watch?.recipient.ownWindow != nil
                if own && ownLookup == nil {
                    // The in-process fixture reports only its own activity.
                    pid = NSApp.isAccessibilityFrontmost() ? getpid() : nil
                } else {
                    let lookup = own ? ownLookup : nil
                    pid = await Task.detached(priority:.userInitiated) { () -> pid_t? in
                        if let lookup { return lookup() ? getpid() : nil }
                        return Self.focusedProcess()
                    }.value
                }
                if let pid { batch[pid]?.watch?.checkInitialFocus() }
            }
        }
    }

    private nonisolated static func focusedProcess() -> pid_t? {
        let system = AXUIElementCreateSystemWide()
        var value: CFTypeRef?, pid: pid_t = 0
        guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID(),
              AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
        return pid
    }
}

/// A single in-flight subscription for one process. No window or AX
/// attribute is read here. The watch owns the context until its source
/// is invalidated. A cancelled registration never joins the run loop.
private final class ActivationRegistration: Operation, @unchecked Sendable {
    @MainActor weak var listener: ActivationWatch?
    private let pid: pid_t
    private let beforeAdding: (@Sendable () -> Void)?

    init(pid: pid_t, beforeAdding: (@Sendable () -> Void)?) {
        self.pid = pid
        self.beforeAdding = beforeAdding
    }

    override func main() {
        guard !isCancelled else { return }
        let port = subscribe()
        guard !isCancelled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isCancelled else { return }
            self.listener?.attach(port)
        }
    }

    private func subscribe() -> AXObserver? {
        var port: AXObserver?
        guard AXObserverCreate(pid, { port, _, name, context in
            guard let context else { return }
            MainActor.assumeIsolated {
                let work = Unmanaged<ActivationRegistration>.fromOpaque(context).takeUnretainedValue()
                work.listener?.receive(port, name)
            }
        }, &port) == .success, let port else { return nil }
        let application = AXUIElementCreateApplication(pid)
        beforeAdding?()
        var subscribed = false
        for name in [kAXApplicationActivatedNotification, kAXFocusedWindowChangedNotification,
                     kAXFocusedUIElementChangedNotification, kAXApplicationDeactivatedNotification] {
            guard !isCancelled else { return nil }
            if AXObserverAddNotification(port, application, name as CFString,
                                         Unmanaged.passUnretained(self).toOpaque()) == .success,
               name != kAXApplicationDeactivatedNotification { subscribed = true }
        }
        return subscribed ? port : nil
    }
}
