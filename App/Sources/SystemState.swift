import AppKit
import CoreGraphics
import RecorderCapture

/// What the system says about the computer itself, never about the person at
/// it. Four states, each on its own, and unknown where nothing was said.
struct SystemState: Equatable {
    enum Answer: String { case yes, no, unknown }
    /// `userAway`: another account has the screen.
    enum Name: String, CaseIterable { case locked, displayAsleep, asleep, userAway }

    /// The readings the checks replace.
    struct Source {
        var idle: (CGEventSourceStateID, CGEventType) -> Double = { CGEventSource.secondsSinceLastEventType($0, eventType: $1) }
        var session: () -> [String: Any]? = { CGSessionCopyCurrentDictionary() as? [String: Any] }
        var displayAsleep: () -> Bool? = {
            let main = CGMainDisplayID()
            return main == kCGNullDirectDisplay ? nil : CGDisplayIsAsleep(main) != 0
        }
    }

    static let lock = Notification.Name("com.apple.screenIsLocked"), unlock = Notification.Name("com.apple.screenIsUnlocked")
    static let meaning: [Notification.Name: (Name, Bool)] = [
        lock: (.locked, true), unlock: (.locked, false),
        NSWorkspace.screensDidSleepNotification: (.displayAsleep, true), NSWorkspace.screensDidWakeNotification: (.displayAsleep, false),
        NSWorkspace.willSleepNotification: (.asleep, true), NSWorkspace.didWakeNotification: (.asleep, false),
        NSWorkspace.sessionDidResignActiveNotification: (.userAway, true), NSWorkspace.sessionDidBecomeActiveNotification: (.userAway, false)
    ]
    static var notifications: [Notification.Name] { Array(meaning.keys) }

    /// The last announcement of each state in this process.
    private var announced: [Name: Bool] = [:]
    private(set) var answers: [Name: Answer] = Dictionary(uniqueKeysWithValues: Name.allCases.map { ($0, .unknown) })

    mutating func hear(_ notification: Notification.Name) -> Name? {
        guard let (name, on) = Self.meaning[notification] else { return nil }
        announced[name] = on
        answers[name] = on ? .yes : .no
        return name
    }

    /// The lock is only reported while it is on. Its absence proves nothing,
    /// so without an announcement the answer stays unknown.
    mutating func read(_ source: Source) {
        let session = source.session()
        func answer(_ value: Bool?, _ name: Name) -> Answer { (value ?? announced[name]).map { $0 ? .yes : .no } ?? .unknown }
        answers[.locked] = answer(session?["CGSSessionScreenIsLocked"] as? Bool, .locked)
        answers[.userAway] = answer((session?["kCGSSessionOnConsoleKey"] as? Bool).map { !$0 }, .userAway)
        answers[.displayAsleep] = answer(source.displayAsleep(), .displayAsleep)
        // This code runs, so the Mac is awake unless it just said otherwise.
        answers[.asleep] = answer(announced[.asleep] ?? false, .asleep)
    }

    /// In a fixed order, for comparing.
    var summary: String { Name.allCases.map { answers[$0, default: .unknown].rawValue }.joined(separator: " ") }
    var json: [String: String] { Dictionary(uniqueKeysWithValues: answers.map { ($0.key.rawValue, $0.value.rawValue) }) }

    private static let groups: [(String, CGEventSourceStateID)] = [("hid", .hidSystemState), ("session", .combinedSessionState)]
    private static let kinds: [(String, CGEventType)] = [
        ("any", CGEventType(rawValue: ~0)!), ("key", .keyDown), ("click", .leftMouseDown), ("move", .mouseMoved), ("scroll", .scrollWheel)
    ]

    /// Seconds since the last input, by timer group and kind of input. A
    /// reading that failed is null and counted.
    static func idle(_ source: Source) -> (values: [String: Any], failed: Int) {
        var values: [String: Any] = [:], failed = 0
        for (group, state) in groups {
            var row: [String: Any] = [:]
            for (kind, type) in kinds {
                let seconds = source.idle(state, type)
                if seconds.isFinite, seconds >= 0 { row[kind] = (seconds * 1000).rounded() / 1000 } else { row[kind] = NSNull(); failed += 1 }
            }
            values[group] = row
        }
        return (values, failed)
    }
}
