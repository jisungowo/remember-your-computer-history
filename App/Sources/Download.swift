import AppKit

/// The app as it was downloaded, opened from the Finder. It only installs: a
/// copy that this Mac has signed takes the usual place and does the rest.
enum Download {
    static var opened: Bool { Bundle.main.bundleIdentifier == Signing.bundle && Signing.isPublished(Bundle.main.bundleURL) }

    /// What to tell when it is over. Nil after a first installation, whose own
    /// window opens and goes on.
    static func install(_ installer: Installer, _ app: URL) -> (title: String, text: String)? {
        let before = try? installer.version(installer.place.app)
        do {
            try installer.install(app, only: false, wanted: nil, asks: false) { _ in nil }
            guard let before, let now = try? installer.version(installer.place.app) else { return nil }
            if app.standardizedFileURL.path == installer.place.app.standardizedFileURL.path { return nil }
            return before == now ? (L("已经是这一版 \(now.text)", "Mac History \(now.text) is already installed"), L("没有改动。下载的这份可以删掉。", "Nothing was changed. You can delete the downloaded copy."))
                : (L("已更新到 \(now.text)", "Updated to \(now.text)"), L("原来在记录的接着记录，暂停或退出的保持原样。下载的这份可以删掉。", "Recording continues if it was on. If it was paused or closed, it stays that way. You can delete the downloaded copy."))
        } catch {
            return (L("没有装成", "Mac History was not installed"), (error as? InstallProblem)?.text ?? error.localizedDescription)
        }
    }

    @MainActor
    private static func tell(_ title: String, _ text: String, _ buttons: [String]) -> Bool {
        let alert = NSAlert()
        (alert.messageText, alert.informativeText) = (title, text)
        for button in buttons { alert.addButton(withTitle: button) }
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    @MainActor
    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.finishLaunching()
        let there = FileManager.default.fileExists(atPath: InstallPlace.real.app.path) && !Resident.installed
        guard tell(there ? L("更新电脑历史？", "Update Mac History?") : L("安装电脑历史？", "Install Mac History?"),
                   L("应用会装到你个人的“应用程序”文件夹，并用这台 Mac 自己的签名证书签名，这样以后更新不用重新授权。系统可能问是否允许 codesign 使用钥匙串里的“\(Signing.label)”：输入登录密码，点“始终允许”。",
                     "The app goes into your personal Applications folder and is signed with a certificate made on this Mac, so that updates keep their permissions. macOS may ask whether codesign can use “\(Signing.label)” in your keychain. Enter your login password and click Always Allow.")
                     + (there ? "" : L("\n\n装好会自动打开并开始记录，记录只存在本机。", "\n\nIt then opens and starts recording. Records stay on this Mac.")),
                   [there ? L("更新", "Update") : L("安装", "Install"), L("取消", "Cancel")]) else { exit(0) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 90), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = L("电脑历史", "Mac History")
        let wheel = NSProgressIndicator(), label = NSTextField(labelWithString: L("正在签名和安装…", "Signing and installing…"))
        wheel.style = .spinning
        wheel.controlSize = .small
        wheel.startAnimation(nil)
        let row = NSStackView(views: [wheel, label])
        row.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        window.contentView = row
        window.center()
        window.makeKeyAndOrderFront(nil)
        Thread.detachNewThread {
            let end = install(Installer(.real), Bundle.main.bundleURL)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    window.orderOut(nil)
                    if let end { _ = tell(end.title, end.text, [L("好", "OK")]) }
                    exit(0)
                }
            }
        }
        while true { app.run() }
    }
}
