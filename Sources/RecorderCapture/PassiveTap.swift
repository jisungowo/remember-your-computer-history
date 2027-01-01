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

/// The press worker and the main run loop have different delivery rules.
/// They share the same lifetime for each installed port. Handles never
/// change after registration, and only the remover that retires the
/// callback ID under its registry lock can invalidate them.
final class TapRegistration: @unchecked Sendable {
    private let source: CFRunLoopSource
    private let port: CFMachPort
    private let retire: @Sendable () -> Bool

    private init(_ source: CFRunLoopSource, _ port: CFMachPort, _ retire: @escaping @Sendable () -> Bool) {
        self.source = source
        self.port = port
        self.retire = retire
    }

    static func attach(_ port: CFMachPort, to loop: CFRunLoop,
                       retire: @escaping @Sendable () -> Bool) -> (@Sendable () -> Void)? {
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            _ = retire()
            CFMachPortInvalidate(port)
            return nil
        }
        let tap = TapRegistration(source, port, retire)
        CFRunLoopAddSource(loop, source, .commonModes)
        return { tap.invalidate() }
    }

    private func invalidate() {
        guard retire() else { return }
        CFRunLoopSourceInvalidate(source)
        CFMachPortInvalidate(port)
    }

    deinit { invalidate() }
}

/// One main-run-loop port per enabled source. Never fall back to a
/// session-wide subscription or change an event.
@MainActor
enum PassiveTap {
    static func install(pid: pid_t, mask: CGEventMask,
                        receive: @escaping @MainActor @Sendable (CGEventType, CGEvent) -> Void) -> (@Sendable () -> Void)? {
        guard pid > 0, let callback = PassiveTapCallback(receive) else { return nil }
        guard let port = CGEvent.tapCreateForPid(pid: pid, place: .tailAppendEventTap, options: .listenOnly,
                                                eventsOfInterest: mask, callback: { _, type, event, context in
            MainActor.assumeIsolated {
                PassiveTapCallback.deliver(type, event, context: context)
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: callback.context) else { return nil }
        return TapRegistration.attach(port, to: CFRunLoopGetMain()) { callback.invalidate() }
    }
}
