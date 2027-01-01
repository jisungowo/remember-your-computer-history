import ApplicationServices
import Foundation

/// A hint, never proof of focus. Only the main run loop can attach an
/// observer or deliver a hint to the session. A slow application must
/// not stall that loop while other applications register.
@MainActor
final class ActivationWatch {
    let recipient: InactiveRecipient
    private let changed: (Bool) -> Void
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

    init(_ recipient: InactiveRecipient, beforeAdding: (@Sendable () -> Void)? = nil,
         changed: @escaping (Bool) -> Void) {
        self.recipient = recipient
        self.changed = changed
        registration = ActivationRegistration(pid: recipient.app.pid, beforeAdding: beforeAdding)
        registration.listener = self
        Self.queue.addOperation(registration)
    }

    fileprivate func attach(_ port: AXObserver?) {
        guard let port, recipient.current else { failed = true; return }
        observer = port
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(port), .commonModes)
    }

    fileprivate func receive(_ port: AXObserver, _ name: CFString) {
        guard observer === port else { return }
        changed(name as String != kAXApplicationDeactivatedNotification)
    }

    deinit {
        registration.cancel()
        if let observer { CFRunLoopSourceInvalidate(AXObserverGetRunLoopSource(observer)) }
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
