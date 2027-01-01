import ApplicationServices
import Foundation

/// Own the native observer and the lifetime of its registration together.
/// Initial subscriptions may be prepared on a worker. Only the main run
/// loop can attach and deliver. Teardown can also happen on a cancelled
/// worker, which never attaches its observer.
final class AXSubscription: @unchecked Sendable {
    typealias Handler = @MainActor @Sendable (AXUIElement, String) -> Void
    private struct Receiver: Sendable {
        let observer: ObjectIdentifier
        let deliver: Handler
    }
    private static let receivers = CallbackRegistry<Receiver>()
    private let observer: AXObserver
    private let id: UInt

    init?(_ pid: pid_t, report: ((String, AXError) -> Void)? = nil) {
        guard let id = Self.receivers.reserve() else { return nil }
        var port: AXObserver?
        let status = AXObserverCreate(pid, { observer, element, name, context in
            guard let context, let target = AXSubscription.receivers.handler(UInt(bitPattern: context)),
                  target.observer == ObjectIdentifier(observer) else { return }
            let name = name as String
            // AX does not annotate its C callback with the run loop we
            // attached below. This borrow stays in this synchronous call.
            nonisolated(unsafe) let notified = element
            MainActor.assumeIsolated { target.deliver(notified, name) }
        }, &port)
        report?("AXObserverCreate", status)
        guard status == .success, let port else { return nil }
        observer = port
        self.id = id
    }

    func add(_ name: String, to application: AXUIElement) -> AXError {
        AXObserverAddNotification(observer, application, name as CFString, UnsafeMutableRawPointer(bitPattern: id))
    }

    @MainActor
    func attach(_ deliver: @escaping Handler) {
        Self.receivers.publish(Receiver(observer: ObjectIdentifier(observer), deliver: deliver), for: id)
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    func invalidate() {
        guard Self.receivers.remove(id) else { return }
        CFRunLoopSourceInvalidate(AXObserverGetRunLoopSource(observer))
    }

    deinit { invalidate() }
}
