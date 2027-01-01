import CoreGraphics
import Dispatch
import struct os.OSAllocatedUnfairLock
import RecorderCapture

/// Exercise only the callback registry, with an in-memory event. No port,
/// run-loop source, system event posting or accessibility access is involved.
/// Mechanism: the registry of the callbacks of a port.
@MainActor
func tapLifecycleChecks() throws {
    guard let event = CGEvent(source: nil) else { throw Failed(label: "synthetic event") }
    var count = 0
    var active: PassiveTapCallback?
    active = PassiveTapCallback { _, _ in
        count += 1
        guard let current = active else { return }
        let stale = current.context
        active = nil
        current.invalidate()
        PassiveTapCallback.deliver(.leftMouseUp, event, context: stale)
    }
    guard let stale = active?.context else { throw Failed(label: "register callback") }
    PassiveTapCallback.deliver(.leftMouseDown, event, context: stale)
    try check("a callback can unregister while handling its event", count == 1 && active == nil)
    guard let replacement = PassiveTapCallback({ _, _ in count += 10 }) else {
        throw Failed(label: "replace callback")
    }
    PassiveTapCallback.deliver(.leftMouseUp, event, context: stale)
    PassiveTapCallback.deliver(.leftMouseUp, event, context: nil)
    try check("late and absent contexts never reach a replacement", count == 1 && replacement.context != stale)
    PassiveTapCallback.deliver(.leftMouseDown, event, context: replacement.context)
    try check("a replacement receives only its own event", count == 11)
    try check("teardown is idempotent", replacement.invalidate() && !replacement.invalidate())
    PassiveTapCallback.deliver(.tapDisabledByTimeout, event, context: replacement.context)
    try check("retired callbacks ignore queued disable notifications", count == 11)

    guard let racing = PassiveTapCallback({ _, _ in count += 100 }) else {
        throw Failed(label: "register concurrent teardown")
    }
    let removals = OSAllocatedUnfairLock(initialState: 0)
    DispatchQueue.concurrentPerform(iterations: 32) { _ in
        if racing.invalidate() { removals.withLock { $0 += 1 } }
    }
    PassiveTapCallback.deliver(.leftMouseUp, event, context: racing.context)
    try check("concurrent teardown retires a receiver once", removals.withLock { $0 } == 1 && count == 11)

    final class Lifetime {}
    weak var witness: Lifetime?
    var dropped: PassiveTapCallback?
    do {
        let lifetime = Lifetime()
        witness = lifetime
        dropped = PassiveTapCallback { [lifetime] _, _ in withExtendedLifetime(lifetime) { count += 100 } }
    }
    guard let key = dropped?.context else { throw Failed(label: "temporary registration") }
    try check("registration holds its receiver", witness != nil)
    dropped = nil
    PassiveTapCallback.deliver(.leftMouseUp, event, context: key)
    try check("failed setup or dropped remover releases its receiver", witness == nil && count == 11)
}
