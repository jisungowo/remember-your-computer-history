import AppKit
import SwiftUI

/// Only a fresh installation enters this flow. Having no summaries is never
/// evidence that this is the user's first visit.
struct Welcome: View {
    @ObservedObject var live: Live
    @ObservedObject var summaries: Summaries
    var fit: (CGFloat) -> Void = { _ in }
    let done: () -> Void

    enum Step: Int, CaseIterable { case permissions, lookup, writer }
    @State private var step: Step = .permissions
    @State private var visitedLookup = false
    @State private var finishFailed = false
    @State private var advancing = false
    @State private var lookup: Task<Void, Never>?
    private var writerChosen: Bool { summaries.skipped || summaries.chose != nil || summaries.unread }

    private func advance() {
        guard !advancing else { return }
        guard step == .permissions else { advanceToWriter(); return }
        advancing = true
        lookup = Task {
            let chosen = await live.inspectAgents { $0?.kept.chosen == true }
            guard !Task.isCancelled else { return }
            lookup = nil
            advancing = false
            guard !live.transferring else { return }
            if !chosen { visitedLookup = true; step = .lookup }
            else { advanceToWriter() }
        }
    }

    private func advanceToWriter() {
        if step != .writer && !writerChosen { step = .writer; return }
        guard FirstLaunch.finish(in:live.base) else { finishFailed = true; return }
        advancing = true
        DispatchQueue.main.async { done() }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ForEach(Step.allCases, id: \.self) { item in
                    if item != .permissions { Divider().frame(height: 11) }
                    Text([L("权限","Permissions"),L("查记录","Assistants"),L("写摘要","Summaries")][item.rawValue])
                        .font(.callout.weight(step == item ? .semibold : .regular))
                        .foregroundStyle(step == item ? Color.primary : Color.secondary)
                        .accessibilityAddTraits(step == item ? .isSelected : [])
                }
            }
            .frame(maxWidth:.infinity).frame(height:Self.header)
            .overlay(alignment:.leading) {
                if step != .permissions {
                    Button { step = (step == .writer && visitedLookup) ? .lookup : .permissions } label: {
                        Image(systemName:"chevron.left").frame(width:24,height:24).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(L("返回","Back"))
                }
            }
            ScrollView {
                VStack(spacing: Look.section) {
                    if finishFailed {
                        Text(L("没能完成设置，已选的都还在。","Couldn’t finish setup. Your choices were kept."))
                        Button(L("重试","Retry"), action:advance)
                    } else {
                        switch step {
                        case .permissions: PermissionPanel(live:live, next:advance)
                        case .lookup: DesktopAISettings(live:live, done:advance)
                        case .writer: FirstWriter(live:live, done:advance)
                        }
                    }
                }.frame(maxWidth:420).padding(.top,12).padding(.bottom,24).frame(maxWidth:.infinity)
                // The window is as high as the step, so that nothing is below its edge.
                .onGeometryChange(for:CGFloat.self) { $0.size.height } action: { fit($0 + Self.header) }
            }.id(step)
        }.padding(.horizontal,24)
        .frame(minWidth:450,minHeight:300)
        .disabled(advancing || live.transferring)
        .onDisappear {
            if let lookup { lookup.cancel(); self.lookup = nil; advancing = false }
        }
        .environment(\.locale,interfaceLocale)
    }
    private static let header: CGFloat = 44
}

struct PermissionPanel: View {
    @ObservedObject var live: Live
    var next: (() -> Void)? = nil
    @State private var ax = false
    @State private var keyboard = false
    /// Which list the user was sent to.
    @State var sent: Bool?

    private func check() {
        let flags = live.access.read(true)
        ax = flags.accessibilityTrusted
        keyboard = flags.inputMonitoring == true
        if sent == true && ax || sent == false && keyboard { sent = nil }
    }
    private func open(_ accessibility: Bool) {
        sent = accessibility
        guard accessibility else { live.requestKeyboard(); return }
        live.requestPermission()
        if let url = URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") { NSWorkspace.shared.open(url) }
    }
    private func permission(_ accessibility: Bool) -> some View {
        let granted = accessibility ? ax : keyboard
        let name = accessibility ? L("辅助功能","Accessibility") : L("输入监控","Input Monitoring")
        return HStack(alignment:.center,spacing:12) {
            Image(systemName:accessibility ? "accessibility" : "keyboard").font(.title2).foregroundStyle(Color.accentColor).frame(width:26)
                .accessibilityHidden(true)
            VStack(alignment:.leading,spacing:3) {
                Text(name).fontWeight(.medium)
                Text(accessibility ? L("记录窗口内容和鼠标操作","Records window contents and mouse activity") : L("记录快捷键和键入的文字","Records shortcuts and what you type"))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            Spacer()
            if granted {
                Image(systemName:"checkmark.circle.fill").font(.title3).foregroundStyle(.green)
                    .accessibilityLabel(L("已开启","On"))
            } else {
                // One after the other: the second does nothing without the first.
                Button(L("开启…","Turn On…")) { open(accessibility) }.fixedSize().disabled(!accessibility && !ax)
                    .accessibilityLabel(L("开启","Turn On") + " " + name)
            }
        }.padding(14)
    }
    /// The list takes an app that is dropped on it, whatever became of the question.
    private var missing: some View {
        HStack(spacing:10) {
            Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:32,height:32)
                .onDrag { NSItemProvider(object:Bundle.main.bundleURL as NSURL) }
                .accessibilityHidden(true)
            Text(L("列表里没有这个应用？把左侧图标拖进去。","Not in the list? Drag the icon on the left into it."))
                .font(.callout).foregroundStyle(.secondary)
        }
    }
    var body: some View {
        VStack(spacing:Look.section) {
            if next != nil {
                Image(nsImage:NSApp.applicationIconImage).resizable().frame(width:64,height:64).accessibilityHidden(true)
                Text(L("记录只以明文形式存在这台 Mac 上。","Your history is stored only on this Mac, in plain text.")).font(.callout).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).fixedSize(horizontal:false,vertical:true)
                Text(ax && keyboard ? L("权限都开好了","You’re all set") : L("请开启两项系统权限","Two permissions to turn on"))
                    .font(.title2.bold()).multilineTextAlignment(.center)
            }
            if live.phase != .recording { Text(live.recordingTitle).foregroundStyle(.secondary) }
            VStack(spacing:0) {
                permission(true)
                Divider().padding(.leading,52)
                permission(false)
            }.background(Color.primary.opacity(0.045),in:RoundedRectangle(cornerRadius:12))
            if sent != nil { missing }
            if let next {
                Group {
                    if ax && keyboard {
                        Button(Words.common.continue,action:next).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    } else { Button(L("以后再说","Not Now"),action:next) }
                }.controlSize(.large)
            }
        }.onAppear(perform:check)
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.didBecomeActiveNotification)) { _ in check() }
        .onReceive(Timer.publish(every:2,on:.main,in:.common).autoconnect()) { _ in check() }
    }
}
