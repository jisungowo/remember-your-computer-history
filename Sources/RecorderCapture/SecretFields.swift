import ApplicationServices
import Foundation

/// Fields that turned out to be for a password only because secure input was on
/// while they had the focus. They do not say so themselves, and go on holding
/// the password after the focus has left, so they count as one from then on.
final class SecretFields: @unchecked Sendable {
    static let shared = SecretFields()
    private let lock = NSLock()
    private var fields: [AXUIElement] = []
    private var free: (element: AXUIElement, since: ContinuousClock.Instant)?

    func contains(_ element: AXUIElement) -> Bool { lock.withLock { fields.contains(element) } }

    /// The control with the focus, one line that does not say it is for a
    /// password. The focus and secure input do not change in the same moment.
    /// So an ordinary field can get here on the way, and is let go once it has
    /// had the focus for a while without secure input.
    func sees(_ focus: AXUIElement?, secure: Bool, now: ContinuousClock.Instant = .now) {
        if secure, let focus { insert(focus) }
        lock.withLock {
            guard !secure, let focus, fields.contains(focus) else { free = nil; return }
            guard let free, free.element == focus else { self.free = (focus, now); return }
            if now - free.since >= .seconds(1) { fields.removeAll { $0 == focus } }
        }
    }

    func insert(_ element: AXUIElement) {
        lock.withLock {
            guard !fields.contains(element) else { return }
            // Without room, the ones that are gone make some.
            if fields.count >= 256 {
                var role: CFTypeRef?
                fields.removeAll { AXUIElementCopyAttributeValue($0, kAXRoleAttribute as CFString, &role) == .invalidUIElement }
            }
            fields.append(element)
        }
    }

    /// For the synthetic checks, which use their controls again.
    func removeAll() { lock.withLock { fields.removeAll() } }
}
