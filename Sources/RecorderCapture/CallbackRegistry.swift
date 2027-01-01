import Foundation
import struct os.OSAllocatedUnfairLock

/// Each native event source carries an opaque number, never a pointer to an object.
/// Allocate it before creating the port, then publish a complete handler
/// before adding the source to its run loop. A stale number never works again.
struct CallbackRegistry<Handler: Sendable>: Sendable {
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
