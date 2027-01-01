import Foundation

/// Local day offsets, display labels and the actual calendar intervals
/// behind the time strip and statistics use the same day boundary.
enum HistoryDay {
    static let calendar: Calendar = { var c = Calendar(identifier:.gregorian); c.locale = Locale(identifier:"zh_CN"); return c }()
    private static let englishCalendar: Calendar = { var c = Calendar(identifier:.gregorian); c.locale = Locale(identifier:"en_US"); return c }()
    static var base: Date { calendar.startOfDay(for:Date()) }
    static var oldest: Int { offset(Date(timeIntervalSince1970: 0)) }
    static func seconds(_ date: Date) -> Int {
        let c = calendar.dateComponents([.hour,.minute,.second], from:date)
        return (c.hour ?? 0) * 3600 + (c.minute ?? 0) * 60 + (c.second ?? 0)
    }
    static func start(_ d:Int, _ sec:Int, relativeTo today: Date = base) -> Date {
        if sec >= 86400 { return date(d+1, relativeTo:today) }
        let s = max(0,sec)
        return calendar.date(bySettingHour:s/3600,minute:s/60%60,second:s%60,of:date(d, relativeTo:today)) ?? date(d, relativeTo:today)
    }
    static func stamp(_ time:Date) -> String { short(offset(time)) + " " + clock(seconds(time)) }
    static func span(_ a:Date,_ b:Date) -> String {
        clock(seconds(a)) + "–" + (seconds(b)==0 && b > a ? "24:00" : clock(seconds(b)))
    }
    static func date(_ day: Int, relativeTo today: Date = base) -> Date { calendar.date(byAdding: .day, value: day, to: today)! }
    static func offset(_ date: Date, relativeTo today: Date = base) -> Int { calendar.dateComponents([.day], from: today, to: calendar.startOfDay(for: date)).day ?? 0 }
    static func short(_ day: Int, relativeTo today: Date = base) -> String {
        let c = calendar.dateComponents([.month, .day], from: date(day, relativeTo:today))
        if isEnglish { return "\(englishCalendar.shortMonthSymbols[c.month! - 1]) \(c.day!)" }
        return "\(c.month!)月\(c.day!)日"
    }
    static func week(_ day:Int, relativeTo today: Date = base) -> String {
        let i = calendar.component(.weekday, from:date(day, relativeTo:today)) - 1
        return isEnglish ? englishCalendar.shortWeekdaySymbols[i] : "周" + ["日","一","二","三","四","五","六"][i]
    }
    static func name(_ day:Int, relativeTo today: Date = base) -> String {
        day == 0 ? Words.find.today : day == -1 ? Words.sharedUI.yesterday : week(day, relativeTo:today)
    }
    static func full(_ day:Int, relativeTo today: Date = base) -> String {
        let label = name(day, relativeTo:today), date = short(day, relativeTo:today)
        if isEnglish { return "\(label), \(date)" }
        return day >= -1 ? "\(label)　\(date) \(week(day, relativeTo:today))" : "\(date) \(week(day, relativeTo:today))"
    }
    static func clock(_ sec: Int) -> String { String(format: "%02d:%02d", sec / 3600, sec / 60 % 60) }
    static func clocks(_ sec: Int) -> String { clock(sec) + String(format: ":%02d", sec % 60) }
    static func quarters(_ r: Range<Int>) -> String { clock(r.lowerBound * 900) + "–" + clock(r.upperBound * 900) }
    static func brief(_ m: Int) -> String { if isEnglish { return m < 60 ? "\(m)m" : "\(m/60)h" + (m%60 == 0 ? "" : " \(m%60)m") }; return m < 60 ? "\(m) 分" : "\(m / 60) 小时" + (m % 60 > 0 ? " \(m % 60) 分" : "") }
    static func long(_ minutes: Int) -> String { if isEnglish { return brief(minutes) }; return minutes < 60 ? "\(minutes) 分钟" : "\(minutes / 60) 小时" + (minutes % 60 > 0 ? " \(minutes % 60) 分钟" : "") }

    static func clockOrSeconds(_ s: Int) -> String { s % 60 == 0 ? clock(s) : clocks(s) }

    /// The quarter-hour edges are the same across redraws and pages.
    /// Compute wall-clock edges with the calendar, including missing or
    /// repeated hours, instead of stepping forward by 900 seconds.
    struct Grid {
        let edges: [Date]
        let slots: [(span: Range<Date>, label: String)]

        init(date: Date) {
            let dates = (0...96).map { HistoryDay.start(0, $0 * 900, relativeTo:date) }
            edges = dates
            slots = zip(dates, dates.dropFirst()).map { begin, end in
                let span = begin..<max(begin, end)
                return (span, HistoryDay.span(span.lowerBound, span.upperBound))
            }
        }

        func range(from lo: Int, to hi: Int) -> Range<Date> {
            func edge(_ s: Int) -> Date {
                if s.isMultiple(of: 900), edges.indices.contains(s / 900) { return edges[s / 900] }
                return HistoryDay.start(0, s, relativeTo:edges[0])
            }
            let start = edge(lo)
            return start..<max(start, edge(hi))
        }
    }

    @MainActor private static var current: (date: Date, grid: Grid)?
    @MainActor static func grid(_ d: Int, relativeTo today: Date = base) -> Grid {
        let start = date(d, relativeTo:today)
        if let current, current.date == start { return current.grid }
        let grid = Grid(date:start)
        current = (start, grid)
        return grid
    }

    static func statRange(_ d: Int, _ lo: Int, _ hi: Int, relativeTo today: Date = base) -> Range<Date> {
        let begin = start(d, lo, relativeTo:today)
        return begin..<max(begin,start(d, hi, relativeTo:today))
    }
}
