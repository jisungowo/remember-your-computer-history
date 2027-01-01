import CoreGraphics
import Foundation

/// Delivery belongs to the main actor. A deinitializer may remove a
/// callback from a different thread.
package final class PassiveTapCallback: Sendable {
    private typealias Receiver = @MainActor @Sendable (CGEventType, CGEvent) -> Void
    private static let callbacks = CallbackRegistry<Receiver>()
    private let id: UInt
    package var context: UnsafeMutableRawPointer { UnsafeMutableRawPointer(bitPattern: id)! }

    @MainActor
    package init?(_ receive: @escaping @MainActor @Sendable (CGEventType, CGEvent) -> Void) {
        guard let next = Self.callbacks.reserve() else { return nil }
        id = next
        Self.callbacks.publish(receive, for: next)
    }

    @MainActor
    package static func deliver(_ type: CGEventType, _ event: CGEvent, context: UnsafeMutableRawPointer?) {
        guard let context else { return }
        // Retain the callback across the call. A receiver may synchronously
        // unregister itself or install its successor while handling this event.
        let receiver = callbacks.handler(UInt(bitPattern: context))
        receiver?(type, event)
    }

    @discardableResult
    package func invalidate() -> Bool {
        Self.callbacks.remove(id)
    }

    deinit { invalidate() }
}

/// One main-run-loop port per enabled source. Never fall back to a
/// session-wide subscription or change an event.
@MainActor
enum PassiveTap {
    static func install(pid: pid_t, mask: CGEventMask,
                        receive: @escaping @MainActor @Sendable (CGEventType, CGEvent) -> Void) -> (() -> Void)? {
        guard pid > 0, let callback = PassiveTapCallback(receive) else { return nil }
        guard let port = CGEvent.tapCreateForPid(pid: pid, place: .tailAppendEventTap, options: .listenOnly,
                                                eventsOfInterest: mask, callback: { _, type, event, context in
            MainActor.assumeIsolated {
                PassiveTapCallback.deliver(type, event, context: context)
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: callback.context) else { return nil }
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            callback.invalidate()
            CFMachPortInvalidate(port)
            return nil
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return {
            guard callback.invalidate() else { return }
            CFRunLoopSourceInvalidate(source)
            CFMachPortInvalidate(port)
        }
    }
}
