import Darwin
import Foundation

/// When a pause ends by itself. "For half an hour" counts the time that goes
/// by, whatever happens to the clock of the Mac. "Until three" goes by that
/// clock.
struct PauseEnd: Equatable {
    /// The moment that is shown, and that counts where `tick` does not.
    var date: Date
    /// On a clock that nobody can set, which also goes on during sleep. It begins anew with every start of the Mac.
    var tick: UInt64?

    /// Only the checks put something else here.
    struct Clock {
        var date: () -> Date = { Date() }
        var tick: () -> UInt64 = { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }
        var boot: () -> String = { Stay.boot }
    }

    static func after(_ seconds: TimeInterval, _ clock: Clock = Clock()) -> PauseEnd {
        PauseEnd(date: clock.date().addingTimeInterval(seconds), tick: clock.tick() + UInt64(max(0, seconds) * 1e9))
    }
    static func at(_ date: Date) -> PauseEnd { PauseEnd(date: date) }

    func left(_ clock: Clock = Clock()) -> TimeInterval {
        guard let tick else { return date.timeIntervalSince(clock.date()) }
        return (Double(tick) - Double(clock.tick())) / 1e9
    }
    /// The same end, as the clock says it now.
    func shown(_ clock: Clock = Clock()) -> PauseEnd {
        let now = clock.date().addingTimeInterval(left(clock))
        return tick == nil || abs(now.timeIntervalSince(date)) < 2 ? self : PauseEnd(date: now, tick: tick)
    }

    private static var style: ISO8601DateFormatter {
        let style = ISO8601DateFormatter()
        style.formatOptions.insert(.withFractionalSeconds)
        return style
    }
    /// The first line is the moment that is shown.
    func text(_ clock: Clock = Clock()) -> String {
        Self.style.string(from: date) + "\n" + (tick.map { "\($0) \(clock.boot())\n" } ?? "")
    }
    /// Nil for a pause without an end, and for one that cannot be read.
    init?(_ text: String, _ clock: Clock = Clock()) {
        let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = lines.first, let date = Self.style.date(from: first) else { return nil }
        self.init(date: date)
        let words = lines.dropFirst().first?.split(separator: " ") ?? []
        if words.count == 2, words[1] == clock.boot() { tick = UInt64(words[0]) }
    }
    init(date: Date, tick: UInt64? = nil) { (self.date, self.tick) = (date, tick) }
}
