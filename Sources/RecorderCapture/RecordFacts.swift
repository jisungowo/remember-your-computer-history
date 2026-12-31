import CoreGraphics
import Foundation
import RecorderStore

extension JSONValue {
    /// For the files beside the segments, which JSONSerialization writes.
    package var plain: Any {
        switch self {
        case .string(let text): return text
        case .int(let number): return number
        case .double(let number): return number
        case .bool(let flag): return flag
        case .null: return NSNull()
        case .array(let items): return items.map(\.plain)
        case .object(let fields): return fields.mapValues(\.plain)
        }
    }
}

/// When something was observed. The date can jump with the system clock. The
/// tick cannot, so it alone orders the records of a session, whatever route
/// they came by and whenever they were written.
package struct Moment: Comparable, Sendable {
    package let date: Date
    /// Microseconds on the clock that also stamps input events.
    package let tick: Int64

    package init(_ date: Date = Date()) {
        self.date = date
        tick = Int64(DispatchTime.now().uptimeNanoseconds / 1000)
    }
    package static var now: Moment { Moment() }
    package static func < (a: Self, b: Self) -> Bool { a.tick < b.tick }

    private static let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    package static func stamp(_ date: Date) -> String { format.format(date) }
}

/// What the system says about one delivered event. The three numbers are kept
/// as read. Zero is a reading. None of them tells a person from a program.
package struct EventFacts: Equatable, Sendable {
    package let source, state, target: Int64
    /// Nanoseconds, zero if the event carries none.
    package let stamp: UInt64
    package let seen: Moment

    package init(_ event: CGEvent, seen: Moment = .now) {
        source = event.getIntegerValueField(.eventSourceUnixProcessID)
        state = event.getIntegerValueField(.eventSourceStateID)
        target = event.getIntegerValueField(.eventTargetUnixProcessID)
        stamp = event.timestamp
        self.seen = seen
    }

    func sameEmitter(as other: Self) -> Bool { source == other.source && state == other.state }

    var json: JSONValue {
        .object(["sourceProcess": .int(source), "sourceState": .int(state), "targetProcess": .int(target)])
    }
    var tick: Int64 { Int64(stamp / 1000) }
    var occurred: Date { seen.date.addingTimeInterval(Double(tick - seen.tick) / 1_000_000) }
}

/// A part known to be absent from a record, and why. The rest was kept.
package struct MissingPart: Equatable, Sendable {
    package enum Reason: String, Sendable { case off, noPermission, readFailed, overLimit, excluded, unknown }
    package let part: String
    package let reason: Reason
    /// How many of them.
    package var count: Int?
    /// The original length, where it was still known.
    package var length: Int?

    package init(_ part: String, _ reason: Reason, count: Int? = nil, length: Int? = nil) {
        self.part = part
        self.reason = reason
        self.count = count
        self.length = length
    }

    package var json: JSONValue {
        var fields: [String: JSONValue] = ["part": .string(part), "reason": .string(reason.rawValue)]
        fields["count"] = count.map { .int(Int64($0)) }
        fields["length"] = length.map { .int(Int64($0)) }
        return .object(fields)
    }
}

/// The part of a record that does not depend on its kind.
package struct RecordFacts {
    package enum Route: String {
        case mouse, keyboard, accessibility, application, clipboard, system, host, session
    }
    package let route: Route
    package var seen: Moment
    /// The end of something that lasted, such as a drag or a typed run.
    package var until: Moment?
    var events: [EventFacts] = []
    package var missing: [MissingPart] = []
    /// While the interface in this record was being read.
    var screen: ClosedRange<Moment>?

    package init(_ route: Route, _ seen: Moment, until: Moment? = nil) {
        self.route = route
        self.seen = seen
        self.until = until
    }

    /// An action read from the events that made it up, first and last.
    init(_ route: Route, _ events: [EventFacts]) {
        self.init(route, events[0].seen, until: events.count > 1 ? events[events.count - 1].seen : nil)
        self.events = events
    }

    package var fields: [String: JSONValue] {
        func span(_ from: Int64, _ to: Int64?, _ date: Date) -> [String: JSONValue] {
            var result: [String: JSONValue] = ["at": .string(Moment.stamp(date)), "tick": .int(from)]
            if let to, to != from { result["until"] = .int(to) }
            return result
        }
        var observed = span(seen.tick, until?.tick, seen.date)
        observed["route"] = .string(route.rawValue)
        if let screen { observed["screen"] = .array([.int(screen.lowerBound.tick), .int(screen.upperBound.tick)]) }
        var result: [String: JSONValue] = ["observed": .object(observed)]
        if !missing.isEmpty { result["missing"] = .array(missing.map(\.json)) }
        if let first = events.first, let last = events.last {
            if first.stamp != 0 { result["occurred"] = .object(span(first.tick, last.stamp == 0 ? nil : last.tick, first.occurred)) }
            result["input"] = first.json
            // A press and its release can come from different programs.
            if !last.sameEmitter(as: first) || last.target != first.target { result["inputEnd"] = last.json }
        }
        return result
    }
}
