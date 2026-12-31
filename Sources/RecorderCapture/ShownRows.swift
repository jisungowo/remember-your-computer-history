import AppKit
import ApplicationServices
import RecorderStore

/// Frames read together with the content of each control.
final class Placements {
    var frames: [AXUIElement: CGRect] = [:]
}

/// The controls of one tree that lay in the visible part of their window while
/// it was read, each as a whole. No claim is made about any other.
struct ShownRows {
    private(set) var rows: [Int] = []

    private let displays: [CGRect]
    private var clips: [(depth: Int, area: CGRect?)] = []
    private static let clipping: Set<String> = [kAXWindowRole, kAXScrollAreaRole, "AXWebArea", kAXSheetRole, "AXPopover"]

    init(_ displays: [CGRect]) { self.displays = displays }

    /// Nil if the window is on none of them.
    static func displays(with window: CGWindowID) -> [CGRect]? {
        guard CGDisplayIsAsleep(CGMainDisplayID()) == 0,
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], window) as? [[String: Any]],
              list.first?[kCGWindowIsOnscreen as String] as? Bool == true else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), count: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }

    /// In tree order.
    mutating func visit(_ row: Int, depth: Int, element: Element, frame: CGRect?) {
        while let last = clips.last, last.depth >= depth { clips.removeLast() }
        let outer = clips.last.map(\.area) ?? .some(.infinite)
        let inside = frame.flatMap { frame in outer.map { frame.intersection($0) } }
        if Self.clipping.contains(element["role"] ?? "") { clips.append((depth, inside)) }
        // Hidden parts of a page are often reported one point high.
        guard let frame, let inside, inside.width > 1, inside.height > 1, inside.insetBy(dx: -1, dy: -1).contains(frame),
              displays.contains(where: { $0.insetBy(dx: -1, dy: -1).contains(frame) }),
              Self.fits(element["value"] ?? element["title"] ?? "", in: frame) else { return }
        rows.append(row)
    }

    /// A control can hold far more text than it has room for, as the whole
    /// output of a terminal. The smallest legible text still needs this much.
    private static func fits(_ text: String, in area: CGRect) -> Bool {
        let lines = text.utf8.reduce(1) { $0 + ($1 == 10 ? 1 : 0) }
        return Double(lines) * 8 <= area.height + 8 && Double(text.count) * 24 <= area.width * area.height + 200
    }

    /// For a layout that leaves rows out. `slot` gives the new number.
    func json(_ slot: (Int) -> Int64?) -> JSONValue {
        var runs: [(start: Int64, count: Int64)] = []
        for row in rows.compactMap(slot) {
            if let last = runs.last, last.start + last.count == row { runs[runs.count - 1].count += 1 } else { runs.append((row, 1)) }
        }
        return .object(["rows": .array(runs.map { .array([.int($0.start), .int($0.count)]) })])
    }
}
