import ApplicationServices
import CoreGraphics
import Foundation
import RecorderStore

/// One wheel event. Deltas and phases are kept as delivered.
struct Wheel: Sendable {
    let facts: EventFacts, point: CGPoint
    let x, y, linesX, linesY: Int64
    let phase, momentum: Int64
    let continuous: Bool
    /// `CGScrollPhase` values.
    static let began: Int64 = 1, mayBegin: Int64 = 128
    var starts: Bool { momentum == 0 && [0, Self.began, Self.mayBegin].contains(phase) }

    init(_ event: CGEvent) {
        func field(_ name: CGEventField) -> Int64 { event.getIntegerValueField(name) }
        facts = EventFacts(event)
        point = event.location
        (y, x) = (field(.scrollWheelEventPointDeltaAxis1), field(.scrollWheelEventPointDeltaAxis2))
        (linesY, linesX) = (field(.scrollWheelEventDeltaAxis1), field(.scrollWheelEventDeltaAxis2))
        (phase, momentum) = (field(.scrollWheelEventScrollPhase), field(.scrollWheelEventMomentumPhase))
        continuous = field(.scrollWheelEventIsContinuous) != 0
    }
}

/// Events in a row, from one emitter to one receiver. It says what the wheel
/// did. Whether anything moved shows in the interface alone.
struct ScrollRun: @unchecked Sendable {
    struct Phase { let phase, momentum: Int64; var events = 0, x: Int64 = 0, y: Int64 = 0 }
    private(set) var first: Wheel, last: Wheel
    private(set) var phases: [Phase] = []
    private var linesX: Int64 = 0, linesY: Int64 = 0
    /// Events that could have gone to another window than the one before.
    private(set) var starts = 0

    init(_ wheel: Wheel) {
        (first, last) = (wheel, wheel)
        add(wheel)
    }

    mutating func add(_ wheel: Wheel) {
        last = wheel
        if wheel.starts { starts += 1 }
        linesX += wheel.linesX
        linesY += wheel.linesY
        if phases.last.map({ $0.phase == wheel.phase && $0.momentum == wheel.momentum }) != true {
            phases.append(Phase(phase: wheel.phase, momentum: wheel.momentum))
        }
        phases[phases.count - 1].events += 1
        phases[phases.count - 1].x += wheel.x
        phases[phases.count - 1].y += wheel.y
    }

    /// What a gesture goes on with stays in its window. A new one, or a wheel
    /// that knows none, can go to another once the pointer has moved.
    func continues(with wheel: Wheel) -> Bool {
        guard last.facts.sameEmitter(as: wheel.facts), last.facts.target == wheel.facts.target else { return false }
        return !wheel.starts || wheel.point == last.point
    }
    /// A long scroll is written every few seconds.
    func lasts(until wheel: Wheel) -> Bool { wheel.facts.seen.tick - first.facts.seen.tick < 5_000_000 }

    var facts: RecordFacts { RecordFacts(.mouse, [first.facts, last.facts]) }

    var json: JSONValue {
        let x = phases.reduce(0) { $0 + $1.x }, y = phases.reduce(0) { $0 + $1.y }
        func pair(_ x: Int64, _ y: Int64) -> JSONValue { .object(["x": .int(x), "y": .int(y)]) }
        var fields: [String: JSONValue] = [
            "points": pair(x, y), "lines": pair(linesX, linesY), "continuous": .bool(first.continuous),
            "events": .int(Int64(phases.reduce(0) { $0 + $1.events })),
            "phases": .array(phases.map { .array([$0.phase, $0.momentum, Int64($0.events), $0.x, $0.y].map(JSONValue.int)) })
        ]
        if max(abs(x), abs(y)) > 0 { fields["direction"] = .string(abs(y) >= abs(x) ? (y > 0 ? "up" : "down") : (x > 0 ? "left" : "right")) }
        return .object(fields)
    }
}
