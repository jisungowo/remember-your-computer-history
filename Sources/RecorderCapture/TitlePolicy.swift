import Foundation

/// Immutable rules shared by the session and the press reader, which
/// must veto a window title before it asks for any label.
struct TitlePolicy: @unchecked Sendable {
    let exclusions: [NSRegularExpression]
    let browsersOnly: Bool
    /// Names of the mode itself, never the bare word. As Chromium and Firefox
    /// write them, where they add the word in brackets it counts only there.
    private static let markers = [
        "incognito", "inkognito", "инкогнито", "inprivate", "private browsing", "private window", "private mode",
        "隐私浏览", "隱私瀏覽", "隐私窗口", "无痕", "無痕", "隐身", "私密浏览", "私密瀏覽", "私密窗口",
        "私人浏览", "私人瀏覽", "专用浏览", "專用瀏覽", "シークレット", "プライベートブラウズ", "プライベートブラウジング", "プライベートウィンドウ",
        "시크릿", "비공개 브라우징", "사생활 보호 모드", "navegación privada", "navegação privada", "navegação privativa", "(navegação anónima)",
        "(modo anônimo)", "navigation privée", "navigazione anonima", "privates fenster", "privater modus", "(anonym)", "privénavigatie",
        "privat browsing", "privat surfning", "privat nettlesing", "yksityinen selaus", "tryb prywatny", "anonymní prohlížení", "(anonymní režim)",
        "súkromné prehliadanie", "privát böngészés", "navigare privată", "privatno pregledavanje", "(anonimno)", "zasebno brskanje",
        "(anonimni način)", "privātā pārlūkošana", "ιδιωτική περιήγηση", "(ανώνυμη περιήγηση)", "приватный просмотр", "приватний перегляд",
        "(анонімний перегляд)", "поверително сърфиране", "(gizli mod)", "gizli gezinti", "(ẩn danh)", "(samaran)", "(ไม่ระบุตัวตน)"
    ].map(normalizedTitle)

    /// No title could withhold a window of this application, so a key may
    /// be kept although its window was never read.
    func anyTitle(of app: AppInfo) -> Bool { exclusions.isEmpty && browsersOnly && !Self.isBrowser(app) }

    static func isBrowser(_ app: AppInfo) -> Bool {
        let browsers = ["com.apple.safari", "com.google.chrome", "org.chromium.chromium",
                        "org.mozilla.firefox", "com.microsoft.edgemac", "com.brave.browser",
                        "com.operasoftware.opera", "com.vivaldi.vivaldi", "company.thebrowser.browser",
                        "com.duckduckgo.macos.browser", "org.torproject.torbrowser",
                        "company.thebrowser.dia", "com.openai.atlas", "ai.perplexity.comet", "com.kagi.kagimacos",
                        "app.zen-browser.zen"]
        let bundle = app.bundle.lowercased()
        return browsers.contains(where: { bundle.hasPrefix($0) })
    }

    /// Arc says that a window is private only in the identifier of the window,
    /// as in `bigIncognitoBrowserWindow-…`.
    static func isPrivate(identifier: String?, app: AppInfo) -> Bool {
        guard let identifier = identifier?.lowercased(), isBrowser(app) else { return false }
        return identifier.contains("incognito") || identifier.contains("private")
    }

    func isPrivate(_ value: String?, app: AppInfo) -> Bool {
        // Only verified absence reaches here as nil. AX failures have
        // already aborted the observation. Allow exclusions such as ^$.
        let title = value ?? ""
        guard title.utf8.count <= 16_384 else { return true }
        func excluded(_ text: String) -> Bool {
            let range = NSRange(text.startIndex..., in: text)
            return exclusions.contains { $0.firstMatch(in: text, range: range) != nil }
        }
        var browser: Bool { Self.isBrowser(app) }
        if excluded(title) { return true }
        // An untitled browser window is recorded, such as the popup
        // of an extension. The strict scope declines it as a blank private tab.
        if nonemptyTitle(title) == nil { return (browser && !browsersOnly) || (!title.isEmpty && excluded("")) }
        // Only a browser has such a mode. A
        // document or a conversation about privacy is ordinary content.
        guard browser || !browsersOnly else { return false }
        let normalized = normalizedTitle(title)
        if Self.markers.contains(where: normalized.contains) { return true }
        // Some browsers only append "Private" to the page title.
        return normalized.range(of: #"(?:[(\[]|\h[-–—]\h)\h*private\h*[)\]]?$"#, options: .regularExpression) != nil
    }
}
