import AppKit
import ApplicationServices

/// The PID receiving mouse-up may still be the process that began the
/// drag. The window actually under the release point is a separate fact.
struct DragLanding {
    let number: CGWindowID
    let point: CGPoint
    let recipient: InactiveRecipient?
    let current: @MainActor () -> Bool
}

@MainActor
struct DragRouting {
    let top: (CGPoint) -> CGWindowID?
    let windows: () -> NSArray?
    let recipients: () -> [InactiveRecipient]

    static func frontWindow(at point: CGPoint) -> CGWindowID? {
        guard point.x.isFinite, point.y.isFinite, let primary = NSScreen.screens.first else { return nil }
        // AX/Quartz use the top left of the primary display. AppKit uses
        // its bottom left, including for points on other screens.
        let screen = NSPoint(x: point.x, y: primary.frame.maxY - point.y)
        return CGWindowID(exactly: NSWindow.windowNumber(at: screen, belowWindowWithWindowNumber: 0))
    }

    /// Make the eligible set before resolving a destination. Only compare
    /// owner PIDs until the owner is selected. Never look up the application
    /// or an AX element by an arbitrary window number from the pointer.
    func prepare(source: AppInfo) -> (CGPoint, CGWindowID) -> DragLanding? {
        var peers = [pid_t: InactiveRecipient]()
        for peer in recipients() where peer.current && peer.app.pid != source.pid {
            peers[peer.app.pid] = peer
        }
        var owners = [CGWindowID: pid_t]()
        if let list = windows() {
            for case let row as NSDictionary in list {
                guard let pid = row[kCGWindowOwnerPID as String] as? pid_t,
                      pid == source.pid || peers[pid] != nil,
                      let id = row[kCGWindowNumber as String] as? CGWindowID, id != 0 else { continue }
                owners[id] = owners[id] == nil ? pid : -1
            }
        }
        return { point, number in
            guard number != 0, let owner = owners[number], owner > 0,
                  self.top(point) == number else { return nil }
            let peer = peers[owner]
            guard owner == source.pid || peer?.current == true else { return nil }
            return DragLanding(number: number, point: point, recipient: peer, current: {
                self.top(point) == number && (peer?.current ?? true)
            })
        }
    }
}
