import CoreGraphics
import CryptoKit
import Foundation

/// What a screen shows, for telling whether another one is the same.
struct Look {
    let screen: SHA256.Digest
    /// The same for two that differ in numbers alone.
    private let shape: SHA256.Digest
    fileprivate let lines: [Int]
    /// In more lines than this it is no clock and no progress. A list or the
    /// output of a command that moves on has other numbers everywhere.
    private static let few = 8

    init(_ frame: Snapshot, screen: SHA256.Digest) {
        self.screen = screen
        let texts = [frame.title ?? ""] + frame.rows
        lines = texts.flatMap { text in
            Array(text.utf8).split(separator: 10, omittingEmptySubsequences: false).map { line in
                var hash = Hasher()
                line.withUnsafeBytes { hash.combine(bytes: $0) }
                return hash.finalize()
            }
        }
        var bare = frame
        bare.title = frame.title.map(Self.withoutNumbers)
        bare.rows = frame.rows.map(Self.withoutNumbers)
        shape = bare.screenDigest
    }

    /// "9:59" and "10:00" are one number each, and so are "980" and "1,024.5".
    static func withoutNumbers(_ text: String) -> String {
        let bytes = Array(text.utf8), digit = { (at: Int) in at < bytes.count && (48...57).contains(bytes[at]) }
        var out = [UInt8](), at = 0
        out.reserveCapacity(bytes.count)
        while at < bytes.count {
            guard digit(at) else { out.append(bytes[at]); at += 1; continue }
            out.append(35)
            while digit(at) || at < bytes.count && [44, 46, 58].contains(bytes[at]) && digit(at + 1) { at += 1 }
        }
        return String(decoding: out, as: UTF8.self)
    }

    func ticksLike(_ other: Look) -> Bool {
        shape == other.shape && lines.count == other.lines.count && zip(lines, other.lines).lazy.filter { $0 != $1 }.prefix(Self.few + 1).count <= Self.few
    }
}

/// What the window in front showed since the user last did something. Part of
/// it can change by itself for hours: go back and forth, or count. A state
/// that is on record is not written again, nor one that differs from it only
/// in a few numbers. Where it ended up is written once something else follows,
/// or once it has been still for a while.
struct Repeats {
    private static let kept = 256, keptLines = 200_000
    /// Longer than a clock takes from one minute to the next. Only the checks
    /// change it.
    @MainActor static var still: Duration = .seconds(120)
    /// The row of each state, the oldest first.
    private var written: [(look: Look, tick: Int64)] = []
    enum End {
        /// The row that shows it.
        case written(tick: Int64)
        case ticked(Snapshot)
    }
    struct Return {
        let app: AppInfo, window: Int64
        let end: End
        /// How many changes were not written, and when the last one was seen.
        let count: Int, seen: Moment
        fileprivate let since: ContinuousClock.Instant
    }
    private(set) var returned: Return?
    /// Readings in a row without anything to write.
    private var quiet = 0

    mutating func wrote(_ look: Look, tick: Int64) {
        written.removeAll { $0.look.screen == look.screen }
        written.append((look, tick))
        var lines = written.reduce(0) { $0 + $1.look.lines.count }
        while written.count > Self.kept || lines > Self.keptLines && written.count > 2 { lines -= written.removeFirst().look.lines.count }
    }
    /// False for a state that is not on record.
    mutating func isBack(at screen: SHA256.Digest, app: AppInfo, window: Int64, seen: Moment) -> Bool {
        guard let row = written.first(where: { $0.look.screen == screen }) else { return false }
        pass(.written(tick: row.tick), app, window, seen)
        return true
    }
    /// False if there is more to it than a few other numbers.
    mutating func ticks(_ frame: Snapshot, look: Look, app: AppInfo, window: Int64, seen: Moment) -> Bool {
        guard written.contains(where: { look.ticksLike($0.look) }) else { return false }
        pass(.ticked(frame), app, window, seen)
        return true
    }
    private mutating func pass(_ end: End, _ app: AppInfo, _ window: Int64, _ seen: Moment) {
        returned = Return(app: app, window: window, end: end, count: (returned?.count ?? 0) + 1, seen: seen, since: .now)
    }
    /// It has stopped, so what it shows is not on its way to something else.
    @MainActor func isStill(now: ContinuousClock.Instant = .now) -> Bool {
        guard let returned, case .ticked = returned.end else { return false }
        return now - returned.since >= Self.still
    }
    mutating func take() -> Return? {
        defer { returned = nil }
        return returned
    }

    /// From here on a state that comes back can be the result of an action.
    mutating func acted() {
        written.removeAll()
        quiet = 0
    }

    /// How long a window can be left alone in which nothing happens: a little
    /// longer each time, up to three seconds.
    mutating func rest(changed: Bool) -> Duration {
        quiet = changed ? 0 : quiet + 1
        return .milliseconds(min(3000, 750 * (1 + quiet / 4)))
    }

    /// Clicks, keys and scrolling in the whole session. A pointer that only moves does nothing.
    static func sinceInput() -> TimeInterval {
        [CGEventType.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel].map {
            CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
        }.min() ?? 0
    }
}
