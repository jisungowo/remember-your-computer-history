import AppKit
import RecorderCapture
import RecorderStore

/// Spec: capture.md 记录项
/// Mechanism: matching a window with its number.
@MainActor
func observationChecks() throws {
    let rect = CGRect(x: -900, y: 12, width: 812.5, height: 610.5)
    func info(_ number: CGWindowID, _ frame: CGRect, pid: pid_t = 77) -> [String: Any] {
        [kCGWindowNumber as String: NSNumber(value: number),
         kCGWindowOwnerPID as String: NSNumber(value: pid),
         kCGWindowBounds as String: frame.dictionaryRepresentation]
    }
    let candidate = info(37, rect.integral)
    let other = info(42, rect, pid: 78)
    let shifted = info(43, rect.offsetBy(dx: 2, dy: 0))
    func match(_ inputs: [[String: Any]]) -> CGWindowID? {
        matchingWindowNumber(pid: 77, bounds: rect, windows: inputs as NSArray)
    }
    try check("unique WindowServer PID and rounded bounds match across displays",
              match([other, shifted, candidate]) == 37 && match([candidate, other]) == 37)
    try check("absent, invalid and ambiguous window numbers never use title or z-order",
              match([]) == nil && match([other, shifted]) == nil && match([info(0, rect)]) == nil &&
              match([candidate, info(38, rect)]) == nil && match([[:]]) == nil)

    let fixture = Fixture(), sink = Sink(), session = local(sink)
    for _ in 0..<2 {
        try session.start(at: epoch)
        try session.capture(window: fixture.window, at: epoch)
        try session.stop(at: epoch)
    }
    let ids = sink.events.compactMap { event -> Int64? in
        guard case let .int(id) = event.body["window"]?["windowID"] else { return nil }
        return id
    }
    if fixture.window.windowNumber > 0 {
        try check("AppKit supplies its own positive window number",
                  ids == Array(repeating: Int64(fixture.window.windowNumber), count: 2))
    } else {
        try check("unmapped window numbers are session-random and JSON-safe outside UInt32",
                  ids.count == 2 && ids[0] != ids[1] && ids.allSatisfy { (1 << 32)..<(1 << 53) ~= $0 })
    }

    let start = CGPoint(x: 100, y: 100)
    let menu = CGRect(x: 102, y: 105, width: 160, height: 80)
    var left = MouseStroke(button: .left, flags: [], element: "origin", point: start, time: 10)
    try check("the pressed control owns a click even if the release finds another control or none",
              left.released(button: .left, over: "origin", count: 2) == .click("origin", 2) &&
              left.released(button: .right, over: "origin", count: 1) == nil &&
              left.released(button: .left, over: nil, count: 1) == .click("origin", 1) &&
              left.released(button: .left, over: "other", count: 1) == .click("origin", 1) &&
              left.released(button: .left, over: "origin", count: 0) == nil)
    left.dragged(to: CGPoint(x: 105, y: 103))
    try check("mouse jitter and an ordinary left click do not confirm a drag or a context menu",
              left.released(button: .left, over: "origin", count: 1) == .click("origin", 1) &&
              left.menuOpened(bounds: menu, at: 10.1) == nil)
    left.dragged(to: CGPoint(x: 113, y: 160))
    try check("a drag carries the original hit and the actual release hit, never a missing endpoint",
              left.released(button: .left, over: "destination", count: 0) == .drag("origin", "destination") &&
              left.released(button: .left, over: nil, count: 0) == nil)
    var right = MouseStroke(button: .right, flags: [], element: "source", point: start, time: 10)
    let control = MouseStroke(button: .left, flags: [.control], element: "source", point: start, time: 10)
    try check("right and Control-left clicks are context actions, unrelated, stale and future menu evidence is rejected",
              right.released(button: .right, over: "source", count: 1) == .contextMenu("source") &&
              control.released(button: .left, over: "source", count: 1) == .contextMenu("source") &&
              right.menuOpened(bounds: menu, at: 12) == nil && right.menuOpened(bounds: menu, at: 9) == nil &&
              right.menuOpened(bounds: menu.offsetBy(dx: 160, dy: 0), at: 10.1) == nil &&
              right.menuOpened(bounds: .zero, at: 10.1) == nil)
    try check("a nearby AX menu can confirm a right click or Control-click",
              right.menuOpened(bounds: menu, at: 10.1) == .contextMenu("source") &&
              control.menuOpened(bounds: menu, at: 10.2) == .contextMenu("source"))
    right.dragged(to: .zero)
    try check("drag and context menu are mutually exclusive", right.menuOpened(bounds: menu, at: 10.1) == nil)
}
