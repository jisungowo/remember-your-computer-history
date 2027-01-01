import Foundation
import AppKit
import SwiftUI
import struct os.OSAllocatedUnfairLock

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
    private static let choice = OSAllocatedUnfairLock(initialState:
        UILanguage(rawValue: UserDefaults.standard.string(forKey: "ui.language") ?? "") ?? .system)
    static var current: Self {
        get { choice.withLock { $0 } }
        set { choice.withLock { $0 = newValue } }
    }
}
var isEnglish: Bool { UILanguage.current.english }
func L(_ chinese: String,_ english: String) -> String { isEnglish ? english : chinese }
var interfaceLocale: Locale { isEnglish ? Locale(identifier:"en_US") : Locale(identifier:"zh_CN") }

enum App {
    private static let names = OSAllocatedUnfairLock(initialState: [String: String]())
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
        if let n = names.withLock({ $0[id] }) { return n }
        if let title = NSRunningApplication.runningApplications(withBundleIdentifier:id).first?.localizedName, !title.isEmpty {
            names.withLock { $0[id] = title }
            return title
        }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier:id)
        let label = url.map { FileManager.default.displayName(atPath:$0.path).replacingOccurrences(of:".app",with:"") } ?? DailyScope.protected[id] ?? (id.contains(".") ? String(id.split(separator:".").last ?? "") : id)
        names.withLock { $0[id] = label }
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

func marked(_ value: String, _ term: String) -> Text {
    guard let highlighted = searchHighlight(value, term) else { return Text(verbatim: value) }
    return Text(highlighted)
}

func searchHighlight(_ value: String, _ term: String) -> AttributedString? {
    guard !term.isEmpty, var run = value.range(of: term, options: .caseInsensitive), !run.isEmpty else {
        return nil
    }
    typealias Style = AttributeScopes.SwiftUIAttributes
    var colors = AttributeContainer()
    colors[Style.BackgroundColorAttribute.self] = Color(nsColor: .findHighlightColor)
    colors[Style.ForegroundColorAttribute.self] = .black
    var result = AttributedString(value[..<run.lowerBound])
    while let next = value[run.upperBound...].range(of: term, options: .caseInsensitive), !next.isEmpty {
        if next.lowerBound == run.upperBound {
            // Adjacent hits need just one colored span.
            run = run.lowerBound..<next.upperBound
        } else {
            result.append(AttributedString(value[run], attributes: colors))
            result.append(AttributedString(value[run.upperBound..<next.lowerBound]))
            run = next
        }
    }
    result.append(AttributedString(value[run], attributes: colors))
    result.append(AttributedString(value[run.upperBound...]))
    return result
}
