import CoreGraphics
import Foundation

/// CoreGraphics may still deliver a queued message after the port is invalidated.
/// The opaque context is a never-reused identifier. It is never dereferenced.
/// A remover can be released by a deinitializer outside the main actor.
package final class PassiveTapCallback {
    private typealias Receiver = (CGEventType, CGEvent) -> Void
    private static let lock = NSLock()
    private static var last: UInt = 0
    private static var receivers: [UInt: Receiver] = [:]
    private let id: UInt
    package var context: UnsafeMutableRawPointer { UnsafeMutableRawPointer(bitPattern: id)! }

    @MainActor
    package init?(_ receive: @escaping (CGEventType, CGEvent) -> Void) {
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard Self.last < UInt.max else { return nil }
        Self.last += 1
        id = Self.last
        Self.receivers[id] = receive
    }

    @MainActor
    package static func deliver(_ type: CGEventType, _ event: CGEvent, context: UnsafeMutableRawPointer?) {
        guard let context else { return }
        // Retain the callback across the call. A receiver may synchronously
        // unregister itself or install its successor while handling this event.
        let receiver = lock.withLock { receivers[UInt(bitPattern: context)] }
        receiver?(type, event)
    }

    @discardableResult
    package func invalidate() -> Bool {
        // Release captured objects outside the lock, even during reentrancy.
        let old = Self.lock.withLock { Self.receivers.removeValue(forKey: id) }
        return old != nil
    }

    deinit { invalidate() }
}

/// One main-run-loop port per enabled source. Never fall back to a
/// session-wide subscription or change an event.
@MainActor
enum PassiveTap {
    static func install(pid: pid_t, mask: CGEventMask,
                        receive: @escaping (CGEventType, CGEvent) -> Void) -> (() -> Void)? {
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
