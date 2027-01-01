import SwiftUI

extension PauseChoice {
    var displayName: String {
        switch self {
        case .short: L(rawValue,"10 minutes")
        case .hour: L(rawValue,"1 hour")
        case .tomorrow: L(rawValue,"Until 8 AM tomorrow")
        case .open: L(rawValue,"Until I resume")
        }
    }
}

extension Live {
    var recordingTitle: String {
        switch phase {
        case .recording:
            if !computer && !clipboardEnabled { return L("未在记录","Recording off") }
            if limited { return L("部分记录受限","Limited recording") }
            return L("正在记录","Recording")
        case .paused:
            guard pausedByUser else { return L("暂未记录","Inactive") }
            if let end = resumeAt {
                let format = DateFormatter()
                format.locale = interfaceLocale
                format.timeStyle = .short
                format.dateStyle = Calendar.current.isDateInToday(end) ? .none : .short
                return L("已暂停至 ","Paused until ") + format.string(from:end)
            }
            return L("已暂停","Paused")
        case .idle: return L("未在记录","Recording off")
        case .stopping: return L("正在停止…","Stopping…")
        }
    }
    /// Something is not as it should be, and the user can do something about it.
    var warns: Bool {
        limited || forgetful || updateFailed || !readable || keepsStatistics?.isStuck == true || heldBack != nil
    }
}

struct RecordingBar: View {
    let store: DesktopStore
    @ObservedObject var live: Live
    @State private var details = false
    init(store:DesktopStore) { self.store = store; live = store.live }
    private var warning: Bool { live.warns }
    var body: some View {
        HStack(spacing:10) {
            Button { details = true } label: {
                HStack(spacing:6) {
                    Circle().fill(warning ? Color.orange : live.phase == .recording && (live.computer || live.clipboardEnabled) ? .green : .secondary)
                        .frame(width:7,height:7)
                    Text(live.recordingTitle).font(Look.meta).monospacedDigit().lineLimit(1)
                    if warning { Image(systemName:"exclamationmark.circle").foregroundStyle(.orange) }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).popover(isPresented:$details) {
                RecordingDetails(store: store, live: live, details: $details)
            }
            if live.phase == .recording && (live.computer || live.clipboardEnabled) {
                Menu {
                    ForEach(PauseChoice.allCases,id:\.self) { option in
                        Button(option.displayName) { live.pause(option.pause()) }
                    }
                } label: { Label(L("暂停","Pause"),systemImage:"pause.fill").labelStyle(.titleAndIcon) }
                    .menuStyle(.button).controlSize(.small).fixedSize()
                    .help(L("选择暂停时长","Choose pause duration"))
            } else if live.pausedByUser {
                Button { live.resume() } label: {
                    Label(L("继续记录","Resume"),systemImage:"play.fill").labelStyle(.titleAndIcon)
                }.buttonStyle(.bordered).controlSize(.small).fixedSize()
            } else if live.readable && live.phase == .idle && (live.computer || live.clipboardEnabled) {
                Button(L("开始记录","Start Recording")) { live.begin() }.controlSize(.small)
            }
            Spacer(minLength:0)
            RefreshStatus(store: store)
            if !store.otherPages.isEmpty {
                Menu {
                    ForEach(store.otherPages,id:\.self) { page in
                        Button { store.visit(page) } label: { Label(page.label,systemImage:page.symbol) }
                    }
                } label: { Image(systemName:"ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel(Words.appMenu.view).help(Words.appMenu.view)
            }
            Divider().frame(height:13)
            Button {
                store.settings(warning || !live.active ? .recording : .pages)
            } label: {
                HStack(spacing:Look.related) { Image(systemName:"gearshape").font(.system(size:14)); Text(Words.common.settings) }
                    .frame(height:26).contentShape(Rectangle()).fixedSize()
            }.buttonStyle(.plain).help(Words.common.settings + "  ⌘,")
        }.font(.callout).padding(.horizontal,14).frame(height:36)
    }
}

private struct RefreshStatus: View {
    let store: DesktopStore

    var body: some View {
        Text(store.said).font(.caption).lineLimit(1).layoutPriority(-1)
        if store.loading { ProgressView().controlSize(.mini).accessibilityLabel(L("正在刷新","Refreshing")) }
    }
}

struct RecordingDetails: View {
    let store: DesktopStore
    @ObservedObject var live: Live
    @Binding var details: Bool
    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            Text(live.recordingTitle).font(.headline)
            if live.active {
                Text(L("本次记录 \(live.counts.events) 条 · 剪贴板 \(live.counts.clips) 条","This session · \(live.counts.events) events · \(live.counts.clips) clipboard entries"))
            }
            if !live.note.isEmpty { Text(live.note) }
            if !live.updateMessage.isEmpty { Text(live.updateMessage).onDisappear { live.messageSeen() } }
            if live.forgetful { Text(L("暂停状态未保存，重新打开后可能变化。","The pause state wasn’t saved. It may change after restart.")) }
            if live.heldBack != nil { Text(L("请确认重新安装前的记录保留期限。","Review the retention period from your previous installation.")) }
            if live.keepsStatistics?.isStuck == true { Text(L("统计尚未存好，暂缓清理。","Cleanup is on hold until statistics are saved.")) }
            Button(L("记录设置…","Recording Settings…")) { details=false; store.settings(.recording) }
        }.padding(16).frame(width:285,alignment:.leading).fixedSize(horizontal:false,vertical:true)
    }
}
