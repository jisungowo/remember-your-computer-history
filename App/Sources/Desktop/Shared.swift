import Foundation
import AppKit
import SwiftUI

// 界面语言只控制应用文案，正文、记录和写作偏好全部保留。
enum UILanguage: String, CaseIterable {
    case system, chinese, english
    static var systemEnglish: Bool { Locale.preferredLanguages.first?.hasPrefix("zh") == false }
    var english: Bool { self == .system ? Self.systemEnglish : self == .english }
    var label: String {
        switch self {
        case .system: return Words.aiPrefs.systemDefault
        case .chinese: return "简体中文"
        case .english: return "English"
        }
    }
    // 后台解析也可能用到错误文案。
    private static let lock = NSLock()
    private static var choice = UILanguage(rawValue:UserDefaults.standard.string(forKey:"ui.language") ?? "") ?? .system
    static var current: Self {
        get { lock.withLock { choice } }
        set { lock.withLock { choice = newValue } }
    }
}
var isEnglish: Bool { UILanguage.current.english }
func L(_ chinese: String,_ english: String) -> String { isEnglish ? english : chinese }
var interfaceLocale: Locale { isEnglish ? Locale(identifier:"en_US") : Locale(identifier:"zh_CN") }

enum App {
    private static let lock = NSLock()
    private static var names = [String:String]()
    static func name(_ id:String) -> String {
        if id.isEmpty { return Words.sharedUI.unknownSource }
        switch id {
        case "com.apple.UserNotificationCenter", "com.apple.notificationcenterui": return Words.sharedUI.notifications
        case "com.apple.appkit.xpc.openAndSavePanelService": return Words.sharedUI.panels
        case "com.openai.codex": return "Codex"
        case "com.anthropic.claudefordesktop": return "Claude"
        case "com.apple.dock": return Words.sharedUI.dock
        case "com.apple.finder": return Words.sharedUI.finder
        case "com.apple.Spotlight": return Words.sharedUI.spotlight
        case "com.apple.inputmethod.SCIM": return Words.sharedUI.pinyin
        case "now.typeless.desktop": return "Typeless"
        case "com.apple.ActivityMonitor": return Words.sharedUI.monitor
        case "com.apple.Safari": return "Safari"
        case "com.google.Chrome": return "Chrome"
        default: break
        }
        if let n = lock.withLock({names[id]}) { return n }
        if let title = NSRunningApplication.runningApplications(withBundleIdentifier:id).first?.localizedName, !title.isEmpty {
            lock.withLock { names[id] = title }
            return title
        }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier:id)
        let label = url.map { FileManager.default.displayName(atPath:$0.path).replacingOccurrences(of:".app",with:"") } ?? DailyScope.protected[id] ?? (id.contains(".") ? String(id.split(separator:".").last ?? "") : id)
        lock.withLock { names[id] = label }
        return label
    }
    @MainActor static var icons = [String:NSImage]()
    @MainActor static func icon(_ id:String) -> NSImage {
        if let icon = icons[id] { return icon }
        let space = NSWorkspace.shared
        let running = NSRunningApplication.runningApplications(withBundleIdentifier:id).first
        let icon = running?.icon ?? space.urlForApplication(withBundleIdentifier:id).map { space.icon(forFile:$0.path) } ?? space.icon(for:.applicationBundle)
        icons[id] = icon; return icon
    }
}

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
}
func marked(_ value: String, _ term: String) -> Text {
    guard !term.isEmpty else { return Text(verbatim: value) }
    var result = AttributedString()
    var part = value[...]
    while let range = part.range(of: term, options: .caseInsensitive), !range.isEmpty {
        result.append(AttributedString(String(part[..<range.lowerBound])))
        var highlight = AttributedString(String(part[range]))
        highlight.backgroundColor = Color(nsColor: .findHighlightColor)
        highlight.foregroundColor = .black
        result.append(highlight)
        part = part[range.upperBound...]
    }
    result.append(AttributedString(String(part)))
    return Text(result)
}
