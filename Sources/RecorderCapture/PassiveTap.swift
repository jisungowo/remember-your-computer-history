import CoreGraphics
import Foundation
import struct os.OSAllocatedUnfairLock

/// Each event port carries an opaque number, never a pointer to an object.
/// Allocate it before creating the port, then publish a complete handler
/// before adding the source to its run loop. A stale number never works again.
struct TapRegistry<Handler: Sendable>: Sendable {
    private struct State: Sendable {
        var last: UInt = 0
        var handlers: [UInt: Handler] = [:]
    }
    private let state = OSAllocatedUnfairLock(initialState: State())

    func reserve() -> UInt? {
        state.withLock {
            guard $0.last < .max else { return nil }
            $0.last += 1
            return $0.last
        }
    }

    func publish(_ handler: Handler, for id: UInt) {
        state.withLock { $0.handlers[id] = handler }
    }

    func handler(_ id: UInt) -> Handler? {
        state.withLock { $0.handlers[id] }
    }

    /// Release captured objects outside the lock, including during reentry.
    func remove(_ id: UInt) -> Bool {
        let old = state.withLock { $0.handlers.removeValue(forKey: id) }
        return old != nil
    }
}

/// Delivery belongs to the main actor. A deinitializer may remove a
/// callback from a different thread.
package final class PassiveTapCallback: Sendable {
    private typealias Receiver = @MainActor @Sendable (CGEventType, CGEvent) -> Void
    private static let callbacks = TapRegistry<Receiver>()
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
