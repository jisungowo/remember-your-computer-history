import AppKit

/// macOS refuses to quit an app that has a sheet or an alert open, without a
/// word. Then an update waits in vain for the version before, a Mac does not
/// shut down, and our own menu does nothing. So whatever is open goes with it.
@MainActor
final class Quit: NSObject {
    private static let shared = Quit()

    static func now() {
        for window in NSApp.windows { window.preventsApplicationTerminationWhenModal = false }
        NSApp.terminate(nil)
    }
    /// Takes the place of what AppKit does when another program, or the system, asks.
    static func listen() {
        NSAppleEventManager.shared().setEventHandler(shared, andSelector: #selector(asked(_:reply:)), forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEQuitApplication))
    }
    @objc private func asked(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        Self.now()
        // Still here, so it was refused.
        reply.setDescriptor(NSAppleEventDescriptor(int32: Int32(userCanceledErr)), forKeyword: AEKeyword(keyErrorNumber))
    }
}
